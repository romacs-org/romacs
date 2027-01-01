//! The session's side of its web pages: the `BrowserHost` the VM talks to.
//!
//! One helper process (`romacs-browser`) hosts every page. The first `open`
//! (and the first after the helper died) asks the service thread to start
//! one (`browser_start.rs`) and returns at once: requests wait in order in
//! the link (`browser_link.rs`) until the helper is ready, then go out,
//! and a start that fails ends every waiting page with a `start-failed`
//! event. A reader thread applies the helper's pushes to the mirror
//! (`browser_mirror.rs`), wakes a waiting call's descriptor, and wakes the
//! session's wait for page events and deferred replies, setting the flag the idle round
//! reads (`romacs_vm::BrowserHost::pending_flag`). When the helper ends,
//! every page is dead and every waiting call fails.
//!
//! The service thread spawns every helper, and ends every one the session
//! lets go of: the evaluator's thread never waits on a helper. It lives as
//! long as the service, which the helper's parent-death signal needs: it
//! follows the thread that spawned it, not the process.
//!
//! A page's decision (a helper runs, starts, or must), its entry in the
//! mirror and its first request are one step under the link's lock, then
//! the mirror's: a helper's reader that ends meanwhile sees a generation
//! that is no longer its own, and leaves the page alone.

use std::cell::RefCell;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{Receiver, Sender};
use std::sync::{Arc, Mutex, MutexGuard, Weak};
use std::time::Duration;

use romacs_browser_proto::{self as proto, Request, Viewport};
use romacs_keeper::spawn::Child;
use romacs_record::{Decoder, channel};
use romacs_vm::{BrowserCallError, BrowserEvent, BrowserGo, BrowserHost, BrowserKey, BrowserOpen, BrowserPageState, BrowserStatus, BrowserTicket};

use crate::browser_link::{self, Destination, Link, Owned, Retired, Wire, lock, wire};
pub use crate::browser_link::Shutdown;
use crate::browser_log::{self, BrowserLog};
use crate::browser_mirror::Mirror;
use crate::browser_start::{self, Helper, Start, Target};

/// What the reader thread and the session share.
struct Shared {
    mirror: Mutex<Mirror>,
    pending: Arc<AtomicBool>,
    wake: Arc<dyn Fn() + Send + Sync>,
}

impl Shared {
    fn mirror(&self) -> MutexGuard<'_, Mirror> { self.mirror.lock().unwrap_or_else(std::sync::PoisonError::into_inner) }

    /// Publish whether events wait, and wake the session's wait if they do.
    fn publish(&self, mirror: &Mirror) {
        let pending = mirror.pending();
        self.pending.store(pending, Ordering::Release);
        if pending { (self.wake)(); }
    }
}

/// A descriptor its waiter blocks on, and the mirror's copy that wakes it.
fn eventfd() -> Result<(std::os::fd::OwnedFd, std::os::fd::OwnedFd), String> {
    let ours = romacs_vm::host::eventfd().map_err(|e| e.to_string())?;
    let theirs = ours.try_clone().map_err(|e| e.to_string())?;
    Ok((ours, theirs))
}

/// The service thread's work, done in order.
enum Job {
    /// End a helper the session let go of.
    End(Retired),
    /// Start a helper for the open that asked, serving the mirror's
    /// GENERATION.
    Start { open: BrowserOpen, generation: u64 },
}

/// The display a GUI session's helper presents to.
pub trait Frames: Send + Sync {
    /// How the helper should present frames for this display: validated
    /// DMA-BUF formats when the renderer imports them, shared memory
    /// (`surface-frames` v1) otherwise, or headless when presentation is
    /// disabled. Queried afresh on each start so late device initialization
    /// is never treated as permanent lack of DMA-BUF support.
    fn presentation(&self) -> proto::Presentation;
    /// Hand the display end of a helper's frame socket to the display,
    /// which reads the helper's paints from it.
    ///
    /// # Errors
    /// The display did not take it.
    fn attach(&self, stream: UnixStream) -> Result<(), String>;
}

/// Map a GUI display's raw `(render_node, formats)` DMA-BUF fact to a typed
/// [`proto::Presentation`]: validated DMA-BUF when available, else shared memory.
pub(crate) fn presentation_from_browser_display(display: Option<(u64, Vec<(u32, u64)>)>) -> proto::Presentation {
    match display.and_then(|(node, formats)| proto::DmabufDisplay::from_raw(node, formats).ok()) {
        Some(dmabuf) => proto::Presentation::Dmabuf(dmabuf),
        None => proto::Presentation::Shm,
    }
}

