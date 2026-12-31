use crate::thread_comm::ClipboardCommand;
use arboard::Clipboard;
use crossbeam_channel::{Receiver, Sender};
use romacs_display_protocol::Selection;
use std::thread::JoinHandle;
use std::time::{Duration, Instant};
use winit::event_loop::OwnedDisplayHandle;

mod image;
mod text_policy;

#[cfg(target_os = "macos")]
mod appkit_pasteboard;
#[cfg(target_os = "linux")]
mod bounded_read;
#[cfg(target_os = "linux")]
mod wayland_data_control;
#[cfg(target_os = "linux")]
mod wayland_data_offer;
#[cfg(target_os = "linux")]
mod wl_paste;
#[cfg(target_os = "linux")]
mod x11_selection;

pub(crate) use image::MAX_IMAGE_BYTES;
use image::{ClipboardOffer, ImageRead, ImageRequest};

const WORKER_SHUTDOWN_TIMEOUT: Duration = Duration::from_millis(250);
const REQUEST_QUEUE_CAPACITY: usize = 32;

trait ClipboardBackend: Send {
    fn set_text(&mut self, selection: Selection, text: Option<&str>) -> Result<(), String>;

    /// SELECTION's text, by DEADLINE wherever the platform's own read can be
    /// bounded: the worker is serial, so a longer wait expires the requests
    /// behind it.
    fn text(
        &mut self,
        selection: Selection,
        deadline: Instant,
    ) -> Result<text_policy::TextRead, String>;

    /// The types the clipboard's owner offers, by DEADLINE.  Never reads content.
    fn offer(
        &mut self,
        deadline: Instant,
    ) -> Result<ClipboardOffer, String> {
        let _ = deadline;
        Err(IMAGES_UNSUPPORTED.to_owned())
    }

    /// REQUEST's image bytes from the clipboard's owner, by DEADLINE.  Bytes are
    /// the owner's own, except where a platform must convert (`AppKit` TIFF
    /// for a PNG request).
    fn read_image(
        &mut self,
        request: &ImageRequest,
        deadline: Instant,
    ) -> Result<ImageRead, String> {
        let _ = (request, deadline);
        Err(IMAGES_UNSUPPORTED.to_owned())
    }
}

const IMAGES_UNSUPPORTED: &str = "clipboard offers and images are not supported by this backend";

enum ServiceCommand {
    Request(ClipboardCommand),
    Shutdown { acknowledged: Sender<()> },
}

/// A non-blocking handle to the serialized, display-owned clipboard worker.
///
/// Native clipboard calls never run on Winit's event-loop thread.  In
/// particular, reading from a Wayland selection may wait on another client;
/// isolating that wait keeps rendering and input responsive.
pub(crate) struct ClipboardService {
    commands: Sender<ServiceCommand>,
    /// Where requests are answered (`Fact::Reply`).
    answers: Answers,
    worker: Option<JoinHandle<()>>,
}

impl ClipboardService {
    pub(crate) fn for_display(display: OwnedDisplayHandle, answers: Sender<crate::thread_comm::Fact>) -> Result<Self, String> {
        std::cfg_select! {
            target_os = "linux" => {
                if let Some(clipboard) = crate::wayland_guest::SmithayClipboard::new(&display) {
                    tracing::info!(
                        "Clipboard service using the native Wayland data-device backend"
                    );
                    return Self::start(WaylandClipboard::new(clipboard, display), answers);
                }
            }
            _ => {
                drop(display);
            }
        }

        tracing::info!("Clipboard service using the arboard platform backend");
        Self::start(ArboardClipboard::new()?, answers)
    }

    fn start(backend: impl ClipboardBackend + 'static, answers: Sender<crate::thread_comm::Fact>) -> Result<Self, String> {
        let (commands, receiver) = crossbeam_channel::bounded(REQUEST_QUEUE_CAPACITY);
        let answers = Answers(std::sync::Arc::new(std::sync::Mutex::new(Some(answers))));
        let worker_answers = answers.clone();
        let worker = std::thread::Builder::new()
            .name("romacs-clipboard".to_owned())
            .spawn(move || run_worker(Box::new(backend), &receiver, &worker_answers))
            .map_err(|err| format!("failed to start clipboard worker: {err}"))?;
        Ok(Self {
            commands,
            answers,
            worker: Some(worker),
        })
    }

