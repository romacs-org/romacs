//! Live images (lane live-image, S1): the live VM copied at idle into the
//! save arena (`arena::open_save`) and written as an image a worker adopts
//! in place of the world (`image::restore_live`).
//!
//! A pass copies the VM in steps (`Schema::copy_step`) of at most the
//! budget its caller gives, from the command loop's idle: the VM is read,
//! never written, and the copy's allocations come from the save arena
//! (`arena::Routing`), so it shares nothing with the live heap. If anything
//! ran between two steps (Lisp, or a collection, or an allocation through
//! the funnels), the pass is abandoned and its arena emptied whole; the
//! next one starts over. A completed copy is written by a thread of its
//! own, which owns it from then on, and the arena is emptied once it is
//! written. A worker of the image sees the session as it was when the
//! pass began: what was written since, it does not.
//!
//! Where it is written is the system's: Linux names a file in the images
//! directory (`/dev/shm`), Darwin publishes an unlinked memory file this
//! process alone holds (`arena::write_live`), handed to a worker by
//! descriptor at its spawn (`Vm::live_image_handoff`). Darwin's copy never
//! reaches a disk; Linux's is where the directory Lisp names is, memory
//! unless there is no `/dev/shm` or the user named a disk's.
use super::arena;
use crate::Vm;
use romacs_snapshot::{Copier, Partial, Schema};
use std::mem::ManuallyDrop;
use std::path::PathBuf;
use std::time::Duration;

/// What a step did (`Vm::live_image_step`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Stepped {
    /// No pass is running or asked for.
    Idle,
    /// The copy goes on at the next step.
    Copying,
    /// The pass ended without a copy: something ran since the last step, or
    /// the VM could not be copied (`Saver::refused`).
    Abandoned,
    /// The copy is done, and being written.
    Copied,
}

/// Where an image was published.
#[derive(Clone, Debug)]
pub enum Published {
    /// A file of the images directory, which a worker opens by name.
    File(PathBuf),
    /// An unlinked memory file only this process holds, which a worker
    /// spawned for it receives by descriptor. The worker can still write
    /// it, as this process can: a worker copies, never trusts, what it maps.
    Private(std::sync::Arc<std::fs::File>),
}

impl Published {
    /// The file it names, for a file.
    #[must_use]
    pub fn file(&self) -> Option<&std::path::Path> {
        match self {
            Self::File(path) => Some(path),
            Self::Private(_) => None,
        }
    }
}

/// One image written, and how its pass went.
#[derive(Clone, Debug)]
pub struct Written {
    pub image: Published,
    /// When it was written.
    pub at: std::time::SystemTime,
    pub generation: u32,
    pub pass: Report,
}

/// How a pass went: its steps, their CPU time on the VM's thread in
/// microseconds (median, 99th percentile and most), and the shared
/// allocations it copied once.
#[derive(Clone, Debug, Default)]
pub struct Report {
    pub steps: usize,
    pub cpu: [u32; 3],
    pub shared: usize,
}

/// The live image a session asks for (`romacs--live-image-start`): where
/// it goes, and the world it derives from.
#[derive(Clone)]
struct Asked {
    dir: PathBuf,
    world: [u8; 32],
}

/// A pass under way: the copy so far, in the save arena, and what the VM
/// was when the last step ended.
struct Pass {
    copier: ManuallyDrop<Copier>,
    partial: ManuallyDrop<Partial>,
    guard: Guard,
    generation: u32,
    /// The features loaded when it began (`Saver::features`).
    features: u64,
    /// Each step's CPU time, in microseconds.
    cpu: Vec<u32>,
}

/// What changes whenever anything runs in the VM: the calls entered (any
/// Lisp), what the funnels handed out, the last collection's epoch and the
/// function definitions.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Guard {
    calls: usize,
    allocated: u64,
    collected: u64,
    defined: u64,
}

impl Guard {
    fn of(vm: &Vm) -> Self {
        Self { calls: vm.calls_entered(), allocated: vm.allocation.allocated, collected: vm.allocation.since, defined: vm.world_version }
    }
}

