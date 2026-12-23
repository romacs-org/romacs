//! Session images on their way to the disk: one thread hashes, writes, syncs,
//! renames and removes them in the order they were posted, so no image is
//! overtaken by an older one, and none outlives a removal posted after it.
//! Only the thread touches the disk, and never under the queue's lock: the
//! evaluator posts and reads, however slow the disk is. The thread ends with
//! its last job. It holds no Vm: a buffer's text reaches it as the store's
//! O(1) snapshot, read a block at a time.
use crate::host;
use crate::text::FrozenText;
use std::collections::{BTreeMap, VecDeque};
use std::fs::File;
use std::io::{Error, ErrorKind, Result, Seek, SeekFrom, Write};
use std::panic::AssertUnwindSafe;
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

/// A job that did not reach the disk: its file, left as it was, and why.
#[derive(Debug)]
pub(crate) struct Failure {
    pub(crate) file: PathBuf,
    pub(crate) error: Error,
}

/// A job that did: the image's size, 0 for a removal, and why its name may
/// not outlive a power cut, when its directory could not be synced.
#[derive(Debug)]
pub(crate) struct Landed {
    pub(crate) size: usize,
    pub(crate) uncertain: Option<Error>,
}

pub(crate) type Outcome = std::result::Result<Landed, Failure>;

type Work = Box<dyn FnOnce(&Writer) -> Result<Landed> + Send>;

struct Job {
    ticket: u64,
    file: PathBuf,
    work: Work,
}

/// The job its thread is at. A dropped one's file is removed by a later job.
struct Running {
    ticket: u64,
    file: PathBuf,
    dropped: bool,
}

/// A ticket is `waiting`, then `running`, then `ended` until it is taken; a
/// dropped one is forgotten. The thread alone moves one on.
struct Queue {
    last: u64,
    waiting: VecDeque<Job>,
    running: Option<Running>,
    ended: BTreeMap<u64, (PathBuf, Outcome)>,
    thread: bool,
}

pub(crate) struct Writer {
    // CELL(Plain): tickets, paths and jobs that own text snapshots, no Lisp value
    queue: Mutex<Queue>,
    changed: Condvar,
}

/// This process's images.
pub(crate) static SESSION: Writer = Writer::new();

#[derive(Debug)]
pub(crate) struct Unknown;

impl Writer {
    const fn new() -> Self {
        let queue = Queue { last: 0, waiting: VecDeque::new(), running: None, ended: BTreeMap::new(), thread: false };
        Self { queue: Mutex::new(queue), changed: Condvar::new() }
    }

    fn lock(&self) -> MutexGuard<'_, Queue> { self.queue.lock().unwrap_or_else(PoisonError::into_inner) }

    /// Whether no thread writes, so none shares a store's reference counts.
    pub(crate) fn idle(&self) -> bool { !self.lock().thread }

    /// Queue IMAGE behind the jobs before it; its ticket.
    pub(crate) fn write(&'static self, image: Image) -> Result<u64> {
        self.post(self.lock(), image.file.clone(), Box::new(move |writer| writer.place(&image)))
    }

    /// Queue the removal of FILE, dropping every image of it not there yet
    /// and what became of its earlier ones; its ticket.
    pub(crate) fn remove(&'static self, file: PathBuf) -> Result<u64> {
        let mut queue = self.lock();
        queue.waiting.retain(|job| job.file != file);
        queue.ended.retain(|_, (ended, _)| *ended != file);
        if let Some(running) = queue.running.as_mut().filter(|running| running.file == file) { running.dropped = true; }
        self.post(queue, file.clone(), Box::new(move |_| removed(&file)))
    }

    fn post(&'static self, mut queue: MutexGuard<'_, Queue>, file: PathBuf, work: Work) -> Result<u64> {
        // The thread's own host mode would let a world build write.
        if host::mode() == host::Mode::Build { return Err(ErrorKind::PermissionDenied.into()); }
        if !queue.thread {
            // HOST(pure): starts a thread of this process, no outside resource (rule 5)
            std::thread::Builder::new().name("session-image".into()).spawn(|| self.run())?;
            queue.thread = true;
        }
        queue.last += 1;
        let ticket = queue.last;
        queue.waiting.push_back(Job { ticket, file, work });
        Ok(ticket)
    }

