//! The one clipboard text policy: MIME preference, decoding, and absence
//! classification.
//!
//! Four readers can answer a text read — the `ext-data-control-v1` and X11
//! ones here, which end at the request's deadline, and smithay-clipboard and
//! arboard, which take none and answer where those cannot — and they must all
//! answer it the same way.  This module owns
//! the parts of that answer we control:
//!
//! * which MIME spellings count as text and in what order (`TextMime::choose`,
//!   matching smithay-clipboard's `mime.rs::find_allowed`);
//! * how transferred bytes become a `String` (`TextMime::decode`, matching
//!   smithay-clipboard's `state.rs` post-processing);
//! * which native errors mean "nothing to paste" rather than failure
//!   (`classify_smithay`, `classify_arboard`).
//!
//! # What this module does not do
//!
//! It does not decode for smithay-clipboard or arboard.  Both pick and decode a
//! representation internally and hand back a `String` (arboard even decodes
//! X11's Latin-1 `STRING` atom), and smithay-clipboard never exposes the
//! offer's MIME list.  Their choice is dependency behaviour we cannot
//! intercept, so the policy classifies their outcomes instead.  The raw-bytes
//! decode path (the data-control and X11 readers) is the one this module fully
//! owns; a backend that receives bytes routes them through `choose`/`decode`
//! here rather than growing another copy.
//!
//! The smithay-clipboard rows are Linux's; `classify_arboard` is every other
//! platform's, where arboard reads.

/// Why a text read produced no text: a recognized absence, not a failure.
///
/// The classifiers answer `Some` for these and `None` for a real error, so the
/// name matches the side of the `Option` it appears on.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) enum TextAbsence {
    /// No selection owner. Only the Linux readers can tell.
    #[cfg(target_os = "linux")]
    NoSelection,
    /// An owner exists, but it offers none of the text MIMEs this backend reads.
    ///
    /// Only the Linux readers can tell this apart from `NoSelection`, so the
    /// variant exists only on a platform that has one.
    #[cfg(target_os = "linux")]
    TargetUnavailable,
    /// The backend cannot tell those two apart: it reports one error for both
    /// an empty clipboard and contents in a format it cannot read (arboard's
    /// `ContentNotAvailable`).  Guessing either way would state a fact the
    /// backend does not know.
    #[cfg(any(not(target_os = "linux"), test))]
    Indeterminate,
}

impl From<TextAbsence> for TextRead {
    fn from(absence: TextAbsence) -> Self {
        match absence {
            #[cfg(target_os = "linux")]
            TextAbsence::NoSelection => Self::NoSelection,
            #[cfg(target_os = "linux")]
            TextAbsence::TargetUnavailable => Self::TargetUnavailable,
            #[cfg(any(not(target_os = "linux"), test))]
            TextAbsence::Indeterminate => Self::Indeterminate,
        }
    }
}

/// What a best-available text read produced.
#[derive(Debug, Eq, PartialEq)]
pub(super) enum TextRead {
    /// An owner published text (possibly the empty string).
    Text(String),
    /// No selection owner: only the Linux readers can tell.
    #[cfg(any(target_os = "linux", test))]
    NoSelection,
    /// An owner exists, but it offers none of the text MIMEs we read; see
    /// `TextAbsence::TargetUnavailable` for why this is Linux-only.
    #[cfg(target_os = "linux")]
    TargetUnavailable,
    /// The backend cannot tell "no owner" from "unreadable contents"; see
    /// `TextAbsence::Indeterminate`.
    #[cfg(any(not(target_os = "linux"), test))]
    Indeterminate,
}

impl TextRead {
    /// The answer the evaluator-facing wire carries: text, or `None` for any
    /// absence.  The absence reasons stay distinct inside the runtime so
    /// callers can tell "nothing is selected" from "something is selected that
    /// we cannot read", and can see when the backend does not know which.
    pub(super) fn into_option(self) -> Option<String> {
        match self {
            Self::Text(text) => Some(text),
            #[cfg(any(target_os = "linux", test))]
            Self::NoSelection => None,
            #[cfg(any(not(target_os = "linux"), test))]
            Self::Indeterminate => None,
            #[cfg(target_os = "linux")]
            Self::TargetUnavailable => None,
        }
    }
}

