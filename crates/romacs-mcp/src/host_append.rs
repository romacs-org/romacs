//! Keep a batch before sending it. Storage failures stall the harness
//! until the write succeeds or the session itself is gone.

use super::{Record, Shared, Store, record_lines, session_removed};
use std::fs::{File, OpenOptions};
use std::io::{self, BufRead, BufReader, Read, Seek, SeekFrom, Write};
use std::path::Path;
use std::time::{Duration, Instant};

const STORE_RETRY: Duration = Duration::from_millis(100);
const STORE_FAILING: Duration = Duration::from_secs(30);

/// Preserve both complete JSON and damaged evidence inherited under the host lock.
fn open_journal(path: &Path) -> io::Result<File> {
    let mut file = OpenOptions::new().create(true).read(true).append(true).open(path)?;
    if file.metadata()?.len() > 0 {
        file.seek(SeekFrom::End(-1))?;
        let mut last = [0];
        file.read_exact(&mut last)?;
        if last != [b'\n'] {
            file.write_all(b"\n")?;
        }
    }
    Ok(file)
}

pub(super) fn replay_journal(path: &Path, from: u64, mut each: impl FnMut(&str) -> bool) -> io::Result<()> {
    let mut file = File::open(path)?;
    super::seek_record(&mut file, from)?;
    let mut warned = false;
    for line in BufReader::new(file).split(b'\n') {
        let line = line?;
        let valid = std::str::from_utf8(&line).ok().and_then(|text| {
            let seq = serde_json::from_str::<super::Json>(text).ok()?["seq"].as_u64()?;
            Some((seq, text))
        });
        let send = match valid {
            Some((seq, text)) if seq >= from => text,
            None if !warned => {
                warned = true;
                r#"{"storage":"gap"}"#
            }
            _ => continue,
        };
        if !each(send) {
            return Err(io::ErrorKind::BrokenPipe.into());
        }
    }
    Ok(())
}

impl Store {
    pub(super) fn open(dir: &Path) -> Result<Self, String> {
        let path = dir.join("journal.jsonl");
        let file = open_journal(&path).map_err(|e| format!("{}: {e}", path.display()))?;
        Self::journal(file, path)
    }

    fn removed(&self) -> bool {
        match self {
            Self::Journal { path, .. } => path.parent().is_some_and(session_removed),
            Self::Ring(ring) => session_removed(ring.session_dir()),
        }
    }

    fn retry(&mut self, records: &[Record], sync: bool) -> Result<(), String> {
        match self {
            // The ring has applied the batch already, including turn counts
            // and sequence reservations. Only publication can have failed.
            Self::Ring(ring) => ring.publish_status(),
            Self::Journal { .. } => self.keep(records, sync),
        }
    }
}

impl Shared {
    pub(super) fn append(&mut self, record: Record, sync: bool) {
        self.append_all(&[record], sync);
    }

    pub(super) fn append_all(&mut self, records: &[Record], sync: bool) {
        if records.is_empty() || self.closed {
            return;
        }
        let since = Instant::now();
        let mut result = self.store.keep(records, sync);
        let mut logged = false;
        let mut told = false;
        while let Err(error) = result {
            if self.store.removed() {
                self.closed = true;
                return;
            }
            if !logged {
                logged = true;
                eprintln!("romacs-agent-host: store: {error}");
            }
            std::thread::sleep(STORE_RETRY);
            if since.elapsed() >= STORE_FAILING && !told {
                told = true;
                self.send_lines("{\"storage\":\"failing\"}\n");
            }
            result = self.store.retry(records, sync);
        }
        if self.attached.is_some() {
            self.send_lines(&record_lines(records));
        }
    }

    /// Send LINE, whole lines, to the attached server.
    fn send_lines(&mut self, line: &str) {
        if let Some((_, stream)) = &mut self.attached
            && stream.write_all(line.as_bytes()).is_err()
        {
            // Closed, so the server sees its attachment end and attaches again.
            let _ = stream.shutdown(std::net::Shutdown::Both);
            self.attached = None;
        }
    }
}