    #[cfg(test)]
    fn with_backend(backend: impl ClipboardBackend + 'static, answers: Sender<crate::thread_comm::Fact>) -> Self {
        Self::start(backend, answers).expect("clipboard worker should start")
    }

    pub(crate) fn submit(&self, command: ClipboardCommand) {
        match self.commands.try_send(ServiceCommand::Request(command)) {
            Ok(()) => {}
            Err(crossbeam_channel::TrySendError::Full(ServiceCommand::Request(command))) => {
                self.answers.send(reject_command(&command, "clipboard worker queue is full".to_owned()));
            }
            Err(crossbeam_channel::TrySendError::Disconnected(ServiceCommand::Request(
                command,
            ))) => {
                self.answers.send(reject_command(&command, "clipboard worker is unavailable".to_owned()));
            }
            Err(_) => unreachable!("submit only sends clipboard requests"),
        }
    }
}

impl Drop for ClipboardService {
    fn drop(&mut self) {
        // A worker detached below must not keep the render side's input
        // channel open: its waiters are answered by that channel's close.
        self.answers.close();
        let Some(worker) = self.worker.take() else {
            return;
        };
        let (acknowledged, acknowledgement) = crossbeam_channel::bounded(1);
        match self
            .commands
            .try_send(ServiceCommand::Shutdown { acknowledged })
        {
            Ok(()) => {}
            Err(crossbeam_channel::TrySendError::Full(_)) => {
                // Dropping `commands` disconnects the worker after queued
                // requests finish.  It owns the display lifetime until then.
                tracing::warn!("clipboard worker queue is full during shutdown; detaching it");
                return;
            }
            Err(crossbeam_channel::TrySendError::Disconnected(_)) => {
                if worker.join().is_err() {
                    tracing::warn!("clipboard worker panicked");
                }
                return;
            }
        }

        if acknowledgement
            .recv_timeout(WORKER_SHUTDOWN_TIMEOUT)
            .is_err()
        {
            // A foreign Wayland selection owner can stall a transfer forever.
            // Detaching is safe: the worker owns its OwnedDisplayHandle, so the
            // native display outlives every clipboard object it may still use.
            tracing::warn!("clipboard worker did not stop promptly; detaching it");
            return;
        }
        if worker.join().is_err() {
            tracing::warn!("clipboard worker panicked");
        }
    }
}

fn run_worker(mut backend: Box<dyn ClipboardBackend>, commands: &Receiver<ServiceCommand>, answers: &Answers) {
    while let Ok(command) = commands.recv() {
        match command {
            ServiceCommand::Request(command) if command.is_expired() => {
                answers.send(reject_command(
                    &command,
                    "clipboard request expired before execution".to_owned(),
                ));
            }
            ServiceCommand::Request(command) => answers.send(execute_command(backend.as_mut(), command)),
            ServiceCommand::Shutdown { acknowledged } => {
                // Acknowledgement means the native backend (including
                // smithay-clipboard's internal worker) has fully stopped.
                // If that drop stalls, ClipboardService's bounded wait will
                // detach this thread while its OwnedDisplayHandle stays live.
                drop(backend);
                let _ = acknowledged.send(());
                return;
            }
        }
    }
}

/// Run COMMAND on BACKEND: its request and its answer.
fn execute_command(backend: &mut dyn ClipboardBackend, command: ClipboardCommand) -> (u64, crate::thread_comm::Reply) {
    use crate::thread_comm::Reply;
    match command {
        ClipboardCommand::SetText { selection, text, request, .. } => {
            let result = backend.set_text(selection, text.as_deref());
            if let Err(err) = &result {
                tracing::warn!("clipboard set failed: {err}");
            }
            (request, Reply::Done(result))
        }
        ClipboardCommand::GetText { selection, expires_at, request } => {
            let result = read_text(backend, selection, expires_at);
            if let Err(err) = &result {
                tracing::warn!("clipboard read failed: {err}");
            }
            (request, Reply::Text(result))
        }
        ClipboardCommand::Offers { expires_at, request } => {
            let result = backend
                .offer(expires_at)
                .map(ClipboardOffer::into_mimes);
            if let Err(err) = &result {
                tracing::warn!("clipboard offer probe failed: {err}");
            }
            (request, Reply::Offers(result))
        }
        ClipboardCommand::ReadImage { mime, max_bytes, expires_at, request } => {
            let result = ImageRequest::new(&mime, max_bytes)
                .and_then(|image| backend.read_image(&image, expires_at))
                .and_then(ImageRead::into_bytes);
            if let Err(err) = &result {
                tracing::warn!(mime, "clipboard image read failed: {err}");
            }
            (request, Reply::Image(result))
        }
    }
}

