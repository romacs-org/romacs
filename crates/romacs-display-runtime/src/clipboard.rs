use crate::thread_comm::{ClipboardCommand, ClipboardSelection};
use arboard::Clipboard;
use crossbeam_channel::{Receiver, Sender};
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
mod wl_paste;
#[cfg(target_os = "linux")]
mod x11_selection;

pub(crate) use image::MAX_IMAGE_BYTES;
use image::{ClipboardOffer, ImageRead, ImageRequest};

const WORKER_SHUTDOWN_TIMEOUT: Duration = Duration::from_millis(250);
const REQUEST_QUEUE_CAPACITY: usize = 32;

trait ClipboardBackend: Send {
    fn set_text(&mut self, selection: ClipboardSelection, text: Option<&str>)
    -> Result<(), String>;

    /// SELECTION's text, by DEADLINE wherever the platform's own read can be
    /// bounded: the worker is serial, so a longer wait expires the requests
    /// behind it.
    fn text(
        &mut self,
        selection: ClipboardSelection,
        deadline: Instant,
    ) -> Result<text_policy::TextRead, String>;

    /// The types SELECTION's owner offers, by DEADLINE.  Never reads content.
    fn offer(
        &mut self,
        selection: ClipboardSelection,
        deadline: Instant,
    ) -> Result<ClipboardOffer, String> {
        let (ClipboardSelection::Clipboard, _) = (selection, deadline);
        Err(IMAGES_UNSUPPORTED.to_owned())
    }

    /// REQUEST's image bytes from SELECTION's owner, by DEADLINE.  Bytes are
    /// the owner's own, except where a platform must convert (`AppKit` TIFF
    /// for a PNG request).
    fn read_image(
        &mut self,
        selection: ClipboardSelection,
        request: &ImageRequest,
        deadline: Instant,
    ) -> Result<ImageRead, String> {
        let (ClipboardSelection::Clipboard, _, _) = (selection, request, deadline);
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
                tracing::warn!(?selection, "clipboard set failed: {err}");
            }
            (request, Reply::Done(result))
        }
        ClipboardCommand::GetText { selection, expires_at, request } => {
            let result = read_text(backend, selection, expires_at);
            if let Err(err) = &result {
                tracing::warn!(?selection, "clipboard read failed: {err}");
            }
            (request, Reply::Text(result))
        }
        ClipboardCommand::Offers { selection, expires_at, request } => {
            let result = backend
                .offer(selection, expires_at)
                .map(ClipboardOffer::into_mimes);
            if let Err(err) = &result {
                tracing::warn!(?selection, "clipboard offer probe failed: {err}");
            }
            (request, Reply::Offers(result))
        }
        ClipboardCommand::ReadImage { selection, mime, max_bytes, expires_at, request } => {
            let result = ImageRequest::new(&mime, max_bytes)
                .and_then(|image| backend.read_image(selection, &image, expires_at))
                .and_then(ImageRead::into_bytes);
            if let Err(err) = &result {
                tracing::warn!(?selection, mime, "clipboard image read failed: {err}");
            }
            (request, Reply::Image(result))
        }
    }
}

/// SELECTION's text on BACKEND, or `None` when it holds none.  The two
/// absence reasons stay inside the runtime (see `text_policy`).
fn read_text(
    backend: &mut dyn ClipboardBackend,
    selection: ClipboardSelection,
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
    /// Offers and images on X11, connected on first use.
    #[cfg(target_os = "linux")]
    x11: Option<x11_selection::X11SelectionReader>,
}

