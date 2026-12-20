//! Lines to stderr, each handed over whole. Unbuffered stderr takes a
//! formatted line (`eprintln!`) a piece at a time, a write apiece. The lock
//! Rust's writers share keeps them apart, but a writer outside it, such as
//! Lisp's `write-region` to /dev/stderr (the harnesses' marks, on their own
//! file description) or C code, can come between the pieces. Handed over as
//! one buffer, a line goes out in one write unless the kernel takes it in
//! part: a pipe takes up to `PIPE_BUF` bytes whole, an append-only file each
//! write whole, and `write_all` writes what a short write left.
use std::io::Write;
#[cfg(target_os = "linux")]
use std::sync::OnceLock;

#[cfg(target_os = "linux")]
enum DiagnosticSink {
    Pipe(Option<std::fs::File>),
    Socket,
}

#[cfg(target_os = "linux")]
static SINK: OnceLock<DiagnosticSink> = OnceLock::new();

/// A stalled launcher must not hold up the display's error callbacks
/// or exit while saving buffers. Reopen a pipe independently so the
/// original stderr and descriptors shared with other processes keep
/// their blocking semantics. Never fall back to a known blocking pipe.
#[cfg(target_os = "linux")]
pub fn prepare_diagnostics() {
    use rustix::fs::{FileType, Mode, OFlags, fstat, open};
    let Ok(stat) = fstat(std::io::stderr()) else { return };
    let sink = match FileType::from_raw_mode(stat.st_mode) {
        FileType::Fifo => {
            let flags = OFlags::WRONLY | OFlags::CLOEXEC | OFlags::NONBLOCK;
            DiagnosticSink::Pipe(open("/proc/self/fd/2", flags, Mode::empty()).ok().map(Into::into))
        }
        FileType::Socket => DiagnosticSink::Socket,
        _ => return,
    };
    let _ = SINK.set(sink);
}

/// Best effort, including inside the Xlib fatal I/O callback. Never
/// wait for a thread that may already hold Rust's stderr lock.
pub fn diagnostic(bytes: &[u8]) {
    #[cfg(target_os = "linux")]
    match SINK.get() {
        Some(DiagnosticSink::Socket) => {
            use rustix::net::{SendFlags, send};
            let _ = send(std::io::stderr(), bytes, SendFlags::DONTWAIT | SendFlags::NOSIGNAL);
            return;
        }
        Some(DiagnosticSink::Pipe(pipe)) => {
            if let Some(file) = pipe { let _ = rustix::io::write(file, bytes); }
            return;
        }
        None => {}
    }
    let _ = rustix::io::write(std::io::stderr(), bytes);
}

/// Write TEXT and a newline to stderr, handed over as one buffer.
pub fn line(text: &str) {
    if let Some(write) = romacs_vm::host::emergency_writer() {
        write(format!("{text}\n").as_bytes());
    } else {
        let _ = write_line(&mut std::io::stderr().lock(), text);
    }
}

/// Display errors can precede the event loop reporting connection loss.
pub fn diagnostic_line(text: &str) {
    diagnostic(format!("{text}\n").as_bytes());
}

/// Keep the host's whole-line delivery unless a live GUI has prepared
/// a pipe or socket that must not stall startup or display recovery.
pub(crate) fn diagnostic_event(tag: &str, event: &serde_json::Value) {
    #[cfg(target_os = "linux")]
    if SINK.get().is_some() {
        return diagnostic_line(&format!("{tag}: {event}"));
    }
    romacs_vm::host::event_line(tag, event);
}

/// Write TEXT and a newline to OUT, handed over as one buffer.
fn write_line(out: &mut impl Write, text: &str) -> std::io::Result<()> {
    let mut whole = Vec::with_capacity(text.len() + 1);
    whole.extend_from_slice(text.as_bytes());
    whole.push(b'\n');
    out.write_all(&whole)
}

#[cfg(test)]
mod tests {
    use std::io::Write;

    /// A sink that keeps each write it is handed apart.
    struct Writes(Vec<Vec<u8>>);
    impl Write for Writes {
        fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
            self.0.push(bytes.to_vec());
            Ok(bytes.len())
        }
        fn flush(&mut self) -> std::io::Result<()> { Ok(()) }
    }

    #[test]
    fn a_line_and_its_newline_are_one_write() {
        let mut out = Writes(vec![]);
        super::write_line(&mut out, r#"romacs-stall: {"ms":1}"#).unwrap();
        assert_eq!(out.0, vec![b"romacs-stall: {\"ms\":1}\n".to_vec()]);
    }
}