/// The window's renderer: it imports DMA-BUF frames when its device reports
/// validated formats, and uses shared-memory frames otherwise.
impl Frames for romacs_display_runtime::paint_host::PaintSender {
    fn presentation(&self) -> proto::Presentation { presentation_from_browser_display(self.browser_display()) }

    fn attach(&self, stream: UnixStream) -> Result<(), String> {
        self.reattach_external_frames(self.browser_stream(), stream)?.then_some(()).ok_or_else(|| "the display's channel is full".to_owned())
    }
}

/// Why a GUI session's helper runs headless, for `romacs-browser-status`.
const HEADLESS: &str = "The browser runs headless: the renderer has no device that imports its frames yet.";

/// Where the service's helpers run: the directories their temporary
/// profiles and staged runtimes go in, and the display they paint for, in
/// a GUI session.
#[derive(Clone)]
struct Place {
    root: Root,
    stages: PathBuf,
    frames: Option<Arc<dyn Frames>>,
    log: BrowserLog,
}

/// The session's pages, behind one helper.
pub struct Service {
    shared: Arc<Shared>,
    owned: Arc<Mutex<Owned>>,
    place: Place,
    /// The service thread's queue, once it runs.
    jobs: Option<Arc<Sender<Job>>>,
    next_page: u64,
    next_request: u64,
}

impl Service {
    /// A service with no helper yet, which wakes the session's wait with WAKE.
    #[must_use]
    pub fn new(wake: Arc<dyn Fn() + Send + Sync>) -> Self {
        let shared = Arc::new(Shared { mirror: Mutex::default(), pending: Arc::default(), wake });
        let var = |name| std::env::var_os(name).map(PathBuf::from);
        let root = Root::new(var("XDG_RUNTIME_DIR"), var("TMPDIR"), rustix::process::geteuid().as_raw());
        Self { shared, owned: Arc::default(), place: Place { root, stages: browser_start::stage_root(), frames: None, log: BrowserLog::default_env() }, jobs: None, next_page: 0, next_request: 0 }
    }

    /// The service with its helpers painting for FRAMES.
    #[must_use]
    pub fn with_frames(mut self, frames: Arc<dyn Frames>) -> Self {
        self.place.frames = Some(frames);
        self
    }

    /// The handle that ends the helper where the session exits without
    /// dropping the service.
    #[must_use]
    pub fn shutdown_handle(&self) -> Shutdown { Shutdown(self.owned.clone()) }

    fn owned(&self) -> MutexGuard<'_, Owned> { lock(&self.owned) }

    /// Queue JOB for the service thread, starting the thread the first time.
    fn post(&mut self, job: Job) -> Result<(), String> {
        if self.jobs.is_none() {
            let (jobs, queue) = std::sync::mpsc::channel();
            let jobs = Arc::new(jobs);
            let enqueue = Arc::downgrade(&jobs);
            let (shared, owned, place) = (self.shared.clone(), self.owned.clone(), self.place.clone());
            std::thread::Builder::new().name("browser-service".into()).spawn(move || serve(&queue, &enqueue, &shared, &owned, &place))
                .map_err(|e| format!("No browser service thread: {e}"))?;
            self.jobs = Some(jobs);
        }
        let jobs = self.jobs.as_ref().ok_or("No browser service thread")?;
        jobs.send(job).map_err(|_| "The browser service thread ended".to_owned())
    }

    /// Hand RETIRED to the service thread to end, if there is anything.
    fn retire(&mut self, retired: Retired) {
        if !retired.is_empty() { let _ = self.post(Job::End(retired)); }
    }

    /// Send REQUEST to the helper, or queue it behind its start.
    fn send(&self, request: &Request) -> Result<(), String> {
        self.send_wire(wire(request)?)
    }

    /// Register the answer before enqueueing, including for a call
    /// refused immediately because its page already asks a question.
    fn submit_call(&mut self, page: u64, method: &str, params: &str, ready: Option<std::os::fd::OwnedFd>) -> Result<u64, String> {
        self.page(page)?;
        let id = self.next_request + 1;
        self.next_request = id;
        let request = Request::Call { page, request: id, method: method.to_owned(), params: params.to_owned() };
        let wire = wire(&request)?;
        let owner = matches!(wire.destination, Destination::Page(_)).then_some(page);
        let to_send = self.shared.mirror().expect_reply(id, owner, ready)?;
        if to_send && let Err(error) = self.send_wire(wire) {
            self.shared.mirror().cancel(id);
            return Err(error);
        }
        Ok(id)
    }