/// This process's live images: the one asked for, the pass under way, the
/// writer, what the last ones did, and when the next is due. Never copied
/// (`Vm::live_image`).
#[derive(Default)]
pub(crate) struct Saver {
    asked: Option<Asked>,
    pass: Option<Pass>,
    /// The writer of the last pass copied, and the features its pass began with.
    writer: Option<(std::thread::JoinHandle<Result<Written, String>>, u64)>,
    last: Option<Written>,
    /// The image before the last, kept while a worker may still be
    /// starting from it: the next image written replaces it.
    previous: Option<Written>,
    /// Passes begun: the last one's number is its image's generation.
    passes: u32,
    /// The slots of `romacs-live-image-idle-delay` and `isolate-world`, once found.
    slots: Option<(usize, usize)>,
    /// The features loaded in this process (`provide`), counted: what makes
    /// the next image due.
    features: u64,
    /// The feature count the last pass written, or refused by its writer,
    /// began with: none is due again until a feature is loaded.
    attempted: Option<u64>,
    /// The collection epoch at which the last pass was refused as it began
    /// (`Vm::copy_at_rest`): none is due again until a collection.
    refused: Option<u64>,
    /// Whether this session's writer has swept the images directory of the
    /// images of sessions no longer running (`sweep`).
    swept: bool,
    /// Passes abandoned, and why the last one was.
    abandoned: u64,
    why: Option<String>,
}

impl Saver {
    /// Whether a pass should start: asked for, none running or writing.
    fn wants_start(&self) -> bool {
        self.asked.is_some() && self.pass.is_none() && self.writer.is_none()
    }

    /// Begin a pass, the VM being GUARD now, its copier with room for SHARED
    /// shared allocations; abandoned at once when no save arena could be
    /// opened, which a later pass tries again. Its beginning, from BEGAN
    /// (this thread's CPU time) on, is its first step.
    fn begin(&mut self, guard: Guard, shared: usize, began: Duration) {
        if let Err(why) = arena::open_save() {
            self.abandon(&why);
            return;
        }
        let copier = {
            let _routing = arena::Routing::begin();
            Copier::with_room(shared)
        };
        self.passes = self.passes.saturating_add(1);
        let pass = Pass { copier: ManuallyDrop::new(copier), partial: ManuallyDrop::new(Partial::default()), guard,
                          generation: self.passes, features: self.features, cpu: vec![cpu_since(began)] };
        self.pass = Some(pass);
    }

    /// Abandon the pass for WHY, or refuse one: its copy is given up with
    /// the arena, unread, and none starts until Lisp asks again
    /// (lisp/vm/live-image.el).
    fn abandon(&mut self, why: &str) {
        if self.pass.take().is_some() {
            arena::close_save();
        }
        self.asked = None;
        self.why = Some(why.to_owned());
        self.abandoned += 1;
    }

    /// The writer's outcome, once it ended: written or not, no pass is due
    /// again until a feature is loaded since the one it wrote.
    fn poll_writer(&mut self) {
        let Some((writer, features)) = self.writer.take_if(|(writer, _)| writer.is_finished()) else { return };
        self.attempted = Some(features);
        match writer.join() {
            Ok(Ok(written)) => {
                self.previous = self.last.take();
                self.last = Some(written);
            }
            Ok(Err(why)) => self.why = Some(why),
            Err(_) => self.why = Some("the live image's writer panicked".into()),
        }
    }

