//! Session images on their way to the disk: one thread hashes, writes, syncs
//! and renames them in the order they were queued, so no image is overtaken
//! by an older one and the evaluator never waits for a sync it did not ask
//! for. The thread ends with its last image. It holds no Vm: a buffer's text
//! reaches it as the store's O(1) snapshot.
use crate::host;
use crate::text::FrozenText;
use std::collections::{BTreeMap, VecDeque};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::{Condvar, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

pub(crate) const MAGIC: &[u8] = b"ROMACS-SESSION 1\n";

/// An image to write: FILE, the printed form and each buffer's text.
pub(crate) struct Image {
    pub(crate) file: PathBuf,
    pub(crate) form: Vec<u8>,
    pub(crate) form_multibyte: bool,
    pub(crate) texts: Vec<FrozenText>,
}

/// An image that did not reach the disk: its file and why.
#[derive(Debug)]
pub(crate) struct Failure {
    pub(crate) file: PathBuf,
    pub(crate) error: std::io::Error,
}

/// What became of an image: its size once it is on the disk.
pub(crate) type Outcome = Result<usize, Failure>;

#[derive(Default)]
struct Queue {
    last: u64,
    waiting: VecDeque<(u64, Image)>,
    /// The image being written; its thread runs while this is some.
    writing: Option<Writing>,
    ended: BTreeMap<u64, Outcome>,
}

struct Writing {
    ticket: u64,
    cancelled: bool,
    /// Its temporary file, once made.
    temporary: Option<PathBuf>,
}

impl Writing {
    fn new(ticket: u64) -> Self { Self { ticket, cancelled: false, temporary: None } }
}

#[derive(Default)]
pub(crate) struct Writer {
    queue: Mutex<Queue>,
    changed: Condvar,
}

/// This process's images.
pub(crate) static SESSION: Writer = Writer::new();

impl Writer {
    const fn new() -> Self {
        let queue = Queue { last: 0, waiting: VecDeque::new(), writing: None, ended: BTreeMap::new() };
        Self { queue: Mutex::new(queue), changed: Condvar::new() }
    }

    fn lock(&self) -> MutexGuard<'_, Queue> { self.queue.lock().unwrap_or_else(PoisonError::into_inner) }

    /// Whether no thread writes, so none shares a store's reference counts.
    pub(crate) fn idle(&self) -> bool { self.lock().writing.is_none() }

    /// Queue IMAGE behind those before it; its ticket.
    pub(crate) fn start(&'static self, image: Image) -> std::io::Result<u64> {
        // The thread's own host mode would let a world build write.
        if host::mode() == host::Mode::Build { return Err(std::io::ErrorKind::PermissionDenied.into()); }
        let mut queue = self.lock();
        queue.last += 1;
        let ticket = queue.last;
        if queue.writing.is_some() {
            queue.waiting.push_back((ticket, image));
        } else {
            std::thread::Builder::new().name("session-image".into())
                // HOST(pure): starts a thread of this process, no outside resource (rule 5)
                .spawn(move || self.run(ticket, image))?;
            queue.writing = Some(Writing::new(ticket));
        }
        Ok(ticket)
    }

    /// Write IMAGE, then each queued since.
    fn run(&self, mut ticket: u64, mut image: Image) {
        loop {
            let outcome = self.write(&image)
                .map_err(|error| Failure { file: std::mem::take(&mut image.file), error });
            let mut queue = self.lock();
            if queue.writing.take().is_some_and(|writing| !writing.cancelled) { queue.ended.insert(ticket, outcome); }
            let next = queue.waiting.pop_front();
            if let Some((ticket, _)) = &next { queue.writing = Some(Writing::new(*ticket)); }
            drop(queue);
            self.changed.notify_all();
            match next {
                Some(next) => (ticket, image) = next,
                None => return,
            }
        }
    }

    /// Do STEP on the image being written, unless it was cancelled: under the
    /// lock, so that once `cancel` returns no step follows.
    fn step<T>(&self, step: impl FnOnce(&mut Writing) -> std::io::Result<T>) -> std::io::Result<T> {
        let mut queue = self.lock();
        match queue.writing.as_mut().filter(|writing| !writing.cancelled) {
            Some(writing) => step(writing),
            None => Err(std::io::Error::other("cancelled")),
        }
    }

    /// Write IMAGE to a temporary file beside its own, sync it and rename it
    /// over; the image's size.
    fn write(&self, image: &Image) -> std::io::Result<usize> {
        let texts: Vec<_> = image.texts.iter().map(FrozenText::internal_bytes).collect();
        let mut parts = vec![("FORM", image.form.len(), image.form_multibyte, sha1(&image.form))];
        parts.extend(image.texts.iter().zip(&texts).map(|(text, bytes)| ("BLOB", bytes.len(), text.multibyte(), sha1(bytes))));
        let head = header(&parts);
        let parent = image.file.parent().unwrap_or(Path::new("."));
        let (temporary, mut file) = self.step(|writing| {
            // HOST(thread): the session image thread, which holds no Vm
            let made = host::temp_file(&parent.join(".session-XXXXXX"))?;
            writing.temporary = Some(made.0.clone());
            Ok(made)
        })?;
        let bodies = [&head, &image.form].into_iter().chain(&texts);
        let written = (|| {
            let mut size = 0;
            for body in bodies {
                // HOST(escape, thread): the session image thread, which holds no Vm
                file.write_all(body)?;
                size += body.len();
            }
            // HOST(escape, thread): the session image thread, which holds no Vm
            file.sync_all()?;
            // HOST(thread): the session image thread, which holds no Vm
            self.step(|_| host::rename(&temporary, &image.file))?;
            // HOST(thread): the session image thread, which holds no Vm
            host::sync_dir(parent)?;
            Ok(size)
        })();
        // HOST(thread): the session image thread, which holds no Vm
        if written.is_err() { let _ = host::remove_file(&temporary); }
        written
    }

    /// Take what became of TICKET; none while it is on its way.
    ///
    /// # Errors
    /// `Unknown` for a ticket never given, cancelled or taken before.
    pub(crate) fn take(&self, ticket: u64) -> Result<Option<Outcome>, Unknown> {
        let mut queue = self.lock();
        let outcome = queue.ended.remove(&ticket);
        if outcome.is_none() && !queue.holds(ticket) { return Err(Unknown); }
        Ok(outcome)
    }

    /// Wait up to TIMEOUT for a change in what is on its way.
    pub(crate) fn wait(&self, ticket: u64, timeout: Duration) {
        let _ = self.changed.wait_timeout_while(self.lock(), timeout, |queue| queue.holds(ticket));
    }

    /// Forget TICKET. Once this returns its image replaces no file, though it
    /// may have before, and no temporary file of it stays, whenever the
    /// process ends.
    pub(crate) fn cancel(&self, ticket: u64) {
        let mut queue = self.lock();
        queue.ended.remove(&ticket);
        queue.waiting.retain(|(waiting, _)| *waiting != ticket);
        if let Some(writing) = queue.writing.as_mut().filter(|writing| writing.ticket == ticket) {
            writing.cancelled = true;
            if let Some(temporary) = writing.temporary.take() { let _ = host::remove_file(&temporary); }
        }
    }
}

#[derive(Debug)]
pub(crate) struct Unknown;

impl Queue {
    fn holds(&self, ticket: u64) -> bool {
        self.writing.as_ref().is_some_and(|writing| writing.ticket == ticket && !writing.cancelled)
            || self.waiting.iter().any(|(waiting, _)| *waiting == ticket)
    }
}

pub(crate) fn sha1(bytes: &[u8]) -> String {
    use sha1::Digest;
    crate::digest::hex(&sha1::Sha1::digest(bytes))
}

pub(crate) fn header(parts: &[(&str, usize, bool, String)]) -> Vec<u8> {
    let mut out = MAGIC.to_vec();
    for (kind, len, multibyte, digest) in parts {
        out.extend_from_slice(format!("{kind} {len} {} {digest}\n", u8::from(*multibyte)).as_bytes());
    }
    out.push(b'\n');
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn image(file: &Path, form: &str) -> Image {
        Image { file: file.into(), form: form.into(), form_multibyte: true, texts: Vec::new() }
    }

    fn writer() -> &'static Writer { Box::leak(Box::default()) }

    fn ended(writer: &Writer, ticket: u64) -> Outcome {
        loop {
            if let Some(outcome) = writer.take(ticket).expect("a ticket on its way") { return outcome; }
            writer.wait(ticket, Duration::from_secs(5));
        }
    }

    fn holds(file: &Path, form: &str) -> bool { std::fs::read(file).unwrap().ends_with(form.as_bytes()) }

    #[test]
    fn images_land_in_the_order_they_were_queued() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("s.image");
        let writer = writer();
        // The first is large, the last small: it must not overtake.
        let large = "x".repeat(8 << 20);
        let tickets: Vec<_> = [large.as_str(), "second", "third"].iter().map(|form| writer.start(image(&file, form)).unwrap()).collect();
        for ticket in tickets { ended(writer, ticket).unwrap(); }
        assert!(holds(&file, "third"));
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 1, "no temporary file stays");
    }

    #[test]
    fn a_cancelled_image_replaces_nothing() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("s.image");
        let writer = writer();
        ended(writer, writer.start(image(&file, "kept")).unwrap()).unwrap();
        let writing = writer.start(image(&file, &"x".repeat(8 << 20))).unwrap();
        let waiting = writer.start(image(&file, "waiting")).unwrap();
        writer.cancel(waiting);
        // Once its temporary file is there, the cancel itself removes it.
        while writer.lock().writing.as_ref().is_some_and(|writing| writing.temporary.is_none()) { std::thread::yield_now(); }
        writer.cancel(writing);
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 1, "a process ending now leaves no temporary file");
        assert!(writer.take(writing).is_err() && writer.take(waiting).is_err());
        while !writer.idle() { std::thread::sleep(Duration::from_millis(1)); }
        assert!(holds(&file, "kept"));
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 1, "no temporary file stays");
        // The next one is written as ever.
        ended(writer, writer.start(image(&file, "next")).unwrap()).unwrap();
        assert!(holds(&file, "next"));
    }

    #[test]
    fn a_failure_names_its_file_and_stops_no_other() {
        let dir = tempfile::tempdir().unwrap();
        let (file, nowhere) = (dir.path().join("s.image"), dir.path().join("gone/s.image"));
        let writer = writer();
        let failing = writer.start(image(&nowhere, "lost")).unwrap();
        let next = writer.start(image(&file, "next")).unwrap();
        assert_eq!(ended(writer, failing).unwrap_err().file, nowhere);
        assert!(writer.take(failing).is_err(), "an outcome is taken once");
        ended(writer, next).unwrap();
        assert!(holds(&file, "next"));
    }
}