    fn send_wire(&self, wire: Wire) -> Result<(), String> {
        let mut owned = self.owned();
        // Negotiation may have refused this page since the caller checked it.
        match wire.destination {
            Destination::Close(page) => {
                let mut mirror = self.shared.mirror();
                if mirror.request_close(page)? {
                    self.shared.publish(&mirror);
                    return Ok(());
                }
            }
            Destination::Page(page) if !self.shared.mirror().hosted(page) => return Err(format!("Browser page {page} is no longer available")),
            _ => {}
        }
        owned.enqueue(wire).map_err(|()| self.shared.mirror().gone.clone().unwrap_or_else(|| "The browser is not running".to_owned()))
    }

    /// Send the request MAKE gives for PAGE's load serial, a new one when it
    /// starts a load (LOADS). The serial is taken only once the request has
    /// passed the size check: one refused must leave the page settled, or
    /// a wait on it would never end. A serial's width is fixed, so the
    /// request with the current one is the size of the one sent.
    fn send_load(&self, page: u64, loads: bool, make: impl Fn(u32) -> Request) -> Result<(), String> {
        let current = self.shared.mirror().load_serial(page, false)?;
        wire(&make(current))?;
        let load = self.shared.mirror().load_serial(page, loads)?;
        self.send(&make(load))
    }

    /// Tell PAGE how it is shown, with REQUEST. One that died is told
    /// nothing, and that is no failure: a start may fail while Lisp still
    /// opens its page, and the page's own event says so next. The link and
    /// the mirror end as one step, so a request no link takes finds the
    /// page dead.
    fn show(&self, page: u64, request: &Request) -> Result<(), String> {
        self.page(page)?;
        self.send(request).or_else(|why| if self.shared.mirror().state(page)?.dead { Ok(()) } else { Err(why) })
    }

    /// PAGE, if it is one of this session's.
    fn page(&self, page: u64) -> Result<u64, String> { self.shared.mirror().state(page).map(|_| page) }

    /// Enter page PAGE for OPEN and queue its WIRE, as one step: on the
    /// running or starting helper, else on a new start, whose generation
    /// comes back with the helper it lets go of.
    fn enter(&self, page: u64, open: &BrowserOpen, wire: Wire) -> Result<(Retired, Option<u64>), String> {
        let mut owned = self.owned();
        let mut mirror = self.shared.mirror();
        let serving = match &owned.link {
            Link::Running(connection) if mirror.gone.is_none() => {
                if open.private { browser_link::private_support(connection.control_version)?; }
                true
            }
            Link::Starting(_) => true,
            _ => false,
        };
        let (retired, generation) = if serving { (Retired::default(), None) } else {
            let generation = mirror.generation + 1;
            let queue = vec![popup_ids(generation)?];
            let retired = owned.let_go();
            (owned.link, owned.error) = (Link::Starting(queue), None);
            mirror.gone = None;
            mirror.generation = generation;
            (retired, Some(generation))
        };
        mirror.open(page, &open.url, open.private);
        let _ = owned.enqueue(wire);
        Ok((retired, generation))
    }
}

impl Drop for Service {
    fn drop(&mut self) { self.shutdown_handle().run(); }
}

/// The service thread: end and start helpers as the jobs say, until the
/// service is dropped.
fn serve(jobs: &Receiver<Job>, enqueue: &Weak<Sender<Job>>, shared: &Arc<Shared>, owned: &Arc<Mutex<Owned>>, place: &Place) {
    for job in jobs {
        match job {
            Job::End(retired) => { let _ = browser_link::end(retired, owned); }
            Job::Start { open, generation } => {
                let made = RefCell::new(Vec::new());
                let started = start(&open, shared, owned, generation, place, &made);
                settle(enqueue, shared, owned, generation, started, &made.into_inner());
            }
        }
    }
}

