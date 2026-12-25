//! Keep a batch before sending it. Storage failures stall the harness
//! until the write succeeds or the session itself is gone.

use super::{Json, Record, Shared, Store, host_ring, record_lines, session_removed};
use std::fs::{File, OpenOptions};
use std::io::{self, BufRead, BufReader, Read, Seek, SeekFrom, Write};
use std::path::Path;
use std::os::unix::net::UnixStream;
use std::sync::{Arc, Mutex, MutexGuard};
use std::os::fd::{AsRawFd, RawFd};
use std::collections::HashMap;
use std::time::{Duration, Instant};

const STORE_RETRY: Duration = Duration::from_millis(100);
const STORE_FAILING: Duration = if cfg!(test) { Duration::from_millis(500) } else { Duration::from_secs(30) };

const FAILURE: &str = "{\"storage\":\"failing\"}\n";

#[derive(Default)]
pub(super) struct Waiting {
    failing: bool,
    editors: HashMap<RawFd, UnixStream>,
}

pub(super) struct Host {
    state: Mutex<Shared>,
    waiting: Arc<Mutex<Waiting>>,
}

impl Host {
    pub(super) fn new(state: Shared) -> Self {
        Self { waiting: state.waiting.clone(), state: Mutex::new(state) }
    }

    pub(super) fn lock(&self) -> MutexGuard<'_, Shared> {
        self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    pub(super) fn lock_attachment(&self, stream: &mut UnixStream) -> Option<MutexGuard<'_, Shared>> {
        // Never hold the waiting list while blocking on the store. A writer
        // holding the store can warn these editors even on the first write.
        let fd = stream.as_raw_fd();
        {
            let mut waiting = self.waiting.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            if waiting.failing {
                stream.write_all(FAILURE.as_bytes()).ok()?;
            } else {
                waiting.editors.insert(fd, stream.try_clone().ok()?);
            }
        }
        let state = self.lock();
        self.waiting.lock().unwrap_or_else(std::sync::PoisonError::into_inner).editors.remove(&fd);
        Some(state)
    }
}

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

/// The seq and request id that DIR's journal is known to go up to: what the
/// host that last ran there says, if it kept this journal and so counted all
/// of it.  0 when none did.
pub(super) fn counted(dir: &Path) -> (u64, u64) {
    let (host, status) = (host_ring::read_json(dir, "host.json"), host_ring::read_json(dir, "status.json"));
    let its = host["coldAttach"] == true && host["hostRun"].is_string() && host["hostRun"] == status["hostRun"];
    match (status["seq"].as_u64(), status["lastRequest"].as_u64()) {
        (Some(seq), Some(request)) if its => (seq, request),
        _ => (0, 0),
    }
}

/// The last seq of the journal at PATH, from its record FROM on, and the last
/// request id of the prompts there, 0 for none.
pub(super) fn journal_tip(path: &Path, from: u64) -> Result<(u64, u64), String> {
    let mut file = match File::open(path) {
        Ok(file) => file,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok((0, 0)),
        Err(e) => return Err(format!("{}: {e}", path.display())),
    };
    super::seek_record(&mut file, from).map_err(|e| format!("{}: {e}", path.display()))?;
    let mut tip = (0, 0);
    for line in BufReader::new(file).split(b'\n') {
        let line = line.map_err(|e| format!("{}: {e}", path.display()))?;
        let Ok(doc) = serde_json::from_slice::<Json>(&line) else { continue };
        tip.0 = tip.0.max(doc.get("seq").and_then(Json::as_u64).unwrap_or(0));
        tip.1 = tip.1.max(doc.pointer("/in/romacsRequest").and_then(Json::as_u64).unwrap_or(0));
    }
    Ok(tip)
}

pub(super) fn replay_journal(path: &Path, from: u64, mut each: impl FnMut(&str) -> bool) -> io::Result<()> {
    let mut file = File::open(path)?;
    super::seek_record(&mut file, from)?;
    let mut warned = false;
    for line in BufReader::new(file).split(b'\n') {
        let line = line?;
        let valid = std::str::from_utf8(&line).ok().and_then(|text| {
            let seq = serde_json::from_str::<Json>(text).ok()?["seq"].as_u64()?;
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
    fn storage_failing(&self, failing: bool) {
        let mut waiting = self.waiting.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        waiting.failing = failing;
        if failing {
            let editors = std::mem::take(&mut waiting.editors);
            drop(waiting);
            for mut editor in editors.into_values() {
                if editor.write_all(FAILURE.as_bytes()).is_err() {
                    let _ = editor.shutdown(std::net::Shutdown::Both);
                }
            }
        }
    }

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
                self.storage_failing(false);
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
                self.storage_failing(true);
                self.send_lines(FAILURE);
            }
            result = self.store.retry(records, sync);
        }
        if told { self.storage_failing(false); }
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