impl ArboardClipboard {
    fn new() -> Result<Self, String> {
        Clipboard::new()
            .map(|clipboard| Self {
                clipboard,
                #[cfg(target_os = "linux")]
                x11: None,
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

/// arboard's portable calls address the system clipboard, which is
/// `LinuxClipboardKind::Clipboard` on Linux.
impl ClipboardBackend for ArboardClipboard {
    fn set_text(&mut self, selection: ClipboardSelection, text: Option<&str>) -> Result<(), String> {
        let ClipboardSelection::Clipboard = selection;
        match text {
            Some(text) => self.clipboard.set_text(text.to_owned()),
            None => self.clipboard.clear(),
        }
        .map_err(|err| err.to_string())
    }

    fn text(
        &mut self,
        selection: ClipboardSelection,
        deadline: Instant,
    ) -> Result<text_policy::TextRead, String> {
        // arboard takes no deadline; on X11 it gives up on its own.
        let (ClipboardSelection::Clipboard, _) = (selection, deadline);
        Self::text_result(self.clipboard.get_text())
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    fn offer(
        &mut self,
        selection: ClipboardSelection,
        deadline: Instant,
    ) -> Result<ClipboardOffer, String> {
        let ClipboardSelection::Clipboard = selection;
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
        selection: ClipboardSelection,
        request: &ImageRequest,
        deadline: Instant,
    ) -> Result<ImageRead, String> {
        let ClipboardSelection::Clipboard = selection;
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
    clipboard: crate::wayland_guest::SmithayClipboard,
    data_control: DataControl,
    /// Offers and images when this compositor has no data-control.
    wl_paste: wl_paste::WlPaste,
    /// Where the data-control reader binds, when it first reads.
    display: OwnedDisplayHandle,
}

/// Lazily bound reader for CLIPBOARD text fallback, offers and images; see
/// `wayland_data_control`.  `Unavailable` routes offers and images to
/// `wl_paste`.
#[cfg(target_os = "linux")]
enum DataControl {
    Unbound,
    Unavailable,
    Bound(wayland_data_control::DataControlReader),
}

#[cfg(target_os = "linux")]
impl WaylandClipboard {
    fn new(clipboard: crate::wayland_guest::SmithayClipboard, display: OwnedDisplayHandle) -> Self {
        Self {
            clipboard,
            data_control: DataControl::Unbound,
            wl_paste: wl_paste::WlPaste::new(),
            display,
        }
    }

    /// The fallback's answer, or `None` when this compositor has no
    /// data-control (or the reader could not be bound); the caller keeps
    /// smithay's classification in that case.
    fn data_control_text(
        &mut self,
        deadline: Instant,
    ) -> Result<Option<text_policy::TextRead>, String> {
        match self.data_control_reader() {
            Some(reader) => Ok(Some(reader.read_text(deadline)?)),
            None => Ok(None),
        }
    }

    /// The data-control reader, binding it on first use.
    fn data_control_reader(&mut self) -> Option<&mut wayland_data_control::DataControlReader> {
        if let DataControl::Unbound = self.data_control {
            self.data_control = match self.bind_data_control() {
                Ok(Some(reader)) => DataControl::Bound(reader),
                Ok(None) => DataControl::Unavailable,
                Err(err) => {
                    tracing::warn!("clipboard data-control reader unavailable: {err}");
                    DataControl::Unavailable
                }
            };
        }
        match &mut self.data_control {
            DataControl::Bound(reader) => Some(reader),
            DataControl::Unbound | DataControl::Unavailable => None,
        }
    }

    fn bind_data_control(&self) -> Result<Option<wayland_data_control::DataControlReader>, String> {
        match crate::wayland_guest::Guest::new(self.display.clone()) {
            Some(guest) => wayland_data_control::DataControlReader::connect(guest),
            None => Ok(None),
        }
    }
}

#[cfg(target_os = "linux")]
impl ClipboardBackend for WaylandClipboard {
    fn set_text(
        &mut self,
        selection: ClipboardSelection,
        text: Option<&str>,
    ) -> Result<(), String> {
        let Some(text) = text else {
            return Err(
                "disowning a selection is not supported by the native Wayland clipboard backend"
                    .to_owned(),
            );
        };
        match selection {
            ClipboardSelection::Clipboard => self.clipboard.get().store(text.to_owned()),
        }
        // smithay-clipboard queues ownership requests to its protocol worker;
        // success here means accepted by that API, not compositor confirmation.
        Ok(())
    }

    fn text(
        &mut self,
        selection: ClipboardSelection,
        deadline: Instant,
    ) -> Result<text_policy::TextRead, String> {
        // Hyprland delivers the selection only to winit's data device, so
        // smithay's device can report an absence while the compositor holds a
        // selection.  Which selections may then consult the data-control
        // fallback is `text_policy::wayland_read`'s business.  smithay's own
        // read takes no deadline.
        let native = match selection {
            ClipboardSelection::Clipboard => self.clipboard.get().load(),
        };
        text_policy::wayland_read(selection, native, || self.data_control_text(deadline))
    }

    fn offer(
        &mut self,
        selection: ClipboardSelection,
        deadline: Instant,
    ) -> Result<ClipboardOffer, String> {
        let ClipboardSelection::Clipboard = selection;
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
        selection: ClipboardSelection,
        request: &ImageRequest,
        deadline: Instant,
    ) -> Result<ImageRead, String> {
        let ClipboardSelection::Clipboard = selection;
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