/// A ready helper for OPEN, from the first runtime that gives one, unless
/// the session gives up on start GENERATION first, staged and with any
/// temporary profile in PLACE: framed for its display when that imports,
/// else headless, saying why when there was a display. Each
/// temporary profile it makes is noted in MADE.
fn start(open: &BrowserOpen, shared: &Shared, owned: &Arc<Mutex<Owned>>, generation: u64, place: &Place,
         made: &RefCell<Vec<PathBuf>>) -> Result<Helper, String> {
    let helper = open.helper.clone().unwrap_or_else(default_helper);
    let frames = place.frames.as_deref();
    let temporary = || {
        let dir = temporary_profile(&place.root)?;
        lock(owned).temporary.push(dir.clone());
        made.borrow_mut().push(dir.clone());
        Ok(dir)
    };
    let profile = match &open.profile {
        Some(dir) => { std::fs::create_dir_all(dir).map_err(|e| format!("The browser profile {}: {e}", dir.display()))?; dir.clone() }
        None => temporary().map_err(|e| format!("No temporary browser profile: {e}"))?,
    };
    let waiting = |child: Option<&Child>| wait_on(owned, shared, generation, child);
    let wanted = || starting(&lock(owned), shared, generation);
    let attach = |stream| frames.ok_or_else(|| "no display".to_owned())?.attach(stream);
    let target = match frames.map(Frames::presentation) {
        None | Some(proto::Presentation::Headless) => Target::Headless,
        Some(proto::Presentation::Shm) => Target::Shm { attach: &attach },
        Some(proto::Presentation::Dmabuf(display)) => Target::Dmabuf { display, attach: &attach },
    };
    let headless = frames.is_some() && matches!(target, Target::Headless);
    let mut helper = browser_start::start(&Start { cef_path: &open.cef_path, helper: &helper, profile: &profile, temporary_profile: open.profile.is_none(),
                                                   stage_root: &place.stages, temporary: &temporary, waiting: &waiting, wanted: &wanted,
                                                   target, log: &place.log })?;
    if headless {
        helper.headless = Some(HEADLESS.to_owned());
    }
    Ok(helper)
}

/// Whether the session, its link OWNED, still waits on start GENERATION.
fn starting(owned: &Owned, shared: &Shared, generation: u64) -> bool {
    matches!(owned.link, Link::Starting(_)) && shared.mirror().generation == generation
}

/// Have start GENERATION wait on CHILD, or on none, in place of the helper
/// it waited on, and whether a shutdown can now end CHILD: not when the
/// session gave the start up while CHILD was being made, for that shutdown
/// has passed.
fn wait_on(owned: &Mutex<Owned>, shared: &Shared, generation: u64, child: Option<&Child>) -> bool {
    let mut owned = lock(owned);
    if let Some((pid, pidfd)) = owned.waiting.take()
        && !browser_start::exits_within(&pidfd, Duration::ZERO)
    {
        owned.ending.push((pid, pidfd));
    }
    if !starting(&owned, shared, generation) { return false; }
    owned.waiting = child.and_then(|child| Some((child.pid, child.pidfd.try_clone().ok()?)));
    owned.waiting.is_some()
}

/// Settle the start of GENERATION: a ready helper takes the queued
/// requests, in order, and a reader; a failure ends the waiting pages. A
/// start the session no longer waits on (shut down, or started again) is
/// ended. The temporary profiles MADE that no running helper uses go: each
/// helper that used one has exited.
fn settle(enqueue: &Weak<Sender<Job>>, shared: &Arc<Shared>, owned: &Arc<Mutex<Owned>>, generation: u64, started: Result<Helper, String>, made: &[PathBuf]) {
    let kept = started.as_ref().ok().map(|helper| helper.profile.clone());
    let (running, exited, failure) = match started.map(|helper| connect(enqueue, shared, owned, generation, helper, made)) {
        Ok(Ok((running, exited))) => (running, exited, None),
        Ok(Err((exited, error))) => (false, exited, Some(error)),
        Err(error) => {
            let mut link = lock(owned);
            link.ending.retain(|(_, pidfd)| !browser_start::exits_within(pidfd, Duration::ZERO));
            (false, link.ending.is_empty(), Some(error))
        }
    };
    if let Some(error) = failure { fail_start(shared, owned, generation, &error); }
    if exited {
        for dir in made.iter().filter(|dir| !running || Some(*dir) != kept.as_ref()) { browser_link::remove_profile(owned, dir); }
    }
}

/// The start of GENERATION failed with ERROR, if the session still waits
/// on it: the link is idle with the error, and every waiting page ends
/// with a `start-failed` event.
fn fail_start(shared: &Shared, owned: &Mutex<Owned>, generation: u64, error: &str) {
    let mut link = lock(owned);
    let mut mirror = shared.mirror();
    if mirror.generation == generation && matches!(link.link, Link::Starting(_)) {
        (link.link, link.error) = (Link::Idle, Some(error.to_owned()));
        mirror.fail_start(error);
        shared.publish(&mirror);
    }
}

