//! The text policy's decision table, pinned.
//!
//! Every row here is behaviour the backends must agree on: the MIME preference
//! and decode rules mirror smithay-clipboard 0.7.3 (`mime.rs::find_allowed`,
//! `state.rs` post-processing), and the classifier is the only place its
//! native errors become clipboard state.  arboard's, which every platform
//! reads through, are pinned in `clipboard_test.rs`.

use super::*;
use std::io;

fn offered(mimes: &[&str]) -> Vec<String> {
    mimes.iter().map(|mime| (*mime).to_owned()).collect()
}

fn no_offer() -> io::Result<String> {
    Err(io::Error::other("selection is empty"))
}

fn no_text_mime() -> io::Result<String> {
    Err(io::Error::new(
        io::ErrorKind::NotFound,
        "supported mime-type is not found",
    ))
}

#[test]
fn utf8_types_win_in_offer_order_and_plain_text_is_a_fallback() {
    assert_eq!(
        TextMime::choose(&offered(&[
            "text/plain",
            "UTF8_STRING",
            "text/plain;charset=utf-8"
        ])),
        Some((TextMime::Utf8String, "UTF8_STRING"))
    );
    // Asked for by the name it was offered under.
    assert_eq!(
        TextMime::choose(&offered(&["TEXT", "text/plain;charset=UTF-8"])),
        Some((TextMime::TextPlainUtf8, "text/plain;charset=UTF-8"))
    );
    assert_eq!(
        TextMime::choose(&offered(&["image/png", "text/plain"])),
        Some((TextMime::TextPlain, "text/plain"))
    );
}

#[test]
fn offers_without_a_text_type_have_no_text() {
    assert_eq!(TextMime::choose(&offered(&[])), None);
    assert_eq!(
        TextMime::choose(&offered(&[
            "image/png",
            "text/plain;charset=iso-8859-1",
            "STRING"
        ])),
        None
    );
}

#[test]
fn plain_text_line_ends_are_normalized_like_smithay_clipboard() {
    let bytes = b"a\r\nb\rc\n";
    assert_eq!(TextMime::TextPlainUtf8.decode(bytes), "a\nb\nc\n");
    assert_eq!(TextMime::TextPlain.decode(bytes), "a\nb\nc\n");
    assert_eq!(TextMime::Utf8String.decode(bytes), "a\r\nb\rc\n");
}

#[test]
fn invalid_utf8_is_decoded_lossily() {
    assert_eq!(TextMime::Utf8String.decode(b"ok\xff"), "ok\u{fffd}");
}

#[test]
fn smithay_absences_keep_their_two_reasons() {
    assert_eq!(
        classify_smithay(&no_offer().unwrap_err()),
        Some(TextAbsence::NoSelection)
    );
    assert_eq!(
        classify_smithay(&no_text_mime().unwrap_err()),
        Some(TextAbsence::TargetUnavailable)
    );
}

#[test]
fn smithay_failures_are_not_absences() {
    for message in [
        "client doesn't have focus",
        "no events received on any seat",
        "active seat lost",
        "clipboard is dead.",
    ] {
        assert_eq!(
            classify_smithay(&io::Error::other(message)),
            None,
            "{message} is a failure, not an absence"
        );
    }
}

#[test]
fn a_smithay_read_is_text_an_absence_or_a_failure() {
    assert_eq!(smithay_text(Ok(String::new())), Ok(TextRead::Text(String::new())), "empty text is text");
    assert_eq!(smithay_text(no_offer()), Ok(TextRead::NoSelection));
    assert_eq!(smithay_text(no_text_mime()), Ok(TextRead::TargetUnavailable));
    assert_eq!(smithay_text(Err(io::Error::other("active seat lost"))), Err("active seat lost".to_owned()));
}

#[test]
fn only_text_reaches_the_evaluator_facing_wire() {
    assert_eq!(
        TextRead::Text("x".to_owned()).into_option(),
        Some("x".to_owned())
    );
    assert_eq!(
        TextRead::Text(String::new()).into_option(),
        Some(String::new())
    );
    assert_eq!(TextRead::NoSelection.into_option(), None);
    assert_eq!(TextRead::TargetUnavailable.into_option(), None);
    assert_eq!(TextRead::Indeterminate.into_option(), None);
}

#[test]
fn text_mime_spellings_round_trip_exactly() {
    for (mime, spelling) in [
        (TextMime::TextPlainUtf8, "text/plain;charset=utf-8"),
        (TextMime::Utf8String, "UTF8_STRING"),
        (TextMime::TextPlain, "text/plain"),
    ] {
        assert_eq!(mime.as_str(), spelling);
        assert_eq!(spelling.parse::<TextMime>(), Ok(mime));
        assert_eq!(TextMime::choose(&offered(&[spelling])), Some((mime, spelling)));
    }
}

#[test]
fn text_mime_recognition_does_not_accept_aliases_or_normalize_names() {
    for spelling in [
        "TextPlainUtf8",
        "Utf8String",
        "TextPlain",
        "utf8_string",
        "TEXT/PLAIN",
        " text/plain",
        "text/plain ",
        "text/plain; charset=utf-8",
    ] {
        assert!(spelling.parse::<TextMime>().is_err(), "{spelling}");
        assert_eq!(TextMime::choose(&offered(&[spelling])), None, "{spelling}");
    }
}