    /// The thread: each job, until none waits. One that panics fails alone.
    fn run(&self) {
        while let Some(Job { ticket, file, work }) = self.next() {
            let outcome = std::panic::catch_unwind(AssertUnwindSafe(|| work(self)))
                .unwrap_or_else(|_| Err(Error::other("the image writer failed")));
            let mut queue = self.lock();
            if queue.running.take().is_some_and(|running| !running.dropped) {
                queue.ended.insert(ticket, (file.clone(), outcome.map_err(|error| Failure { file, error })));
            }
            drop(queue);
            self.changed.notify_all();
        }
    }

    fn next(&self) -> Option<Job> {
        let mut queue = self.lock();
        let job = queue.waiting.pop_front();
        queue.running = job.as_ref().map(|job| Running { ticket: job.ticket, file: job.file.clone(), dropped: false });
        queue.thread = job.is_some();
        job
    }

    /// An error once the running job was dropped.
    fn wanted(&self) -> Result<()> {
        match &self.lock().running {
            Some(running) if running.dropped => Err(Error::other("dropped")),
            _ => Ok(()),
        }
    }

    /// Write IMAGE to a temporary file beside its own, sync it and rename it
    /// over.
    fn place(&self, image: &Image) -> Result<Landed> {
        let parent = directory(&image.file);
        // HOST(thread): the session image thread, which holds no Vm
        let (name, mut file) = host::temp_file(&parent.join(".session-XXXXXX"))?;
        let temporary = Temporary(name);
        let size = fill(&mut file, image, || self.wanted())?;
        // HOST(escape, thread): the session image thread, which holds no Vm
        file.sync_all()?;
        self.wanted()?;
        // HOST(thread): the session image thread, which holds no Vm
        host::rename(&temporary.0, &image.file)?;
        // The image is whole and in place: it stays, whatever this says.
        // HOST(thread): the session image thread, which holds no Vm
        Ok(Landed { size, uncertain: host::sync_dir(parent).err() })
    }

    /// Take what became of TICKET; none while it is on its way.
    ///
    /// # Errors
    /// `Unknown` for a ticket never given, dropped or taken before.
    pub(crate) fn take(&self, ticket: u64) -> std::result::Result<Option<Outcome>, Unknown> {
        let mut queue = self.lock();
        let outcome = queue.ended.remove(&ticket).map(|(_, outcome)| outcome);
        if outcome.is_none() && !queue.holds(ticket) { return Err(Unknown); }
        Ok(outcome)
    }

    /// Wait up to TIMEOUT for TICKET to end.
    pub(crate) fn wait(&self, ticket: u64, timeout: Duration) {
        let _ = self.changed.wait_timeout_while(self.lock(), timeout, |queue| queue.holds(ticket));
    }
}

impl Queue {
    fn holds(&self, ticket: u64) -> bool {
        self.running.as_ref().is_some_and(|running| running.ticket == ticket && !running.dropped)
            || self.waiting.iter().any(|job| job.ticket == ticket)
    }
}

/// An image's temporary file, removed at the end of the work on it: once it
/// became the image, none has its name.
struct Temporary(PathBuf);

impl Drop for Temporary {
    // HOST(thread): the session image thread, which holds no Vm
    fn drop(&mut self) { let _ = host::remove_file(&self.0); }
}

/// FILE's directory, `.` for a bare name.
fn directory(file: &Path) -> &Path {
    file.parent().filter(|parent| !parent.as_os_str().is_empty()).unwrap_or(Path::new("."))
}

fn removed(file: &Path) -> Result<Landed> {
    // HOST(thread): the session image thread, which holds no Vm
    match host::remove_file(file) {
        Err(error) if error.kind() != ErrorKind::NotFound => Err(error),
        // HOST(thread): the session image thread, which holds no Vm
        _ => Ok(Landed { size: 0, uncertain: host::sync_dir(directory(file)).err() }),
    }
}