    /// One step of the pass under way on VM, of at most BUDGET.
    fn step(&mut self, vm: &Vm, budget: Duration) -> Stepped {
        let Some(pass) = &mut self.pass else { return Stepped::Idle };
        if pass.guard != Guard::of(vm) {
            self.abandon("the VM ran between two steps");
            return Stepped::Abandoned;
        }
        // HOST(Instant::now, pure): a step's start, for its budget and its report
        let start = std::time::Instant::now();
        let cpu = thread_cpu();
        pass.copier.until(Some(start + budget));
        let copied = {
            let Some(_routing) = arena::Routing::begin() else {
                self.abandon("the save arena is gone");
                return Stepped::Abandoned;
            };
            let (copier, partial) = (&mut *pass.copier, &mut *pass.partial);
            std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| vm.copy_step(partial, copier)))
        };
        match copied {
            Ok(None) => {
                pass.cpu.push(cpu_since(cpu));
                Stepped::Copying
            }
            Ok(Some(copy)) => {
                self.finish(copy, cpu);
                Stepped::Copied
            }
            Err(panic) => {
                let why = panic.downcast_ref::<String>().cloned().or_else(|| panic.downcast_ref::<&str>().map(|s| (*s).to_owned()));
                drop(panic);
                self.abandon(&format!("the copy panicked: {}", why.unwrap_or_default()));
                Stepped::Abandoned
            }
        }
    }

    /// The pass's COPY is done, in the step from CPU (its thread's CPU time)
    /// on: handed to a writer with the pass's bookkeeping, which the writer
    /// frees.
    fn finish(&mut self, copy: Vm, cpu: Duration) {
        let (Some(pass), Some(asked)) = (self.pass.take(), self.asked.take()) else { return };
        let Pass { copier, partial, generation, features, cpu: mut steps, .. } = pass;
        let shared = copier.shared_count();
        let copy = {
            let _routing = arena::Routing::begin();
            Copy { vm: Box::new(copy), copier: ManuallyDrop::into_inner(copier), partial: ManuallyDrop::into_inner(partial) }
        };
        steps.push(cpu_since(cpu));
        let report = Report { steps: steps.len(), cpu: quantiles(steps), shared };
        // The image before the last: the last stays while a worker may still
        // be starting from it. A private one goes as the next is taken.
        let replaced = self.previous.as_ref().and_then(|previous| previous.image.file()).map(std::path::Path::to_path_buf);
        let sweep = !std::mem::replace(&mut self.swept, true);
        let spawned = std::thread::Builder::new().name("romacs-live-image".into())
            // HOST(pure): starts a thread of this process, no outside resource (rule 5)
            .spawn(move || write(copy, &asked, generation, replaced, sweep, report));
        match spawned {
            Ok(writer) => self.writer = Some((writer, features)),
            Err(error) => {
                // The copy went with the closure the spawn dropped.
                arena::close_save();
                self.attempted = Some(features);
                self.why = Some(format!("no writer thread: {error}"));
            }
        }
    }
}

/// This thread's CPU time since FROM, in whole microseconds, saturated.
fn cpu_since(from: Duration) -> u32 {
    u32::try_from(thread_cpu().saturating_sub(from).as_micros()).unwrap_or(u32::MAX)
}

/// The median, 99th percentile and most of TIMES.
fn quantiles(mut times: Vec<u32>) -> [u32; 3] {
    times.sort_unstable();
    let Some(last) = times.len().checked_sub(1) else { return [0; 3] };
    // Measure p99 from the last step. Round a half step toward that end.
    let p99 = last - (last + 49) / 100;
    [times[last.div_ceil(2)], times[p99], times[last]]
}

/// This thread's CPU time so far.
fn thread_cpu() -> Duration {
    // HOST(rustix::query, pure): this thread's CPU clock, for a pass's report
    let now = rustix::time::clock_gettime(rustix::time::ClockId::ThreadCPUTime);
    Duration::new(u64::try_from(now.tv_sec).unwrap_or(0), u32::try_from(now.tv_nsec).unwrap_or(0))
}

/// A completed copy, which its writer thread owns, with the pass's
/// bookkeeping, which points into it.
struct Copy {
    vm: Box<Vm>,
    copier: Copier,
    partial: Partial,
}

// UNSAFE(a VM is !Send for its Rc's; the copy is moved to the one thread that uses it)
// SAFETY: every allocation the copy and the pass's bookkeeping hold was
// made by the pass, in the save arena (`arena::Routing`), and nothing
// outside them refers to any: no `Rc`, `Arc` or cell of the copy is shared
// with the live VM or any other value (`romacs_snapshot::copy`), and the
// copier's pointers are to the copy's. They are moved whole to the writer,
// which alone uses them from then on.
unsafe impl Send for Copy {}

/// The key of the live image of WORLD at GENERATION, for this build.
#[must_use]
pub fn live_key(world: &[u8; 32], generation: u32) -> [u8; 32] {
    use sha2::Digest;
    let mut hash = sha2::Sha256::new();
    hash.update(b"live image\n");
    hash.update(crate::isolate::build_id().as_bytes());
    hash.update(b"\n");
    hash.update(world);
    hash.update(generation.to_le_bytes());
    hash.finalize().into()
}