/// Move HELPER's child into `ending` under LOCK, end it outside LOCK, and
/// return whether its exit was observed.
fn end_unwanted(owned: &Mutex<Owned>, mut link: MutexGuard<'_, Owned>, helper: &Helper) -> bool {
    link.waiting = None;
    if let Ok(pidfd) = helper.child.pidfd.try_clone() {
        link.ending.push((helper.child.pid, pidfd));
    }
    drop(link);
    let status = browser_start::end(&helper.child, Duration::from_secs(1));
    let _ = helper.stderr_done.recv_timeout(Duration::from_millis(200));
    let (paints, paints_dropped) = romacs_display_runtime::browser_paint_counts();
    helper.log.write("exit", &format!("pid={} {} paints={paints} paints_dropped={paints_dropped}", helper.child.pid, browser_log::format_status(status)));
    let exited = status.is_some();
    if exited {
        lock(owned).ending.retain(|(pid, _)| *pid != helper.child.pid);
    }
    exited
}

/// Settle unsupported opens while the link lock still excludes new requests.
fn admit(shared: &Shared, queued: &mut Vec<Wire>, version: u16) {
    let Err(why) = browser_link::private_support(version) else { return };
    let refused = browser_link::exclude_private(queued);
    if refused.is_empty() { return }
    let mut mirror = shared.mirror();
    mirror.refuse_opens(&refused, &why);
    shared.publish(&mirror);
}

/// HELPER, ready, as the running helper of GENERATION, if the session
/// still waits on it (`Ok((true, true))`); else it is ended here
/// (`Ok((false, exited))`). `waiting` stays set until this lock handoff
/// completes so a concurrent shutdown never misses the child.
fn connect(enqueue: &Weak<Sender<Job>>, shared: &Arc<Shared>, owned: &Arc<Mutex<Owned>>, generation: u64, mut helper: Helper, made: &[PathBuf]) -> Result<(bool, bool), (bool, String)> {
    let mut link = lock(owned);
    if shared.mirror().generation != generation || !matches!(link.link, Link::Starting(_)) {
        let exited = end_unwanted(owned, link, &helper);
        return Ok((false, exited));
    }
    let decoder = std::mem::take(&mut helper.decoder);
    let reader = helper.stream.try_clone().map_err(|e| e.to_string());
    let Link::Starting(mut queued) = std::mem::take(&mut link.link) else { return Ok((false, true)) };
    admit(shared, &mut queued, helper.control_version);
    let temporary = made.contains(&helper.profile);
    // The reader runs before the queue goes out: the helper answers as it
    // reads, and blocks once nobody reads it.
    let connected = match reader.and_then(|reader| listen(reader, decoder, enqueue.clone(), shared.clone(), owned.clone(), generation)) {
        Ok(()) => browser_link::connect(helper, queued, temporary),
        Err(error) => Err(Box::new((helper, error))),
    };
    match connected {
        Ok(connection) => {
            link.link = Link::Running(connection);
            link.waiting = None;
            Ok((true, true))
        }
        Err(failed) => {
            let (helper, error) = *failed;
            link.link = Link::Starting(Vec::new());
            let exited = end_unwanted(owned, link, &helper);
            Err((exited, error))
        }
    }
}

/// `romacs-browser` beside the running executable.
fn default_helper() -> PathBuf {
    std::env::current_exe().ok().and_then(|exe| exe.parent().map(Path::to_path_buf)).unwrap_or_default().join(proto::stage::HELPER)
}

/// Where a session's browser files that live as long as it go.
#[derive(Clone)]
struct Root {
    /// The user's runtime directory, or their own in shared temporary space.
    base: PathBuf,
    /// BASE is in shared temporary space, where another user may have made
    /// it first.
    shared: bool,
}

impl Root {
    /// The user's runtime directory RUNTIME, when absolute, else user UID's
    /// own under TEMPORARY.
    fn new(runtime: Option<PathBuf>, temporary: Option<PathBuf>, uid: u32) -> Self {
        let runtime = runtime.filter(|dir| dir.is_absolute());
        Self { shared: runtime.is_none(), base: romacs_keeper::run::runtime_base(runtime, temporary, uid) }
    }

    /// The directory of the temporary profiles, made if missing. In shared
    /// space each directory is checked before the next is made in it: none
    /// may be another user's or writable by others, and the browser's own
    /// are closed to them. The server's two above those may be readable, as
    /// older servers left them.
    fn profiles(&self) -> std::io::Result<PathBuf> {
        use std::os::unix::fs::DirBuilderExt;
        let mut dir = self.base.clone();
        for (part, forbidden) in [("", 0o022), ("romacs", 0o022), ("browser", 0o077), ("profiles", 0o077)] {
            if !part.is_empty() { dir.push(part); }
            std::fs::DirBuilder::new().mode(0o700).recursive(true).create(&dir)?;
            if self.shared { checked(&dir, forbidden)?; }
        }
        Ok(dir)
    }
}