/// SELECTION's text on BACKEND, or `None` when it holds none.  The two
/// absence reasons stay inside the runtime (see `text_policy`).
fn read_text(
    backend: &mut dyn ClipboardBackend,
    selection: Selection,
    deadline: Instant,
) -> Result<Option<String>, String> {
    let text = backend.text(selection, deadline)?.into_option();
    // CLOCK: a read cut off by its deadline did not show that there is no text.
    if text.is_none() && Instant::now() >= deadline {
        return Err("clipboard text read timed out".to_owned());
    }
    Ok(text)
}

/// COMMAND refused for ERROR: its request and its answer.
pub(crate) fn reject_command(command: &ClipboardCommand, error: String) -> (u64, crate::thread_comm::Reply) {
    use crate::thread_comm::Reply;
    match command {
        ClipboardCommand::SetText { request, .. } => (*request, Reply::Done(Err(error))),
        ClipboardCommand::GetText { request, .. } => (*request, Reply::Text(Err(error))),
        ClipboardCommand::Offers { request, .. } => (*request, Reply::Offers(Err(error))),
        ClipboardCommand::ReadImage { request, .. } => (*request, Reply::Image(Err(error))),
    }
}

/// Where the service's answers go, until the service is dropped.
#[derive(Clone)]
struct Answers(std::sync::Arc<std::sync::Mutex<Option<Sender<crate::thread_comm::Fact>>>>);

impl Answers {
    fn send(&self, (request, reply): (u64, crate::thread_comm::Reply)) {
        let answers = self.0.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let sent = answers.as_ref().is_some_and(|answers| answers.send(crate::thread_comm::Fact::Reply { request, reply }).is_ok());
        if !sent { tracing::debug!("clipboard answer: nobody waits for it now"); }
    }

    fn close(&self) {
        *self.0.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = None;
    }
}

struct ArboardClipboard {
    clipboard: Clipboard,
    /// Text, offers and images on X11, connected on first use.
    #[cfg(target_os = "linux")]
    x11: Option<x11_selection::X11SelectionReader>,
    /// This session's primary selection, where the system has none.
    #[cfg(not(target_os = "linux"))]
    primary: Option<String>,
}

impl ArboardClipboard {
    fn new() -> Result<Self, String> {
        Clipboard::new()
            .map(|clipboard| Self {
                clipboard,
                #[cfg(target_os = "linux")]
                x11: None,
                #[cfg(not(target_os = "linux"))]
                primary: None,
            })
            .map_err(|err| format!("failed to initialize the system clipboard: {err}"))
    }

    /// Run READ on the X11 reader, reconnecting after a failure.
    #[cfg(target_os = "linux")]
    fn with_x11<T>(
        &mut self,
        read: impl FnOnce(&x11_selection::X11SelectionReader) -> Result<T, String>,
    ) -> Result<T, String> {
        let reader = match self.x11.take() {
            Some(reader) => reader,
            None => x11_selection::X11SelectionReader::connect(None)?,
        };
        let result = read(&reader);
        if result.is_ok() {
            self.x11 = Some(reader);
        }
        result
    }

    /// Classify an arboard read into the clipboard's text vocabulary; this is
    /// the adapter between arboard's error type and `text_policy`.
    #[cfg(any(not(target_os = "linux"), test))]
    fn text_result(
        result: Result<String, arboard::Error>,
    ) -> Result<text_policy::TextRead, String> {
        match result {
            Ok(text) => Ok(text_policy::TextRead::Text(text)),
            Err(err) => match text_policy::classify_arboard(&err) {
                Some(failure) => Ok(text_policy::TextRead::from(failure)),
                None => Err(err.to_string()),
            },
        }
    }
}