/// Remove from DIR the live images, and the files their writers left, of
/// sessions no longer running: `live-PID.GENERATION.rwi` or `.tmp`, PID no
/// process of this machine. A session removes its own as it ends
/// (`Vm::live_image_forget`); one that crashed left them.
#[cfg(not(target_os = "macos"))]
fn sweep_dead(dir: &std::path::Path) {
    // HOST(thread): the writer's thread, which holds no session's Vm, lists the images' directory
    let Ok(entries) = crate::host::read_dir(dir) else { return };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(pid) = name.to_str().and_then(image_pid) else { continue };
        // HOST(std::process::id, pure): this session's images are its own, never swept
        let alive = pid == std::process::id() || i32::try_from(pid).ok().and_then(rustix::process::Pid::from_raw).is_none_or(|pid| {
            // HOST(rustix::process, pure): signal 0 asks only whether PID is a process; it sends nothing
            rustix::process::test_kill_process(pid) != Err(rustix::io::Errno::SRCH)
        });
        if !alive {
            // HOST(thread): the writer's thread removes an image no running session holds
            let _ = crate::host::remove_file(entry.path());
        }
    }
}

/// The PID a live image's file NAME names, `live-PID.GENERATION.rwi` or
/// `.tmp`, each number decimal digits alone, and the PID one a process may
/// have (above 0, within an i32); None for any other name. A session names
/// its images by its own PID (`image_path`).
#[cfg(not(target_os = "macos"))]
fn image_pid(name: &str) -> Option<u32> {
    let rest = name.strip_prefix("live-")?;
    let rest = rest.strip_suffix(".rwi").or_else(|| rest.strip_suffix(".tmp"))?;
    let (pid, generation) = rest.split_once('.')?;
    let digits = |text: &str| (!text.is_empty() && text.bytes().all(|b| b.is_ascii_digit())).then(|| text.parse::<u32>().ok()).flatten();
    digits(generation)?;
    digits(pid).filter(|&pid| pid > 0 && i32::try_from(pid).is_ok())
}

/// The file of this session's live image at GENERATION in DIR.
#[cfg(not(target_os = "macos"))]
fn image_path(dir: &std::path::Path, generation: u32) -> PathBuf {
    // HOST(std::process::id, pure): the session's process names its images
    dir.join(format!("live-{}.{generation}.rwi", std::process::id()))
}

/// The save arena, given back when this goes: as its writer ends, or as a
/// panic unwinds it, so a later pass may hold it.
pub(super) struct Closing;

impl Drop for Closing {
    fn drop(&mut self) {
        arena::close_save();
    }
}

/// Write COPY as the live image ASKED for, at GENERATION, replacing the
/// image file REPLACED: settled in the arena and published (`publish`), at
/// idle priority. The arena is emptied either way. With SWEEP, the images
/// directory is swept first where images are files (`sweep_dead`).
fn write(copy: Copy, asked: &Asked, generation: u32, replaced: Option<PathBuf>, sweep: bool, pass: Report) -> Result<Written, String> {
    let closing = Closing;
    // Declared after the guard, so a panic drops the copy, whose blocks are
    // the arena's, before the arena is given back.
    let copy = copy;
    // Off a busy machine's CPUs while the session's threads want them: a
    // profile on a saturated host saw the session's threads wait on the run
    // queue behind the writer.
    crate::host::lower_thread_priority(crate::host::Priority::Idle);
    let published = publish(copy, &asked.dir, generation, live_key(&asked.world, generation), sweep);
    drop(closing);
    let image = published?;
    if let Some(replaced) = replaced.filter(|replaced| image.file() != Some(replaced.as_path())) {
        // HOST(thread): the writer's thread, which holds no session's Vm, removes the image it replaces
        let _ = crate::host::remove_file(replaced);
    }
    // HOST(SystemTime::now, pure): when the image was written, for its report
    Ok(Written { image, at: std::time::SystemTime::now(), generation, pass })
}

/// COPY settled in the save arena as the image KEY: its fields.
fn settle(copy: Copy, key: [u8; 32]) -> Result<arena::ImageFields, String> {
    let Copy { vm, copier, partial } = copy;
    // The pass's bookkeeping is the arena's: freed into it, with the copies
    // only weak pointers met (`Copier::rc_weak`).
    drop(partial);
    drop(copier);
    let routing = arena::Routing::begin().ok_or("the save arena is gone")?;
    let prepared = super::image::prepare_live(*vm, key);
    // A refusal is said outside the arena, which goes before it is read.
    drop(routing);
    prepared.map_err(|why| why.as_str().to_owned())
}