/// Write IMAGE into FILE: its parts, hashed as they go by, then the header
/// before them, whose length their number says. The size of it all. WANTED
/// is asked before each block.
fn fill(file: &mut File, image: &Image, wanted: impl Fn() -> Result<()>) -> Result<usize> {
    let start = MAGIC.len() + (1 + image.texts.len()) * LINE + 1;
    file.seek(SeekFrom::Start(start as u64))?;
    let mut size = start;
    let mut parts = Vec::with_capacity(1 + image.texts.len());
    let mut part = |kind, multibyte, blocks: &mut dyn Iterator<Item = std::borrow::Cow<'_, [u8]>>| -> Result<()> {
        use sha1::Digest;
        let (mut len, mut hash) = (0, sha1::Sha1::new());
        for block in blocks {
            wanted()?;
            hash.update(&block);
            // HOST(escape, thread): the session image thread, which holds no Vm
            file.write_all(&block)?;
            len += block.len();
        }
        size += len;
        parts.push((kind, len, multibyte, crate::digest::hex(&hash.finalize())));
        Ok(())
    };
    part("FORM", image.form_multibyte, &mut std::iter::once(image.form.as_slice().into()))?;
    for text in &image.texts { part("BLOB", text.multibyte(), &mut text.internal_blocks())?; }
    file.seek(SeekFrom::Start(0))?;
    // HOST(escape, thread): the session image thread, which holds no Vm
    file.write_all(&header(&parts))?;
    Ok(size)
}

/// A header line's length: every part's length is written in 20 digits, as
/// many as any takes.
const LINE: usize = "BLOB 00000000000000000000 1 ".len() + 40 + 1;