/// Refuse DIR unless it is there and `private_dir` accepts it.
fn checked(dir: &Path, forbidden: rustix::fs::RawMode) -> std::io::Result<()> {
    if romacs_keeper::run::private_dir(dir, forbidden).map_err(std::io::Error::other)? { return Ok(()) }
    Err(std::io::Error::new(std::io::ErrorKind::NotFound, format!("{} went away while it was checked", dir.display())))
}

/// A fresh, private profile directory under ROOT, removed at shutdown:
/// made here, never one that was already there.
fn temporary_profile(root: &Root) -> std::io::Result<PathBuf> {
    use std::os::unix::fs::DirBuilderExt;
    static NEXT: AtomicU64 = AtomicU64::new(0);
    let parent = root.profiles()?;
    loop {
        let name = format!("romacs-browser-{}-{}", std::process::id(), NEXT.fetch_add(1, Ordering::Relaxed));
        let dir = parent.join(name);
        match std::fs::DirBuilder::new().mode(0o700).create(&dir) {
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {}
            made => return made.map(|()| dir),
        }
    }
}

/// Apply the whole pushes in DECODER to the mirror, and whether to read on:
/// not once another helper than GENERATION's has started, nor after a
/// record too long, past which the stream has no records.
fn apply_pushes(decoder: &mut Decoder, shared: &Shared, generation: u64) -> bool {
    loop {
        let record = match decoder.pop() {
            Ok(Some(record)) => record,
            Ok(None) => return true,
            Err(_) => return false,
        };
        if record.class != proto::CLASS { continue; }
        let Ok(Some(push)) = proto::Push::decode(record.kind, &record.payload) else { continue };
        let mut mirror = shared.mirror();
        if mirror.generation != generation { return false; }
        mirror.apply(push);
        shared.publish(&mirror);
    }
}

/// Apply the helper's pushes on STREAM (DECODER holding what came after
/// its `Ready`) until it ends; then every page is dead. GENERATION is the
/// helper's: once another has started, this one's ending changes nothing.
fn listen(stream: UnixStream, mut decoder: Decoder, enqueue: Weak<Sender<Job>>, shared: Arc<Shared>, owned: Arc<Mutex<Owned>>, generation: u64) -> Result<(), String> {
    std::thread::Builder::new().name("browser-mirror".into()).spawn(move || {
        let mut buffer = vec![0_u8; 1 << 16];
        while apply_pushes(&mut decoder, &shared, generation) {
            match channel::receive(&stream, &mut buffer, &mut Vec::new()) {
                Ok(count @ 1..) => decoder.push(&buffer[..count]),
                _ => break,
            }
        }
        let fallback = retire_on_eof(&enqueue, &shared, &owned, generation);
        if let Some(retired) = fallback {
            let _ = browser_link::end(retired, &owned);
        }
    }).map(drop).map_err(|e| e.to_string())
}

/// Mark pages dead when GENERATION's helper socket closes, enqueueing
/// `Job::End` ahead of any subsequent `open()`, or returning the retired
/// connection to end here if the service thread is gone.
fn retire_on_eof(enqueue: &Weak<Sender<Job>>, shared: &Shared, owned: &Mutex<Owned>, generation: u64) -> Option<Retired> {
    let mut link = lock(owned);
    let mut mirror = shared.mirror();
    if mirror.generation != generation {
        return None;
    }
    mirror.die();
    let retired = matches!(link.link, Link::Running(_)).then(|| link.let_go());
    let fallback = retired.and_then(|item| match enqueue.upgrade() {
        Some(tx) => tx.send(Job::End(item)).err().map(|err| match err.0 {
            Job::End(left) => left,
            Job::Start { .. } => Retired::default(),
        }),
        None => Some(item),
    });
    shared.publish(&mirror);
    fallback
}

fn viewport(width: u32, height: u32, scale: f32) -> Viewport { Viewport { width, height, scale } }

/// The first request to the helper of start GENERATION: the base its
/// popups' ids count from, its own, so a page of an earlier helper (a
/// buffer's, until Lisp hears it died) never shares an id with one of its.
fn popup_ids(generation: u64) -> Result<Wire, String> {
    wire(&Request::PopupIds { base: proto::POPUP_BASE.saturating_mul(generation) })
}