/// COPY published as the image KEY: a file of DIR at GENERATION, which a
/// worker opens by name, DIR swept first with SWEEP.
#[cfg(not(target_os = "macos"))]
fn publish(copy: Copy, dir: &std::path::Path, generation: u32, key: [u8; 32], sweep: bool) -> Result<Published, String> {
    if sweep {
        sweep_dead(dir);
    }
    write_copy(settle(copy, key)?, dir, generation).map(Published::File)
}

/// COPY published as the image KEY: an unlinked memory file this process
/// alone holds, which only a worker spawned for it receives
/// (`Vm::live_image_handoff`). The images directory is never touched: on
/// Darwin it would be a disk's.
#[cfg(target_os = "macos")]
fn publish(copy: Copy, _dir: &std::path::Path, _generation: u32, key: [u8; 32], _sweep: bool) -> Result<Published, String> {
    let fields = settle(copy, key)?;
    // UNSAFE(write_live's root is a promise only this caller can keep)
    // SAFETY: FIELDS' root is the box `prepare_live` leaked in the arena for
    // this image, which the image owns from here and its restore takes back.
    let file = unsafe { arena::write_live(fields) }.map_err(|e| format!("live image: {e}"))?;
    Ok(Published::Private(std::sync::Arc::new(file)))
}

/// FIELDS, settled in the save arena, written as a file of DIR at
/// GENERATION: its path.
#[cfg(not(target_os = "macos"))]
fn write_copy(fields: arena::ImageFields, dir: &std::path::Path, generation: u32) -> Result<PathBuf, String> {
    // Private as a world store is (under /dev/shm, any user may make a
    // directory): made 0700 where missing, never through a symlink, and in
    // no directory another user owns or may write.
    // HOST(thread): the writer's thread, which holds no session's Vm, makes the images' directory
    drop(crate::host::open_store_dir(dir, true).map_err(|e| format!("live image directory: {e}"))?);
    let path = image_path(dir, generation);
    put_image(&path, |file| {
        // UNSAFE(write_save's root is a promise only this caller can keep)
        // SAFETY: FIELDS' root is the box `prepare_live` leaked in the arena for
        // this image, which the image owns from here and its restore takes back.
        unsafe { arena::write_save(file, fields) }.map(|_| ())
    }).map_err(|e| format!("live image: {e}"))?;
    Ok(path)
}

/// The image's file at PATH: filled by WRITE under a temporary name, then
/// renamed. When either fails the temporary file is removed: each
/// generation has a name of its own, so the copies that failed on a full
/// `/dev/shm` would keep it full until a later session's sweep.
#[cfg(not(target_os = "macos"))]
fn put_image(path: &std::path::Path, write: impl FnOnce(&std::fs::File) -> std::io::Result<()>) -> std::io::Result<()> {
    let temporary = path.with_extension("tmp");
    // HOST(thread): the writer's thread, which holds no session's Vm, makes the image's file
    let file = crate::host::open_store_file(&temporary, crate::host::StoreOpen::Write { create: true, truncate: true })?;
    // Never synced: an image serves only this session's workers, which a
    // crash ends with it. On a disk, a sync made the kernel's write-out
    // (compression, encryption) take the session's CPUs as it wrote.
    // HOST(thread): the writer's thread, which holds no session's Vm, puts the image in place
    let put = write(&file).and_then(|()| crate::host::rename(&temporary, path));
    if put.is_err() {
        // HOST(thread): the writer's thread removes what it could not put in place
        let _ = crate::host::remove_file(&temporary);
    }
    put
}

impl Vm {
    /// Ask for a live image written to DIR, derived from the world WORLD
    /// (`romacs--live-image-start`): `live_image_begin` begins its pass.
    pub(crate) fn live_image_ask(&mut self, dir: PathBuf, world: [u8; 32]) {
        self.live_image.asked = Some(Asked { dir, world });
    }

    /// Remove this session's live images, as it ends cleanly: what a worker
    /// may start from goes with the session, an image its writer finished
    /// that nothing asked about since included. A writer still writing
    /// leaves its file, which the next session's sweep removes.
    pub fn live_image_forget(&mut self) {
        let saver = &mut self.live_image;
        saver.poll_writer();
        for written in saver.last.take().into_iter().chain(saver.previous.take()) {
            // A private image closes with its last descriptor here.
            if let Published::File(path) = written.image {
                // HOST(thread): the session's end removes the images it wrote
                let _ = crate::host::remove_file(path);
            }
        }
    }

