//! Decode images synchronously or in the background under the renderer's 32-bit IDs.
//! Only the VM and sequence cache widen those IDs to 64 bits.
use super::residency;
use romacs_imaging::decode::{SemanticImageDecoded, SemanticImageRequest, SemanticImageSource};
use romacs_vm::{ImageFacts, ImageQuery};
use std::collections::HashMap;
use std::path::PathBuf;
use std::fs::File;
use std::os::fd::OwnedFd;
use std::rc::{Rc, Weak};
use std::sync::{Arc, OnceLock};
use romacs_display_protocol::{ImageSequenceId, ImageSequenceRetirement};
use romacs_imaging::decode::{GifBlocks, SemanticImageDecoder};

/// Native composited frames share a source. Admission uses each request's
/// limit and the native canvas before geometry, mask and colors apply.
#[derive(Clone, PartialEq, Eq, Hash)]
enum Origin {
    File(PathBuf),
    Data(usize, u128, Option<String>),
}

type SourceKey = (String, Origin);

fn source_key(query: &ImageQuery) -> Option<SourceKey> {
    if !matches!(query.kind.as_str(), "gif" | "webp" | "png") { return None; }
    let origin = match &query.source {
        romacs_vm::ImageSource::File(path) => Origin::File(path.clone()),
        romacs_vm::ImageSource::Data { bytes, base_uri } =>
            Origin::Data(bytes.len(), romacs_vm::ImageSource::data_digest(bytes), base_uri.clone()),
    };
    Some((query.kind.clone(), origin))
}

#[cfg(target_os = "linux")]
mod changes {
    use super::{File, OwnedFd};
    use rustix::fs::inotify::{self, CreateFlags, ReadFlags, WatchFlags as Flags};
    use std::io;
    use std::os::fd::AsRawFd;

    pub fn queue() -> io::Result<OwnedFd> {
        Ok(inotify::init(CreateFlags::CLOEXEC | CreateFlags::NONBLOCK)?)
    }

    pub fn watch(queue: &OwnedFd, path: &std::path::Path, _: i32) -> io::Result<(i32, File)> {
        let file = File::open(path)?;
        let flags = Flags::MODIFY | Flags::ATTRIB | Flags::DELETE_SELF | Flags::MOVE_SELF | Flags::CLOSE_WRITE;
        let wd = inotify::add_watch(queue, format!("/proc/self/fd/{}", file.as_raw_fd()), flags)?;
        Ok((wd, file))
    }

    pub fn forget(queue: &OwnedFd, wd: i32) {
        let _ = inotify::remove_watch(queue, wd);
    }

    pub fn changed(queue: &OwnedFd) -> io::Result<Vec<i32>> {
        let mut buf = [std::mem::MaybeUninit::uninit(); 4096];
        let mut reader = inotify::Reader::new(queue, &mut buf);
        let mut changed = Vec::new();
        loop {
            let event = match reader.next() {
                Ok(event) => event,
                Err(rustix::io::Errno::AGAIN) => return Ok(changed),
                Err(error) => return Err(error.into()),
            };
            if event.events().intersects(ReadFlags::QUEUE_OVERFLOW | ReadFlags::UNMOUNT) {
                return Err(io::Error::other("lost image changes"));
            }
            changed.push(event.wd());
        }
    }
}

#[cfg(target_os = "macos")]
mod changes {
    use super::{File, OwnedFd};
    use std::io;

    pub fn queue() -> io::Result<OwnedFd> {
        let fd = rustix::event::kqueue::kqueue()?;
        rustix::io::fcntl_setfd(&fd, rustix::io::FdFlags::CLOEXEC)?;
        Ok(fd)
    }

    pub fn watch(queue: &OwnedFd, path: &std::path::Path, tag: i32) -> io::Result<(i32, File)> {
        Ok((tag, romacs_vm::ImageSource::watch_vnode(queue, path, tag)?))
    }

    pub fn forget(_: &OwnedFd, _: i32) {} // Closing the file removes its filter.