impl BrowserHost for Service {
    fn open(&mut self, open: &BrowserOpen) -> Result<u64, String> {
        let page = self.next_page + 1;
        let url = open.url.clone();
        let viewport = viewport(open.width, open.height, open.scale);
        let (hidden, load) = (open.hidden, crate::browser_mirror::FIRST_LOAD);
        let request = if open.private { Request::OpenPrivate { page, url, viewport, hidden, load } }
                      else { Request::Open { page, url, viewport, hidden, load } };
        let (retired, generation) = self.enter(page, open, wire(&request)?)?;
        self.next_page = page;
        self.retire(retired);
        if let Some(generation) = generation && let Err(error) = self.post(Job::Start { open: open.clone(), generation }) {
            fail_start(&self.shared, &self.owned, generation, &error);
        }
        Ok(page)
    }

    fn navigate(&mut self, page: u64, url: &str) -> Result<(), String> {
        self.send_load(page, true, |load| Request::Navigate { page, url: url.to_owned(), load })
    }

    fn go(&mut self, page: u64, go: BrowserGo) -> Result<(), String> {
        let go = match go { BrowserGo::Back => proto::Go::Back, BrowserGo::Forward => proto::Go::Forward,
                            BrowserGo::Reload => proto::Go::Reload, BrowserGo::ReloadUncached => browser_link::uncached_reload(&self.owned().link)?,
                            BrowserGo::Stop => proto::Go::Stop };
        let state = self.shared.mirror().state(page)?;
        // A move the history allows starts a load; a stop starts none.
        let loads = match go { proto::Go::Back => state.can_go_back, proto::Go::Forward => state.can_go_forward, proto::Go::Reload | proto::Go::ReloadUncached => true, proto::Go::Stop => false };
        self.send_load(page, loads, |load| Request::Go { page, go, load })
    }

    fn resize(&mut self, page: u64, width: u32, height: u32, scale: f32) -> Result<(), String> {
        self.show(page, &Request::Resize { page, viewport: viewport(width, height, scale) })
    }

    fn set_hidden(&mut self, page: u64, hidden: bool) -> Result<(), String> { self.show(page, &Request::Hidden { page, hidden }) }

    fn set_watched(&mut self, page: u64, watched: bool) -> Result<(), String> { self.show(page, &Request::Watched { page, watched }) }

    fn focus(&mut self, page: u64, focused: bool) -> Result<(), String> { self.show(page, &Request::Focus { page, focused }) }

    fn key(&mut self, page: u64, key: &BrowserKey) -> Result<(), String> {
        let mods = [(key.shift, proto::modifier::SHIFT), (key.control, proto::modifier::CONTROL), (key.alt, proto::modifier::ALT)]
            .into_iter().filter(|(on, _)| *on).fold(0, |mods, (_, bit)| mods | bit);
        self.send(&Request::Key { page: self.page(page)?, key: key.code, mods, text: key.text.clone(), commands: key.commands.clone() })
    }

    fn text(&mut self, page: u64, text: &str) -> Result<(), String> { self.send(&Request::Text { page: self.page(page)?, text: text.to_owned() }) }

    fn mouse(&mut self, page: u64, mouse: &romacs_vm::BrowserMouse) -> Result<(), String> {
        self.send(&crate::browser_mouse::request(self.page(page)?, mouse))
    }

    fn close(&mut self, page: u64) -> Result<(), String> {
        self.send(&Request::Close { page })
    }

    fn page_state(&mut self, page: u64) -> Result<BrowserPageState, String> { self.shared.mirror().state(page) }

    fn settled(&mut self, page: u64) -> Result<bool, String> { self.shared.mirror().settled(page) }

    fn call(&mut self, page: u64, method: &str, params: &str) -> Result<BrowserTicket, String> {
        let (ready, theirs) = eventfd()?;
        let id = self.submit_call(page, method, params, Some(theirs))?;
        Ok(BrowserTicket { id, ready })
    }

    fn send_call(&mut self, page: u64, method: &str, params: &str) -> Result<u64, String> {
        self.submit_call(page, method, params, None)
    }

    fn take_reply(&mut self, id: u64) -> Option<Result<String, BrowserCallError>> { self.shared.mirror().take_reply(id) }

    fn cancel(&mut self, id: u64) { self.shared.mirror().cancel(id); }

