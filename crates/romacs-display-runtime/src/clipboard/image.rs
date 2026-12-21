//! Clipboard offers and bounded image reads: the values the native backends
//! answer with, and the checks every backend shares.
//!
//! Text and images are distinct operations.  `GetText` keeps its own policy
//! (`text_policy`); an image read never consults it and a text read never
//! reads image bytes.  Which offered type to take is the caller's policy: the
//! offer is reported as data, and a read names one MIME type explicitly.
//! Bytes are returned exactly as the owner sent them; conversion (TIFF to
//! PNG, say) happens at the caller's edge.

/// Hard ceiling on one image read, whatever the caller asks for.
pub(crate) const MAX_IMAGE_BYTES: usize = 64 << 20;

/// The types the selection owner offers, as MIME strings where the platform
/// names them otherwise (X11 atoms such as `UTF8_STRING`, `AppKit` UTIs).
/// Empty when nothing is offered or there is no owner.
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub(crate) struct ClipboardOffer {
    pub mimes: Vec<String>,
}

impl ClipboardOffer {
    pub(crate) fn into_mimes(self) -> Vec<String> {
        self.mimes
    }

    /// An offer of NAMES, each mapped by NORMALIZE (or dropped when it maps
    /// to nothing), first occurrence kept.
    pub(super) fn from_names<'a>(
        names: impl IntoIterator<Item = &'a str>,
        normalize: impl Fn(&str) -> Option<String>,
    ) -> Self {
        let mut mimes: Vec<String> = Vec::new();
        for mime in names.into_iter().filter_map(normalize) {
            if !mimes.contains(&mime) {
                mimes.push(mime);
            }
        }
        Self { mimes }
    }

}

/// A validated request for one image type, at most `limit` bytes.
#[derive(Clone, Debug, Eq, PartialEq)]
pub(crate) struct ImageRequest {
    mime: String,
    limit: usize,
}

impl ImageRequest {
    /// Read MIME, an `image/*` type spelled as offered (parameters kept),
    /// up to `MAX_BYTES` (clamped to `MAX_IMAGE_BYTES`).  Anything else is
    /// refused: this path must not become a second, unvalidated text read.
    pub(crate) fn new(mime: &str, max_bytes: usize) -> Result<Self, String> {
        let mime = mime.trim();
        let is_image = mime
            .get(..6)
            .is_some_and(|kind| kind.eq_ignore_ascii_case("image/"))
            && mime.len() > 6;
        if !is_image {
            return Err(format!("not an image MIME type: {mime:?}"));
        }
        if max_bytes == 0 {
            return Err("image read limit must be positive".to_owned());
        }
        Ok(Self {
            mime: mime.to_owned(),
            limit: max_bytes.min(MAX_IMAGE_BYTES),
        })
    }

    #[cfg(any(target_os = "macos", test))]
    pub(crate) fn mime(&self) -> &str {
        &self.mime
    }

    pub(crate) fn limit(&self) -> usize {
        self.limit
    }

    /// Whether OFFERED names this request's type.
    #[cfg(any(target_os = "linux", test))]
    pub(super) fn matches(&self, offered: &str) -> bool {
        offered.eq_ignore_ascii_case(&self.mime)
    }

    /// The answer for BYTES the owner sent as MIME for this request.
    pub(super) fn answer(&self, mime: &str, bytes: Vec<u8>) -> ImageRead {
        if bytes.len() > self.limit {
            ImageRead::TooLarge { limit: self.limit }
        } else {
            ImageRead::Image {
                mime: mime.to_owned(),
                bytes,
            }
        }
    }
}

/// What an image read produced.  `Err` beside it is reserved for transport
/// and worker failures, as for text.
#[derive(Clone, Debug, Eq, PartialEq)]
pub(crate) enum ImageRead {
    /// The owner's bytes for MIME, unconverted.
    Image { mime: String, bytes: Vec<u8> },
    /// No owner, or the owner does not offer the requested type.
    NotOffered,
    /// The owner offers it, but it exceeds the request's limit; nothing is
    /// returned.
    TooLarge { limit: usize },
}

impl ImageRead {
    /// The bridge's shape: bytes, or `None` when not offered; an oversized
    /// image is an error, never a truncated one.
    pub(crate) fn into_bytes(self) -> Result<Option<Vec<u8>>, String> {
        match self {
            Self::Image { bytes, .. } => Ok(Some(bytes)),
            Self::NotOffered => Ok(None),
            Self::TooLarge { limit } => Err(format!("clipboard image exceeds {limit} bytes")),
        }
    }
}

/// Bytes accumulated from a streamed transfer, refusing to grow past a limit.
#[cfg(any(target_os = "linux", test))]
pub(super) struct BoundedBytes {
    bytes: Vec<u8>,
    limit: usize,
}

/// A streamed transfer passed its limit.
#[cfg(any(target_os = "linux", test))]
#[derive(Debug, Eq, PartialEq)]
pub(super) struct Exceeded;

#[cfg(any(target_os = "linux", test))]
impl BoundedBytes {
    pub(super) fn new(limit: usize) -> Self {
        Self {
            bytes: Vec::new(),
            limit,
        }
    }

    pub(super) fn extend(&mut self, chunk: &[u8]) -> Result<(), Exceeded> {
        if chunk.len() > self.limit - self.bytes.len() {
            return Err(Exceeded);
        }
        self.bytes.extend_from_slice(chunk);
        Ok(())
    }

    pub(super) fn into_bytes(self) -> Vec<u8> {
        self.bytes
    }
}

/// The MIME spelling of a selection target, or `None` for targets that name
/// no content (`TARGETS`, `TIMESTAMP`, ...).  X11 and Wayland owners both
/// offer the legacy X11 text targets, so every Linux offer goes through this.
#[cfg(any(target_os = "linux", test))]
pub(super) fn selection_target_mime(name: &str) -> Option<String> {
    match name {
        "UTF8_STRING" => Some("text/plain;charset=utf-8".to_owned()),
        "STRING" | "TEXT" => Some("text/plain".to_owned()),
        _ if name.contains('/') => Some(name.to_owned()),
        _ => None,
    }
}

/// `AppKit` pasteboard types this reader maps, both ways.
#[cfg(any(target_os = "macos", test))]
const APPKIT_TYPES: &[(&str, &str)] = &[
    ("public.png", "image/png"),
    ("public.tiff", "image/tiff"),
    ("public.jpeg", "image/jpeg"),
    ("com.compuserve.gif", "image/gif"),
    ("public.heic", "image/heic"),
    ("org.webmproject.webp", "image/webp"),
    ("com.microsoft.bmp", "image/bmp"),
    ("public.utf8-plain-text", "text/plain;charset=utf-8"),
    ("public.html", "text/html"),
    ("public.file-url", "text/uri-list"),
];

#[cfg(any(target_os = "macos", test))]
pub(super) fn appkit_type_mime(uti: &str) -> Option<String> {
    APPKIT_TYPES
        .iter()
        .find(|(name, _)| *name == uti)
        .map(|(_, mime)| (*mime).to_owned())
}

#[cfg(any(target_os = "macos", test))]
pub(super) fn appkit_type_for_mime(mime: &str) -> Option<&'static str> {
    APPKIT_TYPES
        .iter()
        .find(|(_, known)| known.eq_ignore_ascii_case(mime))
        .map(|(uti, _)| *uti)
}

#[cfg(test)]
#[path = "tests/image_test.rs"]
mod tests;