    /// The private image of GENERATION, the last or the one before, for a
    /// worker spawned to boot from it (`romacs--isolate-start`); None for
    /// any other generation, or one published as a file, which a worker
    /// opens by name. Only a spawn that asks for that generation gets it.
    pub(crate) fn live_image_handoff(&mut self, generation: u32) -> Option<std::sync::Arc<std::fs::File>> {
        self.live_image.poll_writer();
        let saver = &self.live_image;
        saver.last.iter().chain(&saver.previous).find(|written| written.generation == generation)
            .and_then(|written| match &written.image {
                Published::Private(file) => Some(std::sync::Arc::clone(file)),
                Published::File(_) => None,
            })
    }

    /// The last live image's generation, None before one is written: what
    /// a spawn asks to choose its zygote (`romacs--live-image-generation`),
    /// without a list made or a file read.
    pub(crate) fn live_image_generation(&mut self) -> Option<u32> {
        self.live_image.poll_writer();
        self.live_image.last.as_ref().map(|last| last.generation)
    }

    /// This thread's CPU time now: where a pass's first step starts, taken
    /// before Lisp asks for it so that the ask is counted in it
    /// (`live_image_begin`).
    #[must_use]
    pub fn live_image_clock() -> Duration {
        thread_cpu()
    }

    /// Note a feature loaded (`provide`): the next live image is due.
    pub(crate) fn live_image_feature_loaded(&mut self) {
        self.live_image.features = self.live_image.features.wrapping_add(1);
    }

    /// Begin the pass of the live image Lisp just asked for
    /// (lisp/vm/live-image.el `romacs--live-image-ask`), when the VM is at
    /// rest (`copy_at_rest`); a refused one is not due again until a
    /// collection. Its first step counts from BEGAN (`live_image_clock`),
    /// taken before the ask. Whether a pass is under way: the command
    /// loop's quiet moment then steps it (romacs-vm-gui's `live_image`).
    pub fn live_image_begin(&mut self, began: Duration) -> bool {
        let mut saver = std::mem::take(&mut self.live_image);
        saver.poll_writer();
        if saver.wants_start() {
            match self.copy_at_rest() {
                Ok(()) => {
                    // The last pass's count and an eighth, or before the first
                    // twice the functions: each is shared, about half of them.
                    let shared = saver.last.as_ref().map_or(2 * self.functions.len(), |last| last.pass.shared + last.pass.shared / 8);
                    saver.begin(Guard::of(self), shared, began);
                }
                Err(why) => {
                    saver.refused = Some(self.allocation.since);
                    saver.abandon(&why);
                }
            }
        } else if saver.pass.is_none() {
            saver.asked = None;
        }
        self.live_image = saver;
        self.live_image_copying()
    }

    /// One step of the pass under way, of at most BUDGET. The command
    /// loop's idle calls it while no input waits (romacs-vm-gui).
    pub fn live_image_step(&mut self, budget: Duration) -> Stepped {
        let mut saver = std::mem::take(&mut self.live_image);
        saver.poll_writer();
        let stepped = saver.step(self, budget);
        self.live_image = saver;
        stepped
    }

    /// Abandon the live image's pass under way for WHY: the command
    /// loop's, as input, process output or a timer comes (romacs-vm-gui's
    /// `live_image`).
    pub fn live_image_abandon(&mut self, why: &str) {
        if self.live_image.asked.is_some() || self.live_image.pass.is_some() {
            self.live_image.abandon(why);
        }
    }

    /// How long until a live image is due, zero once it is: a save arena
    /// can be had here, the session restored from a world (`isolate-world`),
    /// idle for `romacs-live-image-idle-delay` seconds, no pass under way or being
    /// written, a feature loaded since the last pass written or refused by
    /// its writer, and a collection since the last refused as it began.
    /// None while it is not due for any other reason than time. Native and
    /// allocating nothing: the command loop asks at every idle check and
    /// every millisecond a paint is in flight.
    pub fn live_image_due(&mut self) -> Option<Duration> {
        if !arena::saves_possible() {
            return None;
        }
        let since = self.ui.idle_since?;
        self.live_image.poll_writer();
        let saver = &self.live_image;
        if saver.asked.is_some() || saver.pass.is_some() || saver.writer.is_some()
            || saver.attempted == Some(saver.features) || saver.refused == Some(self.allocation.since) {
            return None;
        }
        let (delay, world) = if let Some(slots) = saver.slots {
            slots
        } else {
            let slots = (self.slot("romacs-live-image-idle-delay"), self.slot("isolate-world"));
            *self.live_image.slots.insert(slots)
        };
        if matches!(self.var(world), crate::Value::NIL | crate::Value::UNBOUND) {
            return None;
        }
        let delay = self.live_image_delay(self.var(delay))?;
        Some(delay.saturating_sub(since.elapsed()))
    }