    pub fn changed(queue: &OwnedFd) -> io::Result<Vec<i32>> {
        use rustix::event::{PollFd, PollFlags, poll};
        let mut changed = Vec::new();
        let mut events = [PollFd::new(queue, PollFlags::IN)];
        while poll(&mut events, Some(&Default::default()))? != 0 {
            changed.extend(romacs_vm::ImageSource::changed_vnodes(queue)?);
        }
        Ok(changed)
    }
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
mod changes {
    use super::{File, OwnedFd};
    use std::io;
    pub fn queue() -> io::Result<OwnedFd> { Err(io::ErrorKind::Unsupported.into()) }
    pub fn watch(_: &OwnedFd, _: &std::path::Path, _: i32) -> io::Result<(i32, File)> { Err(io::ErrorKind::Unsupported.into()) }
    pub fn forget(_: &OwnedFd, _: i32) {}
    pub fn changed(_: &OwnedFd) -> io::Result<Vec<i32>> { Err(io::ErrorKind::Unsupported.into()) }
}

struct Watch {
    wd: i32,
    stamp: std::fs::Metadata,
    // kqueue needs its event-only descriptor. An inotify mark lives on its
    // own, so close the regular file promptly to allow unmounting.
    #[cfg(target_os = "macos")]
    _vnode: File,
}

/// One queue for the display, with a bounded set of watches. Errors,
/// overflow and unsupported hosts all fall back to private reads.
#[derive(Default)]
struct Watches {
    queue: Option<OwnedFd>,
    files: HashMap<ImageSequenceId, Watch>,
}

impl Watches {
    fn drain(&mut self) {
        let Some(queue) = &self.queue else { return };
        let Ok(changed) = changes::changed(queue) else {
            *self = Self::default();
            return;
        };
        if !changed.is_empty() {
            self.retain(|_, wd| !changed.contains(&wd));
        }
    }

    fn retain(&mut self, keep: impl Fn(ImageSequenceId, i32) -> bool) {
        let Some(queue) = &self.queue else { return };
        self.files.retain(|&id, watch| {
            if keep(id, watch.wd) { return true; }
            changes::forget(queue, watch.wd);
            false
        });
    }

    fn add(&mut self, id: ImageSequenceId, path: &std::path::Path) -> Option<()> {
        self.drain();
        if self.files.len() >= 32 { return None; }
        if self.queue.is_none() { self.queue = changes::queue().ok(); }
        let queue = self.queue.as_ref()?;
        let (wd, file) = changes::watch(queue, path, i32::try_from(id.get()).ok()?).ok()?;
        // A hard link may name an existing inotify watch.
        if self.files.values().any(|entry| entry.wd == wd) { return None; }
        let Some(stamp) = file.metadata().ok().filter(std::fs::Metadata::is_file) else {
            changes::forget(queue, wd);
            return None;
        };
        self.files.insert(id, Watch {
            wd, stamp,
            #[cfg(target_os = "macos")]
            _vnode: file,
        });
        Some(())
    }
}

/// Open and stat the exact descriptor to read before taking the shared
/// lock. The VM also needs that lock to settle unrelated images.
fn open_watched(watches: &SharedWatches, id: ImageSequenceId, path: &std::path::Path) -> Option<File> {
    use std::os::unix::fs::MetadataExt;
    let file = File::open(path).ok()?;
    let current = file.metadata().ok()?;
    let stamp = |m: &std::fs::Metadata| (m.dev(), m.ino(), m.len(), m.mtime(), m.mtime_nsec(), m.ctime(), m.ctime_nsec());
    let mut state = locked(watches);
    state.drain();
    let same = stamp(&current) == stamp(&state.files.get(&id)?.stamp);
    drop(state);
    same.then_some(file)
}

type SharedWatches = Arc<std::sync::Mutex<Watches>>;

fn locked(watches: &SharedWatches) -> std::sync::MutexGuard<'_, Watches> {
    watches.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

struct Generation {
    key: SourceKey,
    sequence: ImageSequenceId,
}

#[derive(Default)]
struct Owners {
    watches: SharedWatches,
    current: HashMap<SourceKey, Weak<Generation>>,
    textures: HashMap<u32, Rc<Generation>>,
}

impl Owners {
    fn acquire(&mut self, id: u32, key: SourceKey, sequence: ImageSequenceId) -> Option<ImageSequenceId> {
        let current = self.current.get(&key).and_then(Weak::upgrade);
        let generation = if let Some(active) = current.filter(|g| match &key.1 {
            Origin::File(path) => open_watched(&self.watches, g.sequence, path).is_some(),
            Origin::Data(..) => true,
        }) {
            active
        } else {
            if let Origin::File(path) = &key.1 {
                locked(&self.watches).add(sequence, path)?;
            }
            let generation = Rc::new(Generation { key, sequence });
            self.current.insert(generation.key.clone(), Rc::downgrade(&generation));
            generation
        };
        let sequence = generation.sequence;
        self.textures.insert(id, generation);
        Some(sequence)
    }