pub(crate) fn header(parts: &[(&str, usize, bool, String)]) -> Vec<u8> {
    let mut out = MAGIC.to_vec();
    for (kind, len, multibyte, digest) in parts {
        out.extend_from_slice(format!("{kind} {len:020} {} {digest}\n", u8::from(*multibyte)).as_bytes());
    }
    out.push(b'\n');
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc;
    use std::time::Instant;

    fn image(file: &Path, form: &str) -> Image {
        Image { file: file.into(), form: form.into(), form_multibyte: true, texts: Vec::new() }
    }

    fn writer() -> &'static Writer { Box::leak(Box::new(Writer::new())) }

    fn ended(writer: &Writer, ticket: u64) -> Outcome {
        let deadline = Instant::now() + Duration::from_secs(20);
        loop {
            if let Some(outcome) = writer.take(ticket).expect("a ticket on its way") { return outcome; }
            assert!(Instant::now() < deadline, "ticket {ticket} never ends");
            writer.wait(ticket, Duration::from_secs(1));
        }
    }

    /// A job for FILE that stands at the disk until the sender goes, then
    /// does AFTER.
    fn stuck(writer: &'static Writer, file: &Path, after: impl FnOnce() + Send + 'static) -> (u64, mpsc::Sender<()>) {
        let ((go, gone), (at, there)) = (mpsc::channel::<()>(), mpsc::channel());
        let ticket = writer.post(writer.lock(), file.into(), Box::new(move |_| {
            at.send(()).unwrap();
            let _ = gone.recv();
            after();
            Ok(Landed { size: 1, uncertain: None })
        })).unwrap();
        there.recv().unwrap();
        (ticket, go)
    }

    fn holds(file: &Path, form: &str) -> bool { std::fs::read(file).unwrap().ends_with(form.as_bytes()) }

    fn files(dir: &tempfile::TempDir) -> usize { std::fs::read_dir(dir).unwrap().count() }

    #[test]
    fn images_land_in_the_order_they_were_queued() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("s.image");
        let writer = writer();
        // The first is large, the last small: it must not overtake.
        let large = "x".repeat(8 << 20);
        let tickets: Vec<_> = [large.as_str(), "second", "third"].iter().map(|form| writer.write(image(&file, form)).unwrap()).collect();
        for ticket in tickets { assert!(ended(writer, ticket).unwrap().uncertain.is_none()); }
        assert!(holds(&file, "third"));
        assert_eq!(files(&dir), 1, "no temporary file stays");
    }

    #[test]
    fn nobody_waits_for_a_disk_that_stands_still() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("s.image");
        let writer = writer();
        let (ticket, go) = stuck(writer, &file, || ());
        let begun = Instant::now();
        assert!(writer.take(ticket).unwrap().is_none());
        assert!(!writer.idle());
        let next = writer.write(image(&file, "next")).unwrap();
        let removal = writer.remove(file.clone()).unwrap();
        writer.wait(removal, Duration::from_millis(20));
        assert!(begun.elapsed() < Duration::from_secs(2), "each call only posts and reads");
        assert!(writer.take(ticket).is_err() && writer.take(next).is_err(), "both were dropped");
        drop(go);
        ended(writer, removal).unwrap();
        assert_eq!(files(&dir), 0);
    }

    #[test]
    fn a_removal_outlasts_the_rename_it_comes_during() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("s.image");
        let writer = writer();
        let late = file.clone();
        let (_, go) = stuck(writer, &file, move || std::fs::write(late, "late").unwrap());
        let removal = writer.remove(file.clone()).unwrap();
        drop(go);
        ended(writer, removal).unwrap();
        assert_eq!(files(&dir), 0);
        // The next one is written as ever, and removing nothing is no error.
        ended(writer, writer.write(image(&file, "next")).unwrap()).unwrap();
        assert!(holds(&file, "next"));
        ended(writer, writer.remove(dir.path().join("other")).unwrap()).unwrap();
    }

    #[test]
    fn a_removal_forgets_what_became_of_the_file_before() {
        let dir = tempfile::tempdir().unwrap();
        let (file, other) = (dir.path().join("s.image"), dir.path().join("other"));
        let writer = writer();
        let written = writer.write(image(&file, "x")).unwrap();
        let kept = writer.write(image(&other, "x")).unwrap();
        writer.wait(kept, Duration::from_secs(20));
        let removal = writer.remove(file).unwrap();
        assert!(writer.take(written).is_err(), "nobody asks for it any more");
        assert!(ended(writer, kept).is_ok());
        ended(writer, removal).unwrap();
        assert!(writer.lock().ended.is_empty());
    }

    #[test]
    fn a_bare_name_is_in_the_current_directory() {
        assert_eq!(directory(Path::new("s.image")), Path::new("."));
        assert_eq!(directory(Path::new("/a/s.image")), Path::new("/a"));
    }

    #[test]
    fn a_dropped_image_replaces_nothing() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("s.image");
        let writer = writer();
        ended(writer, writer.write(image(&file, "kept")).unwrap()).unwrap();
        // As `remove' leaves it while its text is written.
        writer.post(writer.lock(), file.clone(), Box::new({
            let file = file.clone();
            move |writer| {
                writer.lock().running.as_mut().unwrap().dropped = true;
                writer.place(&image(&file, "dropped"))
            }
        })).unwrap();
        ended(writer, writer.write(image(&dir.path().join("other"), "x")).unwrap()).unwrap();
        assert!(holds(&file, "kept"));
        assert_eq!(files(&dir), 2, "no temporary file stays");
    }

    #[test]
    fn a_job_that_panics_fails_and_stops_no_other() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("s.image");
        let writer = writer();
        let broken = writer.post(writer.lock(), file.clone(), Box::new(|_| panic!("injected"))).unwrap();
        let next = writer.write(image(&file, "next")).unwrap();
        assert_eq!(ended(writer, broken).unwrap_err().file, file);
        ended(writer, next).unwrap();
        assert!(holds(&file, "next"));
        while !writer.idle() { std::thread::yield_now(); }
        ended(writer, writer.write(image(&file, "after")).unwrap()).unwrap();
        assert!(holds(&file, "after"));
    }

    /// A directory that may be written and not read cannot be synced.
    #[test]
    fn an_image_whose_directory_cannot_be_synced_is_in_place_and_uncertain() {
        use std::os::unix::fs::PermissionsExt;
        if rustix::process::getuid().is_root() { return; }
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("s.image");
        std::fs::set_permissions(&dir, PermissionsExt::from_mode(0o300)).unwrap();
        let writer = writer();
        let landed = ended(writer, writer.write(image(&file, "whole")).unwrap());
        std::fs::set_permissions(&dir, PermissionsExt::from_mode(0o700)).unwrap();
        assert_eq!(landed.unwrap().uncertain.unwrap().kind(), ErrorKind::PermissionDenied);
        assert!(holds(&file, "whole"));
    }

    #[test]
    fn a_failure_names_its_file_and_stops_no_other() {
        let dir = tempfile::tempdir().unwrap();
        let (file, nowhere) = (dir.path().join("s.image"), dir.path().join("gone/s.image"));
        let writer = writer();
        let failing = writer.write(image(&nowhere, "lost")).unwrap();
        let next = writer.write(image(&file, "next")).unwrap();
        assert_eq!(ended(writer, failing).unwrap_err().file, nowhere);
        assert!(writer.take(failing).is_err(), "an outcome is taken once");
        ended(writer, next).unwrap();
        assert!(holds(&file, "next"));
    }
}
