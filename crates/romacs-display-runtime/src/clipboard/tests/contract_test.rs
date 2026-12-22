//! The contract every [`ClipboardBackend`] satisfies, and the fakes that prove
//! the assertions have teeth.
//!
//! The contract is deliberately about the *shape* of an answer, not about any
//! one backend's mechanism:
//!
//! 1. an absent selection is an answer (`TextRead::NoSelection`,
//!    `TextRead::TargetUnavailable`, or `TextRead::Indeterminate`), never an
//!    `Err` — `Err` is reserved for transport and worker failures;
//! 2. text round-trips where the backend can read the selection it set;
//! 3. `Text("")` is text, not absence.
//!
//! `assert_image_contract` states the same for offers and image reads.  The
//! wl-paste, X11 and `AppKit` tests run it against their own readers.
//!
//! What these tests cannot see: the Wayland data-control protocol against a
//! compositor, and cross-process ownership.  The live check at the bottom is
//! opt-in, as is the X11 reader's.

use super::image::Transfer;
use super::*;

/// The smallest backend that honours the contract: one owned string per
/// selection.
#[derive(Default)]
struct FakeBackend {
    selections: std::collections::HashMap<ClipboardSelection, String>,
}

impl ClipboardBackend for FakeBackend {
    fn set_text(
        &mut self,
        selection: ClipboardSelection,
        text: Option<&str>,
    ) -> Result<(), String> {
        match text {
            Some(text) => {
                self.selections.insert(selection, text.to_owned());
            }
            None => {
                self.selections.remove(&selection);
            }
        }
        Ok(())
    }

    fn text(&mut self, selection: ClipboardSelection, _deadline: Instant) -> Result<text_policy::TextRead, String> {
        Ok(match self.selections.get(&selection) {
            Some(text) => text_policy::TextRead::Text(text.clone()),
            None => text_policy::TextRead::NoSelection,
        })
    }
}

/// Reports every absence as a transport error; the contract's first check
/// must catch this.
struct LyingBackend;

impl ClipboardBackend for LyingBackend {
    fn set_text(
        &mut self,
        _selection: ClipboardSelection,
        _text: Option<&str>,
    ) -> Result<(), String> {
        Ok(())
    }

    fn text(&mut self, _selection: ClipboardSelection, _deadline: Instant) -> Result<text_policy::TextRead, String> {
        Err("selection is empty".to_owned())
    }
}

/// Assert the text contract against any backend.
fn assert_contract(backend: &mut dyn ClipboardBackend) {
    const PROBE: &str = "romacs clipboard contract probe 3f8a2c";
    let clipboard = ClipboardSelection::Clipboard;
    let soon = || Instant::now() + Duration::from_secs(5);

    // 1. Absence is an answer, not a transport error.
    backend
        .text(clipboard, soon())
        .expect("absence must be an answer, not a transport error");

    // 2. Text round-trips.
    backend
        .set_text(clipboard, Some(PROBE))
        .expect("setting text must not fail");
    assert_eq!(
        backend.text(clipboard, soon()).expect("reading text must not fail"),
        text_policy::TextRead::Text(PROBE.to_owned()),
        "a backend must read back the text it was given"
    );

    // 3. An empty string is text, not absence.
    backend
        .set_text(clipboard, Some(""))
        .expect("setting empty text must not fail");
    assert_eq!(
        backend.text(clipboard, soon()).expect("reading text must not fail"),
        text_policy::TextRead::Text(String::new()),
        "an empty selection is text, not absence"
    );

    // 1 again, for the cleared state.
    backend
        .set_text(clipboard, None)
        .expect("clearing must not fail");
    let cleared = backend
        .text(clipboard, soon())
        .expect("absence must be an answer, not a transport error");
    assert_ne!(
        cleared,
        text_policy::TextRead::Text(String::new()),
        "a cleared selection must not read as empty text"
    );
}

/// Assert the offer and image contract for an owner that publishes PNG as
/// `image/png` and no `image/x-absent`.
pub(super) fn assert_image_contract(
    png: &[u8],
    offer: impl Fn() -> ClipboardOffer,
    read: impl Fn(&ImageRequest) -> ImageRead,
) {
    let read = |mime: &str, limit| read(&ImageRequest::new(mime, limit).unwrap());
    let mimes = offer().into_mimes();

    // 1. What is offered can be read, under the name it was offered by.
    assert!(mimes.iter().any(|mime| mime == "image/png"), "PNG missing from {mimes:?}");
    for mime in mimes.iter().filter(|mime| mime.starts_with("image/")) {
        assert!(
            matches!(read(mime, MAX_IMAGE_BYTES), ImageRead::Image { .. }),
            "offered {mime} must read back"
        );
    }

    // 2. The owner's bytes, whatever the case of the name.
    assert_eq!(read("IMAGE/PNG", MAX_IMAGE_BYTES).into_bytes(), Ok(Some(png.to_vec())));

    // 3. An image is whole or refused, never cut short.
    assert_eq!(read("image/png", png.len()).into_bytes(), Ok(Some(png.to_vec())));
    let limit = png.len() - 1;
    assert_eq!(read("image/png", limit), ImageRead::TooLarge { limit });

    // 4. A type nobody offers is absence.
    assert_eq!(read("image/x-absent", MAX_IMAGE_BYTES), ImageRead::NotOffered);
}

fn png_offer() -> ClipboardOffer {
    ClipboardOffer::from_targets(&["UTF8_STRING".to_owned(), "image/png".to_owned()])
}

#[test]
fn an_owner_read_through_the_shared_policy_satisfies_the_image_contract() {
    assert_image_contract(b"\x89PNG", png_offer, |request| {
        request
            .read_offered(png_offer().into_mimes(), |_| Ok(Transfer::Complete(b"\x89PNG".to_vec())))
            .unwrap()
    });
}

#[test]
#[should_panic(expected = "offered image/png must read back")]
fn an_offer_that_cannot_be_read_fails_the_image_contract() {
    assert_image_contract(b"\x89PNG", png_offer, |_| ImageRead::NotOffered);
}

#[test]
#[should_panic(expected = "TooLarge")]
fn an_image_cut_short_at_its_limit_fails_the_image_contract() {
    assert_image_contract(b"\x89PNG", png_offer, |request| {
        let sent = b"\x89PNG".iter().copied().take(request.limit()).collect();
        request.read_offered(png_offer().into_mimes(), |_| Ok(Transfer::Complete(sent))).unwrap()
    });
}

#[test]
fn the_fake_backend_satisfies_the_text_contract() {
    assert_contract(&mut FakeBackend::default());
}

#[test]
#[should_panic(expected = "absence must be an answer")]
fn a_backend_that_reports_absence_as_an_error_fails_the_contract() {
    assert_contract(&mut LyingBackend);
}

/// Opt-in live check against the real system clipboard.  It writes and clears
/// the CLIPBOARD selection, so it runs only when
/// `ROMACS_CLIPBOARD_LIVE_TEST` is set.
#[test]
fn live_backend_satisfies_the_text_contract() {
    if std::env::var_os("ROMACS_CLIPBOARD_LIVE_TEST").is_none() {
        return;
    }
    let mut backend = ArboardClipboard::new().expect("system clipboard should open");
    assert_contract(&mut backend);
}