    fn release(&mut self, id: u32) -> Option<ImageSequenceId> {
        let Some(owner) = self.textures.remove(&id) else {
            // Private decodes use the full texture ID, disjoint from shared serials.
            return ImageSequenceId::new(u64::from(id));
        };
        let last = Rc::try_unwrap(owner).ok()?;
        if self.current.get(&last.key).is_some_and(|weak| weak.strong_count() == 0) {
            self.current.remove(&last.key);
        }
        if matches!(last.key.1, Origin::File(_)) { locked(&self.watches).retain(|seq, _| seq != last.sequence); }
        Some(last.sequence)
    }
}

struct Prepared {
    request: SemanticImageRequest,
    watches: Option<SharedWatches>,
    extensions: Option<Arc<OnceLock<GifBlocks>>>,
}

impl Prepared {
    fn decode(self, decoder: &SemanticImageDecoder) -> Decoded {
        let Self { request, watches, extensions } = self;
        let result = if let (Some(watches), SemanticImageSource::File(path)) = (watches, &request.source) {
            // Validate the actual descriptor before using the cache and again
            // after decoding. Never publish replacement bytes under an old id.
            let open = || open_watched(&watches, request.sequence, path.as_ref());
            let attempt = open().map(|file| decoder.decode_frame(request.clone(), Some(file)));
            if let Some(result) = attempt && open().is_some() {
                result
            } else {
                decoder.retire(ImageSequenceRetirement::One(request.sequence));
                SemanticImageDecoder::default().decode_frame(request, None)
            }
        } else {
            decoder.decode_frame(request, None)
        };
        let (pixels, blocks) = result.map_err(|diagnostic| diagnostic.message())?;
        if let Some(slot) = extensions { let _ = slot.set(blocks); }
        Ok(pixels)
    }
}

#[derive(Default)]
pub(super) struct Decodes {
    pub(super) decoder: std::sync::Arc<romacs_imaging::decode::SemanticImageDecoder>,
    pub(super) pixels: residency::Shared,
    /// How many image ids the master has allocated.
    next_image: u32,
    owners: Owners,
    /// The decode worker: images sized from their headers decode there,
    /// off the VM, and their results wait here until taken.
    worker: Option<Worker>,
    /// Finished decodes not yet taken, by image id.
    finished: HashMap<u32, Decoded>,
    pending: HashMap<u32, Delivery>,
    /// Wakes the GUI's wait when a decode finishes.
    pub(super) wake: Option<std::sync::Arc<dyn Fn() + Send + Sync>>,
    /// Set by the worker after each result it sends: `finished_decodes`
    /// looks at the worker's results only then, not on every call.
    landed: std::sync::Arc<std::sync::atomic::AtomicBool>,
}

enum Delivery {
    Wanted,
    Released,
}

fn head(source: &SemanticImageSource, limit: usize) -> Option<Vec<u8>> {
    match source {
        SemanticImageSource::File(path) => {
            use std::io::Read;
            let mut head = Vec::with_capacity(limit);
            std::fs::File::open(path).and_then(|f| f.take(limit as u64).read_to_end(&mut head)).ok()?;
            Some(head)
        }
        SemanticImageSource::Data { data, .. } => Some(data.as_slice()[..data.as_slice().len().min(limit)].to_vec()),
    }
}

type Decoded = Result<SemanticImageDecoded, String>;

/// What `finish_decode` and `finished_decodes` give an image the decode
/// worker left pending when it stopped.
const WORKER_STOPPED: &str = "the decode worker stopped";

/// The worker's end of its results: it sets LANDED and wakes WAKE after
/// each result it sends, and once more when it ends, a panicking decode
/// included, after closing the channel, so the GUI then finds it closed.
struct Outbox {
    results: Option<std::sync::mpsc::Sender<(u32, Decoded)>>,
    landed: std::sync::Arc<std::sync::atomic::AtomicBool>,
    wake: Option<std::sync::Arc<dyn Fn() + Send + Sync>>,
}

impl Outbox {
    /// Sends image ID's RESULT: false when nobody takes results any more.
    fn send(&self, id: u32, result: Decoded) -> bool {
        let sent = self.results.as_ref().is_some_and(|results| results.send((id, result)).is_ok());
        if sent { self.notify(); }
        sent
    }
    fn notify(&self) {
        self.landed.store(true, std::sync::atomic::Ordering::SeqCst);
        if let Some(wake) = &self.wake { wake(); }
    }
}

impl Drop for Outbox {
    fn drop(&mut self) {
        self.results = None;
        self.notify();
    }
}

/// A decode for the worker: the image id, its request, and its sequence's
/// reservation, held from submission so a flush while it is queued fences
/// it (it cannot repopulate the sequence cache).
type Job = (u32, Prepared,
            romacs_imaging::decode::SemanticImageSequenceReservation);

/// The decode worker's ends: jobs in, results out.
struct Worker {
    jobs: std::sync::mpsc::Sender<Job>,
    results: std::sync::mpsc::Receiver<(u32, Decoded)>,
}

impl Worker {
    /// A thread decoding with DECODER, setting LANDED and waking WAKE
    /// after each result and when it ends (`Outbox`).
    fn spawn(decoder: std::sync::Arc<romacs_imaging::decode::SemanticImageDecoder>,
             wake: Option<std::sync::Arc<dyn Fn() + Send + Sync>>,
             hold: Option<PathBuf>,
             landed: std::sync::Arc<std::sync::atomic::AtomicBool>) -> Option<Worker> {
        let (jobs, inbox) = std::sync::mpsc::channel::<Job>();
        let (results, receiver) = std::sync::mpsc::channel();
        let outbox = Outbox { results: Some(results), landed, wake };
        std::thread::Builder::new().name("image-decode".into()).spawn(move || {
            for (id, request, reservation) in inbox {
                while hold.as_ref().is_some_and(|p| p.exists()) { std::thread::sleep(std::time::Duration::from_millis(10)); }
                let result = request.decode(&decoder);
                drop(reservation);
                if !outbox.send(id, result) { break; }
            }
        }).ok()?;
        Some(Worker { jobs, results: receiver })
    }
}

impl Decodes {
    pub(super) fn start_worker(&mut self, hold: Option<PathBuf>) -> bool {
        self.worker = Worker::spawn(self.decoder.clone(), self.wake.clone(), hold, self.landed.clone());
        self.worker.is_some()
    }
    /// The worker's results sent so far, kept in `finished`; a worker
    /// found stopped is dropped (`worker_stopped`).
    fn take_sent(&mut self) {
        let Some(worker) = &self.worker else { return };
        loop {
            match worker.results.try_recv() {
                Ok((id, result)) => { self.finished.insert(id, result); }
                Err(std::sync::mpsc::TryRecvError::Empty) => return,
                Err(std::sync::mpsc::TryRecvError::Disconnected) => return self.worker_stopped(),
            }
        }
    }
    /// The worker has stopped, its channel found closed after the results
    /// it sent: every image still pending on it fails through `finished`
    /// (one released there is dropped), and the next decode starts a fresh
    /// worker.
    fn worker_stopped(&mut self) {
        self.worker = None;
        for &id in self.pending.keys() { self.finished.entry(id).or_insert_with(|| Err(WORKER_STOPPED.into())); }
    }
    /// A closed inbox refused JOB. Preserve any results already sent,
    /// settle requests lost with the thread and try this unsent job once.
    fn retry_unsent(&mut self, job: Job) -> Result<(), String> {
        self.take_sent();
        if self.worker.is_some() { self.worker_stopped(); }
        let id = job.0;
        if self.spawn_worker() && self.worker.as_ref().is_some_and(|worker| worker.jobs.send(job).is_ok()) { return Ok(()); }
        self.worker = None;
        self.release_image(id);
        Err(WORKER_STOPPED.into())
    }
    /// Start a worker.  `ROMACS_TEST_IMAGE_HOLD` keeps the live harness's
    /// decodes pending until the file goes.
    fn spawn_worker(&mut self) -> bool {
        self.start_worker(std::env::var_os("ROMACS_TEST_IMAGE_HOLD").map(PathBuf::from))
    }