    fn live_image_delay(&self, delay: crate::Value) -> Option<Duration> {
        let seconds = if let Some(n) = delay.integer_value() {
            crate::numbers::bignum_ops::NumRef::Fix(n).to_f64()
        } else if let Some(crate::data::Object::Float(seconds)) = self.object_if(delay) {
            *seconds
        } else {
            return None;
        };
        Duration::try_from_secs_f64(seconds).ok()
    }

    /// Whether a live image's pass is under way: begun, not yet copied.
    #[must_use]
    pub fn live_image_copying(&self) -> bool {
        self.live_image.pass.is_some()
    }

    /// Why this VM cannot be copied now: execution state that only the
    /// running VM holds, which a copy cannot leave behind.
    pub(super) fn copy_at_rest(&self) -> Result<(), String> {
        let checks = [
            ("stack", self.mutator.stack.is_empty() && self.mutator.stack.depth() == 0 && self.owner_turns.none_parked()),
            ("dynamic", self.mutator.dynamic.is_empty()),
            ("eval_depth", self.mutator.eval_depth == 0),
            ("signal_handlers", self.mutator.signal_handlers.is_empty()),
            ("external_roots", self.mutator.external_roots.is_empty()),
            ("propagated_escape", self.mutator.propagated_escape.is_none()),
            ("running_engines", self.mutator.running_engines == 0),
            ("gc_holds", self.mutator.gc_holds == 0),
            ("unwinding", self.mutator.unwinding == 0),
            ("rooted_write", !self.mutator.rooted_write),
            ("deferred_writes", self.mutator.deferred_writes.is_empty()),
            // A frozen region's values point into a mapping of this process.
            ("regions", self.regions.none_attached()),
            // What the copy carries as it is, which a restore needs at rest:
            // no entry running.
            ("entries", self.mutator.entries == 0),
        ];
        if let Some((field, _)) = checks.iter().find(|(_, ok)| !ok) {
            return Err(format!("no live image: {field} is not at rest"));
        }
        Ok(())
    }

    /// The last live image written, without running Lisp
    /// (`romacs--live-image-state` runs it, which ends a pass).
    #[must_use]
    pub fn live_image_last(&self) -> Option<&Written> {
        self.live_image.last.as_ref()
    }

    /// Take the writer's outcome when it ended: what the state says next.
    pub(crate) fn live_image_poll(&mut self) {
        self.live_image.poll_writer();
    }

    /// The live images' state: (asked, running, abandoned, why the last
    /// pass ended without one, the last written).
    pub(crate) fn live_image_state(&self) -> (bool, bool, u64, Option<&str>, Option<&Written>) {
        let saver = &self.live_image;
        (saver.asked.is_some(), saver.pass.is_some() || saver.writer.is_some(), saver.abandoned, saver.why.as_deref(), saver.last.as_ref())
    }
}

#[test]
fn report_ranks_round_halfway_toward_the_slower_step() {
    assert_eq!(quantiles(Vec::new()), [0; 3]);
    assert_eq!(quantiles(vec![8, 1, 3, 5]), [5, 8, 8]);
    assert_eq!(quantiles((0..=50).collect()), [25, 50, 50]);
    assert_eq!(quantiles((0..=51).collect()), [26, 50, 51]);
    assert_eq!(quantiles((0..=150).collect()), [75, 149, 150]);
}

#[test]
fn live_image_delay_accepts_only_nonnegative_fixnums_and_finite_durations() {
    use crate::Value;
    let mut vm = Vm::new();
    let fractional = vm.allocate_float(0.125);
    let infinite = vm.allocate_float(f64::INFINITY);
    let big = vm.bigint((1_u64 << 61).into());
    for invalid in [Value::NIL, Value::integer(-1).unwrap(), infinite, big] {
        assert_eq!(vm.live_image_delay(invalid), None);
    }
    assert_eq!(vm.live_image_delay(fractional), Some(Duration::from_millis(125)));
    let max = Value::integer(Value::MAX_FIXNUM).unwrap();
    assert_eq!(vm.live_image_delay(max), Some(Duration::from_secs(1 << 61)));
}