    /// Answer prompt PROMPT, the session's id, as the helper's own: a prompt
    /// of a helper that ended is no longer waiting.
    fn answer(&mut self, prompt: u64, ok: bool, values: &[String]) -> Result<(), String> {
        let mut request = Request::PromptReply { prompt: 0, ok, values: values.to_vec() };
        wire(&request)?;
        if let Request::PromptReply { prompt: theirs, .. } = &mut request {
            *theirs = self.shared.mirror().answered(prompt)?;
        }
        self.send(&request)
    }

    fn download(&mut self, download: u64, action: romacs_vm::BrowserDownloadAction) -> Result<(), String> {
        let download = self.shared.mirror().their_download(download)?;
        let action = match action {
            romacs_vm::BrowserDownloadAction::Cancel => proto::DownloadAction::Cancel,
            romacs_vm::BrowserDownloadAction::Pause => proto::DownloadAction::Pause,
            romacs_vm::BrowserDownloadAction::Resume => proto::DownloadAction::Resume,
        };
        self.send(&Request::Download { download, action })
    }

    fn watch(&mut self, page: u64) -> Result<BrowserTicket, String> {
        let (ready, theirs) = eventfd()?;
        let id = self.next_request + 1;
        self.next_request = id;
        self.shared.mirror().watch(id, page, theirs);
        Ok(BrowserTicket { id, ready })
    }

    fn unwatch(&mut self, id: u64) { self.shared.mirror().unwatch(id); }

    fn take_events(&mut self, replies_only: bool) -> Vec<BrowserEvent> {
        let mut mirror = self.shared.mirror();
        let events = if replies_only { mirror.take_wake().into_iter().collect() } else { mirror.take_events() };
        // A parked handler still owns the page events. Keep them pending
        // without waking our own wait. Every new push publishes and wakes.
        // Keep this store under the mirror lock. A stale false after
        // unlocking can hide a new reply, a race the unit test cannot see.
        self.shared.pending.store(mirror.pending(), Ordering::Release);
        events
    }

    fn status(&mut self) -> BrowserStatus {
        let (gone, generation, (pages, _, _)) = { let mirror = self.shared.mirror(); (mirror.gone.is_some(), mirror.generation, mirror.sizes()) };
        let owned = self.owned();
        let running = match &owned.link { Link::Running(connection) if !gone => Some(connection), _ => None };
        let (paints, paints_dropped) = romacs_display_runtime::browser_paint_counts();
        BrowserStatus { pages, paints, paints_dropped, running: running.is_some(), starting: matches!(owned.link, Link::Starting(_)), generation,
                        cef_dir: running.map(|c| c.cef_dir.display().to_string()), cef_version: running.map(|c| c.cef_version.clone()),
                        note: running.and_then(|c| c.note.clone()), headless: running.and_then(|c| c.headless.clone()),
                        error: owned.error.clone() }
    }

    /// Return a usable CEF library directory in DIRS without blocking the
    /// evaluator on repeated filesystem stats: if a live helper already runs
    /// from one of DIRS, return its directory with zero syscalls; otherwise
    /// probe off the evaluator thread with a 500 ms bound so a hung mount
    /// cannot stall the main VM.
    fn cef_runtime(&mut self, dirs: &[PathBuf]) -> Option<PathBuf> {
        if dirs.is_empty() {
            return None;
        }
        let gone = self.shared.mirror().gone.is_some();
        if !gone && let Link::Running(connection) = &self.owned().link
            && dirs.iter().any(|dir| proto::stage::matches_root(dir, &connection.cef_dir))
        {
            return Some(connection.cef_dir.clone());
        }
        let dirs = dirs.to_vec();
        let (tx, rx) = std::sync::mpsc::sync_channel(1);
        let spawned = std::thread::Builder::new().name("browser-cef-probe".into()).spawn(move || {
            let found = proto::stage::find(&dirs).first().map(|runtime| runtime.library_dir().to_path_buf());
            let _ = tx.send(found);
        });
        if spawned.is_err() {
            return None;
        }
        rx.recv_timeout(Duration::from_millis(500)).ok().flatten()
    }

    fn shutdown(&mut self) {
        let retired = {
            let mut owned = self.owned();
            let mut mirror = self.shared.mirror();
            let retired = owned.let_go();
            mirror.die();
            // The old reader's end changes nothing now.
            mirror.generation += 1;
            self.shared.publish(&mirror);
            retired
        };
        self.retire(retired);
    }

    fn pending_flag(&mut self) -> Arc<AtomicBool> { self.shared.pending.clone() }
}

#[cfg(test)]
mod tests;
