//! Keep a batch before sending it. Storage failures stall the harness
//! until the write succeeds or the session itself is gone.

use super::{Record, Shared, Store, record_lines, session_removed};
use std::io::Write;
use std::time::{Duration, Instant};

const STORE_RETRY: Duration = Duration::from_millis(100);
const STORE_FAILING: Duration = Duration::from_secs(30);

impl Store {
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