impl ClipboardBackend for ArboardClipboard {
    fn set_text(&mut self, selection: Selection, text: Option<&str>) -> Result<(), String> {
        std::cfg_select! {
            target_os = "linux" => {{
                use arboard::{ClearExtLinux as _, LinuxClipboardKind, SetExtLinux as _};
                let kind = match selection {
                    Selection::Clipboard => LinuxClipboardKind::Clipboard,
                    Selection::Primary => LinuxClipboardKind::Primary,
                };
                match text {
                    Some(text) => self.clipboard.set().clipboard(kind).text(text.to_owned()),
                    None => self.clipboard.clear_with().clipboard(kind),
                }
            }}
            _ => {
                match (selection, text) {
                    (Selection::Primary, text) => { self.primary = text.map(str::to_owned); Ok(()) }
                    (Selection::Clipboard, Some(text)) => self.clipboard.set_text(text.to_owned()),
                    (Selection::Clipboard, None) => self.clipboard.clear(),
                }
            }
        }
        .map_err(|err| err.to_string())
    }

    fn text(
        &mut self,
        selection: Selection,
        deadline: Instant,
    ) -> Result<text_policy::TextRead, String> {
        std::cfg_select! {
            // arboard waits for an X11 owner as long as it likes.
            target_os = "linux" => { self.with_x11(|reader| reader.read_text(selection, deadline)) }
            _ => {
                let _ = deadline;
                match selection {
                    Selection::Clipboard => Self::text_result(self.clipboard.get_text()),
                    Selection::Primary => Ok(self.primary.clone().map_or(text_policy::TextRead::Indeterminate, text_policy::TextRead::Text)),
                }
            }
        }
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    fn offer(
        &mut self,
        deadline: Instant,
    ) -> Result<ClipboardOffer, String> {
        std::cfg_select! {
            target_os = "linux" => { self.with_x11(|reader| reader.offer(deadline)) }
            _ => {
                // AppKit answers from its own process state without a peer
                // wait; the deadline only bounds peer transfers.
                let _ = deadline;
                Ok(appkit_pasteboard::offer())
            }
        }
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    fn read_image(
        &mut self,
        request: &ImageRequest,
        deadline: Instant,
    ) -> Result<ImageRead, String> {
        std::cfg_select! {
            target_os = "linux" => { self.with_x11(|reader| reader.read_image(request, deadline)) }
            _ => {
                let _ = deadline;
                Ok(appkit_pasteboard::read_image(request))
            }
        }
    }
}

#[cfg(target_os = "linux")]
struct WaylandClipboard {
    /// None once a read took it away for good (`library_text`).
    clipboard: Option<crate::wayland_guest::SmithayClipboard>,
    data_control: DataControl,
    /// Offers and images when this compositor has no data-control; text is
    /// then the library's.
    wl_paste: wl_paste::WlPaste,
    /// Where data-control binds, at its first use.
    display: OwnedDisplayHandle,
}

/// Lazily bound reads (`wayland_data_control`) and writes
/// (`wayland_data_offer`) of the selections.  `Unavailable` routes text to
/// smithay-clipboard, offers and images to `wl_paste`.
#[cfg(target_os = "linux")]
enum DataControl {
    Unbound,
    Unavailable,
    Bound(Box<(wayland_data_control::DataControlReader, wayland_data_offer::DataControlOwner)>),
}

/// READ's value, made on a thread of its own, or an error at DEADLINE: the
/// thread then goes on alone, and holds up nothing asked after it.  An owner
/// that is stuck costs one per attempt, only where there is no data-control.
#[cfg(target_os = "linux")]
fn before<T: Send + 'static>(deadline: Instant, read: impl FnOnce() -> T + Send + 'static) -> Result<T, String> {
    let (done, answer) = crossbeam_channel::bounded(1);
    std::thread::Builder::new().name("romacs-clipboard-read".to_owned())
        .spawn(move || { let _ = done.send(read()); })
        .map_err(|err| format!("failed to start a clipboard read: {err}"))?;
    answer.recv_deadline(deadline).map_err(|_| "clipboard transfer timed out".to_owned())
}

#[cfg(target_os = "linux")]
impl WaylandClipboard {
    fn new(clipboard: crate::wayland_guest::SmithayClipboard, display: OwnedDisplayHandle) -> Self {
        Self {
            clipboard: Some(clipboard),
            data_control: DataControl::Unbound,
            wl_paste: wl_paste::WlPaste::new(),
            display,
        }
    }

    /// smithay-clipboard, made anew when a read still holds the last one.
    fn library(&mut self) -> Result<crate::wayland_guest::SmithayClipboard, String> {
        self.clipboard.take()
            .or_else(|| crate::wayland_guest::SmithayClipboard::new(&self.display))
            .ok_or_else(|| "the display is not Wayland".to_owned())
    }