#[test]
fn only_a_held_private_generation_is_handed_to_a_worker() {
    let mut vm = Vm::new();
    let written = |generation, image| Written { image, at: std::time::UNIX_EPOCH, generation, pass: Report::default() };
    let private = std::sync::Arc::new(tempfile::tempfile().unwrap());
    vm.live_image.previous = Some(written(2, Published::File(PathBuf::from("/dev/shm/live-1.2.rwi"))));
    vm.live_image.last = Some(written(3, Published::Private(std::sync::Arc::clone(&private))));
    assert!(vm.live_image_handoff(3).is_some_and(|handed| std::sync::Arc::ptr_eq(&handed, &private)));
    assert!(vm.live_image_handoff(2).is_none(), "a file is opened by name, never handed");
    assert!(vm.live_image_handoff(1).is_none(), "a generation no longer held");
    assert!(vm.live_image_handoff(4).is_none(), "a generation not yet written");
    vm.live_image.previous = None;
    vm.live_image_forget();
    assert!(vm.live_image_handoff(3).is_none(), "forgotten with the session");
    assert_eq!(std::sync::Arc::strong_count(&private), 1, "the session holds no descriptor of it");
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_session_that_ends_removes_an_image_finished_since_it_last_asked() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("live-1.1.rwi");
        std::fs::write(&path, b"image").unwrap();
        let written = Written { image: Published::File(path.clone()), at: std::time::UNIX_EPOCH, generation: 1, pass: Report::default() };
        let writer = std::thread::spawn(move || Ok(written));
        while !writer.is_finished() {
            std::thread::yield_now();
        }
        let mut vm = Vm::new();
        vm.live_image.writer = Some((writer, 0));
        vm.live_image_forget();
        assert!(!path.exists());
    }

    #[cfg(not(target_os = "macos"))]
    #[test]
    fn an_image_that_cannot_be_put_in_place_leaves_no_copy() {
        use std::io::Write;
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("live-1.1.rwi");
        let fill = |mut file: &std::fs::File| file.write_all(b"private");
        let result = put_image(&path, |file| fill(file).and(Err(std::io::ErrorKind::StorageFull.into())));
        assert_eq!(result.unwrap_err().kind(), std::io::ErrorKind::StorageFull);
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 0, "a write that failed");
        // A directory in the image's place refuses the rename.
        std::fs::create_dir(&path).unwrap();
        assert!(put_image(&path, fill).is_err());
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 1, "a rename that failed leaves the directory alone");
        std::fs::remove_dir(&path).unwrap();
        put_image(&path, fill).unwrap();
        assert_eq!(std::fs::read(&path).unwrap(), b"private");
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 1, "the image alone");
    }

    #[cfg(not(target_os = "macos"))]
    #[test]
    fn a_sweep_removes_only_dead_sessions_images() {
        for (name, pid) in [("live-42.3.rwi", 42), ("live-42.3.tmp", 42), ("live-2147483647.0.rwi", 2_147_483_647)] {
            assert_eq!(image_pid(name), Some(pid), "{name}");
        }
        for name in ["live-0.1.rwi", "live-+5.1.rwi", "live-2147483648.1.rwi", "live-42.rwi", "live-42..rwi", "live-.3.rwi",
                     "live-42.3.4.rwi", "live-42.4294967296.rwi", "live-42.3", "live-42.3.txt", "42.3.rwi"] {
            assert_eq!(image_pid(name), None, "{name}");
        }
        let dir = tempfile::tempdir().unwrap();
        let own = format!("live-{}.1.rwi", std::process::id());
        // The greatest PID is past any the kernel gives out; 1 always runs.
        let kept = [own.as_str(), "live-1.1.rwi", "live-2147483647.rwi", "notes"];
        for name in kept.iter().chain(&["live-2147483647.1.rwi", "live-2147483647.2.tmp"]) {
            std::fs::write(dir.path().join(name), b"").unwrap();
        }
        sweep_dead(dir.path());
        let mut left: Vec<_> = std::fs::read_dir(&dir).unwrap().map(|entry| entry.unwrap().file_name().into_string().unwrap()).collect();
        left.sort();
        let mut kept = kept.map(str::to_owned);
        kept.sort();
        assert_eq!(left, kept);
    }
}