    /// The final facts of DECODED, image ID, its pixels kept for the
    /// renderer: LANDED when a frame may have drawn it pending.
    fn decoded_facts(&mut self, id: u32, decoded: SemanticImageDecoded, landed: bool) -> ImageFacts {
        let metadata = decoded.metadata();
        let (width, height) = metadata.reported.dimensions();
        let facts = ImageFacts { id: u64::from(id), width, height, mask: metadata.mask.has_clipping_mask(),
                                            metadata: metadata.embedded.clone(),
                                            background: (!metadata.background_transparent).then_some(metadata.background),
                                            pending: false };
        if self.owners.textures.get(&id).is_some_and(|g| metadata.embedded.is_empty()
            || self.decoder.sequences.extent(g.sequence).is_none()) { self.release_sequence(id); }
        locked(&self.owners.watches).retain(|seq, _| self.decoder.sequences.in_use(seq));
        if landed { self.pixels.borrow_mut().land(id, decoded) } else { self.pixels.borrow_mut().hold(id, decoded) }
        facts
    }
    /// A finished decode of image ID, taken: its facts, or the loader's error.
    fn take_result(&mut self, id: u32, result: Decoded) -> Result<ImageFacts, String> {
        self.pending.remove(&id);
        match result {
            Ok(decoded) => Ok(self.decoded_facts(id, decoded, true)),
            Err(message) => { self.release_image(id); Err(message) }
        }
    }
    fn allocate(&mut self) -> Result<u32, String> {
        // The renderer's image ids are 32 bits; the VM's take the upper half,
        // apart from those the renderer allocates for itself (its toolbar).
        if self.next_image >= u32::MAX >> 1 { return Err("too many images loaded".into()); }
        self.next_image += 1;
        Ok((1u32 << 31) + self.next_image)
    }