    /// Text where the compositor has no data-control.  smithay-clipboard's read
    /// takes no deadline, so it is made on a thread of its own, which keeps
    /// that clipboard when the owner does not answer in time.
    fn library_text(&mut self, selection: Selection, deadline: Instant) -> Result<text_policy::TextRead, String> {
        let clipboard = self.library()?;
        let (clipboard, read) = before(deadline, move || {
            let read = match selection {
                Selection::Clipboard => clipboard.get().load(),
                Selection::Primary => clipboard.get().load_primary(),
            };
            (clipboard, read)
        })?;
        self.clipboard = Some(clipboard);
        text_policy::smithay_text(read)
    }

    /// Bind data-control on first use.
    fn data_control(&mut self) -> &mut DataControl {
        if let DataControl::Unbound = self.data_control {
            self.data_control = match self.bind_data_control() {
                Ok(Some(both)) => DataControl::Bound(Box::new(both)),
                Ok(None) => DataControl::Unavailable,
                Err(err) => {
                    tracing::warn!("clipboard data-control unavailable: {err}");
                    DataControl::Unavailable
                }
            };
        }
        &mut self.data_control
    }

    fn data_control_reader(&mut self) -> Option<&mut wayland_data_control::DataControlReader> {
        match self.data_control() {
            DataControl::Bound(both) => Some(&mut both.0),
            DataControl::Unbound | DataControl::Unavailable => None,
        }
    }

    /// The reader and the owner, each on a guest of its own: the owner's
    /// thread sleeps on its queue, which only it may read.
    fn bind_data_control(&self) -> Result<Option<(wayland_data_control::DataControlReader, wayland_data_offer::DataControlOwner)>, String> {
        let guest = || crate::wayland_guest::Guest::new(self.display.clone());
        let (Some(reads), Some(serves)) = (guest(), guest()) else { return Ok(None) };
        let Some(reader) = wayland_data_control::DataControlReader::connect(reads)? else { return Ok(None) };
        Ok(wayland_data_offer::DataControlOwner::connect(&serves)?.map(|owner| (reader, owner)))
    }
}

#[cfg(target_os = "linux")]
impl ClipboardBackend for WaylandClipboard {
    fn set_text(
        &mut self,
        selection: Selection,
        text: Option<&str>,
    ) -> Result<(), String> {
        if let DataControl::Bound(both) = self.data_control() {
            return both.1.set_text(selection, text);
        }
        let Some(text) = text else {
            return Err(
                "disowning a selection is not supported by the native Wayland clipboard backend"
                    .to_owned(),
            );
        };
        let clipboard = self.library()?;
        // smithay-clipboard queues ownership requests to its protocol worker;
        // success here means accepted by that API, not compositor confirmation,
        // and a read made at once may still find the text before this one.
        match selection {
            Selection::Clipboard => clipboard.get().store(text.to_owned()),
            Selection::Primary => clipboard.get().store_primary(text.to_owned()),
        }
        self.clipboard = Some(clipboard);
        Ok(())
    }

    fn text(
        &mut self,
        selection: Selection,
        deadline: Instant,
    ) -> Result<text_policy::TextRead, String> {
        match self.data_control_reader() {
            Some(reader) => reader.read_text(selection, deadline),
            None => self.library_text(selection, deadline),
        }
    }

    fn offer(
        &mut self,
        deadline: Instant,
    ) -> Result<ClipboardOffer, String> {
        // smithay-clipboard reads text only.  The data-control probe is one
        // compositor roundtrip with no owner transfer; without data-control
        // only wl-paste can see the offer.
        match self.data_control_reader() {
            Some(reader) => reader.offer(),
            None => self.wl_paste.offer(deadline),
        }
    }

    fn read_image(
        &mut self,
        request: &ImageRequest,
        deadline: Instant,
    ) -> Result<ImageRead, String> {
        match self.data_control_reader() {
            Some(reader) => reader.read_image(request, deadline),
            None => self.wl_paste.read_image(request, deadline),
        }
    }
}

#[cfg(test)]
#[path = "clipboard/tests/clipboard_test.rs"]
mod tests;

#[cfg(test)]
#[path = "clipboard/tests/contract_test.rs"]
mod contract_tests;
