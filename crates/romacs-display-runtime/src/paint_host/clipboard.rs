//! Clipboard requests share a deadline with the display worker.

use super::PaintSender;
use crate::thread_comm::{ClipboardCommand, ClipboardSelection, RenderCommand, Reply};

impl PaintSender {
    /// Ask the display worker for CLIPBOARD text. Only the evaluator waits,
    /// for up to one second. Missing text gives `Ok(None)`, while an empty
    /// string is a successful text reply.
    ///
    /// # Errors
    /// The request cannot be queued, fails in the worker, times out or has no valid reply.
    pub fn clipboard_text(&self) -> Result<Option<String>, String> {
        romacs_display_protocol::call_count::count("sender.clipboard_text");
        self.clipboard_request(
            |expires_at, request| ClipboardCommand::GetText { selection: ClipboardSelection::Clipboard, expires_at, request },
            |reply| match reply {
                Reply::Text(text) => text,
                other => Err(format!("clipboard read answered {other:?}")),
            },
        )
    }

    /// The MIME types the CLIPBOARD owner offers, as the display names them
    /// (Wayland and X11 spellings kept, parameters included; `AppKit` types
    /// mapped to MIME).  Empty when nothing is offered.  Reads no content.
    ///
    /// # Errors
    /// As for `clipboard_text`, or the display cannot probe offers.
    pub fn clipboard_offers(&self) -> Result<Vec<String>, String> {
        romacs_display_protocol::call_count::count("sender.clipboard_offers");
        self.clipboard_request(
            |expires_at, request| ClipboardCommand::Offers { selection: ClipboardSelection::Clipboard, expires_at, request },
            |reply| match reply {
                Reply::Offers(offers) => offers,
                other => Err(format!("clipboard offer probe answered {other:?}")),
            },
        )
    }

    /// The CLIPBOARD owner's bytes for MIME, an offered `image/*` type, at
    /// most `MAX_IMAGE_BYTES`; `Ok(None)` when it is not offered.  Bytes are
    /// the owner's, except that `AppKit` answers a PNG request from a TIFF-only
    /// pasteboard by converting it.
    ///
    /// # Errors
    /// MIME is not an image type, the image exceeds the limit, or as for
    /// `clipboard_text`.
    pub fn clipboard_image(&self, mime: &str) -> Result<Option<Vec<u8>>, String> {
        romacs_display_protocol::call_count::count("sender.clipboard_image");
        self.clipboard_request(
            |expires_at, request| ClipboardCommand::ReadImage {
                selection: ClipboardSelection::Clipboard,
                mime: mime.to_owned(),
                max_bytes: crate::clipboard::MAX_IMAGE_BYTES,
                expires_at,
                request,
            },
            |reply| match reply {
                Reply::Image(image) => image,
                other => Err(format!("clipboard image read answered {other:?}")),
            },
        )
    }

    /// Publish owned CLIPBOARD text through the same worker. A timeout is not
    /// a background-command result or proof of cancellation: native work that
    /// already started may finish later; queued expired requests are rejected.
    ///
    /// # Errors
    /// The request cannot be queued, fails in the worker, times out or has no valid reply.
    pub fn set_clipboard_text(&self, text: &str) -> Result<(), String> {
        romacs_display_protocol::call_count::count("sender.set_clipboard_text");
        self.clipboard_request(
            |expires_at, request| ClipboardCommand::SetText {
                selection: ClipboardSelection::Clipboard,
                text: Some(text.to_owned()),
                expires_at,
                request,
            },
            |reply| match reply {
                Reply::Done(done) => done,
                other => Err(format!("clipboard write answered {other:?}")),
            },
        )
    }

    /// A clipboard request by id, answered within a second: COMMAND made
    /// with its deadline and id, its reply read by ANSWER.
    fn clipboard_request<T: Send + 'static>(
        &self,
        command: impl FnOnce(std::time::Instant, u64) -> ClipboardCommand,
        answer: fn(Reply) -> Result<T, String>,
    ) -> Result<T, String> {
        // CLOCK: the clipboard worker and caller share one real-time I/O deadline.
        let expires_at = std::time::Instant::now() + std::time::Duration::from_secs(1);
        let (reply, response) = crossbeam_channel::bounded(1);
        let request = self.next_request();
        self.facts.expect(request, Box::new(move |done| { let _ = reply.send(answer(done)); }));
        if let Err(error) = self.commands.try_send(RenderCommand::Clipboard(command(expires_at, request))) {
            self.facts.forget(request);
            return Err(format!("clipboard request could not be queued: {error}"));
        }
        self.proxy.wake_up();
        response.recv_deadline(expires_at).map_err(|error| match error {
            crossbeam_channel::RecvTimeoutError::Timeout => "clipboard request timed out".to_owned(),
            crossbeam_channel::RecvTimeoutError::Disconnected => "clipboard reply channel closed".to_owned(),
        })?
    }
}