    pub(super) fn register_rgba(&mut self, width: u32, height: u32, rgba: Vec<u8>) -> Result<u64, String> {
        use romacs_display_protocol::{ImageEmbeddedMetadata, ImageMaskKind, ImageNativeExtent, ImageRealization, ImageRotation, ImageSizeSpec};
        let len = (width as usize).checked_mul(height as usize).and_then(|n| n.checked_mul(4));
        if width == 0 || height == 0 || len != Some(rgba.len()) { return Err("Invalid RGBA dimensions".into()); }
        let geometry = ImageRealization::default().resolve_geometry(
            ImageSizeSpec::default(), ImageNativeExtent::new(width, height), ImageRotation::None,
        );
        let metadata = romacs_imaging::decode::Decode::metadata_from_rgba(
            geometry, &rgba, ImageMaskKind::None, ImageEmbeddedMetadata::default(),
        );
        let id = self.allocate()?;
        self.pixels.borrow_mut().hold(id, SemanticImageDecoded { metadata, geometry, data: rgba });
        Ok(u64::from(id))
    }

    /// The image id, the decode request and its source for QUERY, or the
    /// error GNU's loader gives for bytes plainly of another type.
    fn prepare(&mut self, query: ImageQuery) -> Result<(u32, Prepared), String> {
        use romacs_display_protocol::image_diagnostic::{ImageDiagnosticSubject, ImageFormatName, ImageLoadIdentity};
        use romacs_display_protocol::EncodedBytes;
        let id = self.allocate()?;
        // The sequence uses the serial without the renderer tag bit, so it also fits a vnode tag.
        let unique = ImageSequenceId::new(u64::from(self.next_image)).expect("image ids start at 1");
        let key = source_key(&query);
        let watches = matches!(key, Some((_, Origin::File(_)))).then(|| self.owners.watches.clone());
        let shared = key.and_then(|key| self.owners.acquire(id, key, unique));
        let sequence = shared.unwrap_or_else(|| ImageSequenceId::new(u64::from(id)).expect("allocated texture"));
        let (source, subject) = match query.source {
            romacs_vm::ImageSource::File(path) => {
                let path = path.to_string_lossy().into_owned();
                (SemanticImageSource::File(path.clone()), ImageDiagnosticSubject::File(path))
            }
            romacs_vm::ImageSource::Data { bytes, base_uri } => {
                let resources = base_uri.map_or(romacs_imaging::SvgResourceContext::Isolated,
                                                romacs_imaging::SvgResourceContext::BaseUri);
                (SemanticImageSource::Data { data: EncodedBytes::new(bytes), resources },
                 ImageDiagnosticSubject::Spec(format!("(image :type {} :data ...)", query.kind)))
            }
        };
        // GNU's loaders read only their own format: bytes that are plainly
        // another's fail as the declared type's loader reports them.
        let head = shared.is_none_or(|seq| seq == unique).then(|| head(&source, 512)).flatten();
        if let Some(found) = head.as_deref().and_then(romacs_imaging::image_probe::sniff_format) && found != query.kind {
            let diagnostic = romacs_display_protocol::image_diagnostic::ImageDiagnostic::NotAFormat {
                format: ImageFormatName::from_lisp_type(&query.kind), subject: subject.clone() };
            self.release_sequence(id);
            return Err(diagnostic.message());
        }
        let request = SemanticImageRequest {
            source, size: query.size, rotation: query.rotation, realization: query.realization, colors: query.colors,
            mask: query.mask, frame: query.frame,
            sequence, limit: query.limit,
            identity: ImageLoadIdentity::new(ImageFormatName::from_lisp_type(&query.kind), subject),
        };
        Ok((id, Prepared { request, watches, extensions: query.gif_extensions }))
    }