/// The text MIME spellings, in smithay-clipboard's preference order.
#[cfg(target_os = "linux")]
#[derive(Clone, Copy, Debug, Eq, PartialEq, strum::EnumString, strum::IntoStaticStr)]
pub(super) enum TextMime {
    #[strum(serialize = "text/plain;charset=utf-8", ascii_case_insensitive)]
    TextPlainUtf8,
    #[strum(serialize = "UTF8_STRING")]
    Utf8String,
    #[strum(serialize = "text/plain")]
    TextPlain,
}

#[cfg(target_os = "linux")]
impl TextMime {
    /// What Romacs offers its text as. `UTF8_STRING` is first, so that
    /// `choose` takes it and Romacs reads its own line ends back as they were.
    pub(super) const OFFERED: [Self; 3] = [Self::Utf8String, Self::TextPlainUtf8, Self::TextPlain];

    pub(super) fn as_str(self) -> &'static str {
        self.into()
    }

    /// The first UTF-8 type offered, else plain text as a fallback, with the
    /// name to ask its owner for: as it was offered.  Mirrors
    /// smithay-clipboard's `MimeType::find_allowed`, so the data-control
    /// reader and smithay answer the same offer identically, but for the
    /// charset's letter case, which some owners write as `UTF-8`.
    pub(super) fn choose(offered: &[String]) -> Option<(Self, &str)> {
        let mut fallback = None;
        for mime in offered {
            match mime.parse::<Self>() {
                Ok(Self::TextPlain) => fallback = Some((Self::TextPlain, mime.as_str())),
                Ok(utf8) => return Some((utf8, mime)),
                Err(_) => {}
            }
        }
        fallback
    }

    /// Decode transferred bytes the way smithay-clipboard does: lossy UTF-8,
    /// and CR/CRLF line ends normalized to LF for the `text/plain` types.
    pub(super) fn decode(self, bytes: &[u8]) -> String {
        let text = String::from_utf8_lossy(bytes).into_owned();
        match self {
            Self::TextPlainUtf8 | Self::TextPlain => text.replace("\r\n", "\n").replace('\r', "\n"),
            Self::Utf8String => text,
        }
    }
}

/// Classify a smithay-clipboard read error.
///
/// This is the only place its message strings appear.  They are matched
/// because smithay-clipboard 0.7.3 exposes no typed error for them: an unowned
/// selection is `Error::other("selection is empty")` and an offer without a
/// readable text type is `Error::new(NotFound, "supported mime-type is not
/// found")` (`state.rs:149-186`).  Anything else — no keyboard focus, no seat,
/// a dead worker — is a real failure and returns `None`.
#[cfg(target_os = "linux")]
pub(super) fn classify_smithay(err: &std::io::Error) -> Option<TextAbsence> {
    if err.kind() == std::io::ErrorKind::NotFound
        || err.to_string() == "supported mime-type is not found"
    {
        return Some(TextAbsence::TargetUnavailable);
    }
    match err.to_string().as_str() {
        "selection is empty" => Some(TextAbsence::NoSelection),
        _ => None,
    }
}

/// Classify an arboard read error.
///
/// arboard's `ContentNotAvailable` covers both "the clipboard is empty" and
/// "the contents have an incompatible format" (`common.rs:19-24`), so it can
/// never name a specific absence and maps to `Indeterminate`.  Every other
/// variant is a real failure.  (`Error` is `#[non_exhaustive]`, so the
/// catch-all is required.)
#[cfg(any(not(target_os = "linux"), test))]
pub(super) fn classify_arboard(err: &arboard::Error) -> Option<TextAbsence> {
    match err {
        arboard::Error::ContentNotAvailable => Some(TextAbsence::Indeterminate),
        _ => None,
    }
}

/// What a smithay-clipboard read answered.  An error that does not classify
/// (no focus, no seat, dead worker) is a real failure.
#[cfg(target_os = "linux")]
pub(super) fn smithay_text(result: std::io::Result<String>) -> Result<TextRead, String> {
    match result {
        Ok(text) => Ok(TextRead::Text(text)),
        Err(err) => classify_smithay(&err).map(TextRead::from).ok_or_else(|| err.to_string()),
    }
}

#[cfg(all(test, target_os = "linux"))]
#[path = "tests/text_policy_test.rs"]
mod tests;