    pub(super) fn decode_image(&mut self, query: ImageQuery) -> Result<ImageFacts, String> {
        let (id, request) = self.prepare(query)?;
        self.decode_now(id, request)
    }

    fn decode_now(&mut self, id: u32, request: Prepared) -> Result<ImageFacts, String> {
        let decoded = request.decode(&self.decoder).inspect_err(|_| self.release_image(id))?;
        Ok(self.decoded_facts(id, decoded, false))
    }
    pub(super) fn begin_decode(&mut self, query: ImageQuery) -> Result<ImageFacts, String> {
        use romacs_imaging::image_probe::{ImageProbeSource, admit, probe_image_reported, probe_svg_reported};
        // Rasters size from their header, SVGs from their root tag; the
        // rest (XBM, XPM, PBM: small, and sized by Lisp-side data) decode
        // here, as before.
        let svg = query.kind == "svg";
        if !svg && !matches!(query.kind.as_str(), "png" | "jpeg" | "gif" | "webp" | "tiff") { return self.decode_image(query); }
        let (size, rotation, realization, limit) = (query.size, query.rotation, query.realization, query.limit);
        let (id, request) = self.prepare(query)?;
        let probe = |source: &SemanticImageSource| match source {
            SemanticImageSource::File(_) | SemanticImageSource::Data { .. } if svg => (true, head(source, 64 * 1024).and_then(|head| {
                probe_svg_reported(&head, size, rotation, realization)
            })),
            SemanticImageSource::File(path) => (admit(ImageProbeSource::File(path), limit).is_ok(),
                                                 probe_image_reported(ImageProbeSource::File(path), size, rotation, realization)),
            SemanticImageSource::Data { data, .. } => (admit(ImageProbeSource::Data(data.as_slice()), limit).is_ok(),
                                                        probe_image_reported(ImageProbeSource::Data(data.as_slice()), size, rotation, realization)),
        };
        let (admitted, reported) = self.decoder.sequences.extent(request.request.sequence).map_or_else(
            || probe(&request.request.source),
            |extent| (limit.permits(extent), Some(realization.resolve_geometry(size, extent, rotation).reported().dimensions())),
        );
        // Refused at admission, as the decode would refuse it.
        if !admitted {
            self.release_sequence(id);
            return Err(romacs_display_protocol::image_diagnostic::ImageDiagnostic::InvalidSize.message());
        }
        let Some((width, height)) = reported else { return self.decode_now(id, request) };
        if self.worker.is_none() { self.spawn_worker(); }
        let Some(worker) = &self.worker else { return self.decode_now(id, request) };
        let reservation = self.decoder.reserve_sequence(request.request.sequence);
        if let Err(unsent) = worker.jobs.send((id, request, reservation)) {
            self.retry_unsent(unsent.0)?;
        }
        self.pending.insert(id, Delivery::Wanted);
        Ok(ImageFacts { id: u64::from(id), width, height, mask: false, metadata: romacs_display_protocol::ImageEmbeddedMetadata::EMPTY,
                                   background: None, pending: true })
    }
    pub(super) fn finish_decode(&mut self, id: u32, quit: &dyn Fn() -> bool) -> Result<ImageFacts, String> {
        loop {
            if let Some(result) = self.finished.remove(&id) { return self.take_result(id, result); }
            let Some(worker) = &self.worker else { return Err("no decode worker".into()) };
            match worker.results.recv_timeout(std::time::Duration::from_millis(40)) {
                Ok((done, result)) => { self.finished.insert(done, result); }
                Err(std::sync::mpsc::RecvTimeoutError::Timeout) => if quit() { return Err(romacs_vm::DECODE_QUIT.into()) },
                Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => self.worker_stopped(),
            }
        }
    }
    pub(super) fn finished_decodes(&mut self) -> Vec<(u64, Result<ImageFacts, String>)> {
        // Asked on every pass of the loop and of a read: nothing finished
        // since the last call unless the worker said so, or a wait for
        // another image (`finish_decode') took a result on the way.
        if !self.landed.swap(false, std::sync::atomic::Ordering::SeqCst) && self.finished.is_empty() { return vec![]; }
        romacs_display_protocol::call_count::count("decode.results");
        self.take_sent();
        let mut out = vec![];
        for (id, result) in std::mem::take(&mut self.finished) {
            if matches!(self.pending.get(&id), Some(Delivery::Released)) {
                self.pending.remove(&id);
                continue;
            }
            out.push((u64::from(id), self.take_result(id, result)));
        }
        out
    }

    pub(super) fn release_image(&mut self, id: u32) {
        if let Some(delivery) = self.pending.get_mut(&id) { *delivery = Delivery::Released; }
        self.pixels.borrow_mut().release(id);
        self.release_sequence(id);
    }

    fn release_sequence(&mut self, id: u32) {
        if let Some(sequence) = self.owners.release(id) {
            self.decoder.retire(ImageSequenceRetirement::One(sequence));
        }
    }
}

#[cfg(test)]
mod tests;
