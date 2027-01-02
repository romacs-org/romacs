//! Buffer names, kept in the canonical spelling of Lisp names (`symkey`) so
//! that no two names meet, whatever bytes or characters they hold.
use crate::{data::{self, Object}, lstring::{self, StrView}, symkey};
use std::borrow::Cow;

/// A buffer's name: `symkey::spelled` of the Lisp string it was made from.
/// The spelling is no text to show or search. Read the name through the
/// methods here.
#[derive(Clone, Debug, PartialEq, Eq, Hash, romacs_snapshot::Snapshot)]
pub(crate) struct BufferName(String);

/// The name that is TEXT, spelt in Rust.
impl From<&str> for BufferName {
    fn from(text: &str) -> Self {
        Self(symkey::escape_text(text).into_owned())
    }
}

/// As `BufferName::shown`.
impl std::fmt::Display for BufferName {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.shown())
    }
}

impl BufferName {
    pub(crate) fn from_view(view: StrView<'_>) -> Self {
        Self(symkey::spelled(view).into_owned())
    }
    /// The canonical spelling: equal for equal names and no others.
    pub(crate) fn key(&self) -> &str {
        &self.0
    }
    /// Whether the Lisp string VIEW is this name.
    pub(crate) fn spells(&self, view: StrView<'_>) -> bool {
        if self.0.is_ascii() { return view.bytes == self.0.as_bytes(); }
        symkey::spelled(view) == self.0
    }
    pub(crate) fn is_empty(&self) -> bool {
        self.0.is_empty()
    }
    /// Whether the name starts with a space, as an internal buffer's does.
    pub(crate) fn is_hidden(&self) -> bool {
        symkey::untagged(&self.0).starts_with(' ')
    }
    pub(crate) fn is_scratch(&self) -> bool {
        self.0 == "*scratch*"
    }
    /// The name with `<N>` after it.
    pub(super) fn with_suffix(&self, n: u64) -> Self {
        Self(format!("{}<{n}>", self.0))
    }
    /// The name's characters as internal multibyte bytes, a unibyte name's
    /// bytes above ASCII as raw-byte characters: what matchers compare.
    pub(crate) fn characters(&self) -> Cow<'_, [u8]> {
        symkey::to_internal(&self.0).map_or(Cow::Borrowed(self.0.as_bytes()), Cow::Owned)
    }
    /// How the names order as `value<` orders their strings, by character
    /// code. Not `Ord`: the unibyte FF and "ÿ" order alike and are two names.
    pub(crate) fn compare_chars(&self, other: &Self) -> std::cmp::Ordering {
        symkey::with_name(&self.0, |a| symkey::with_name(&other.0, |b| a.chars().cmp(b.chars())))
    }
    /// The name ready to enter Lisp's heap, unibyte where it was.
    pub(crate) fn object(&self) -> Object {
        symkey::with_name(&self.0, |view| {
            let bytes = data::StrBytes::from_slice(view.bytes);
            if view.multibyte { data::string_object(data::LispString::from_bytes(bytes, true)) } else { data::unibyte_object(bytes) }
        })
    }
    /// The name as text to show: a raw byte as `\NNN`, another character
    /// beyond Unicode as `\xNNNNNN`.
    pub(crate) fn shown(&self) -> Cow<'_, str> {
        use std::fmt::Write;
        let Some(bytes) = symkey::to_internal(&self.0) else { return Cow::Borrowed(&self.0) };
        let mut text = String::with_capacity(bytes.len());
        for code in lstring::chars_of(&bytes, true) {
            let _ = match char::from_u32(code) {
                Some(c) => text.write_char(c),
                None if code > lstring::MAX_5_BYTE_CHAR => write!(text, "\\{:03o}", code - lstring::BYTE8_OFFSET),
                None => write!(text, "\\x{code:x}"),
            };
        }
        Cow::Owned(text)
    }
    /// The name as shown, safe to join printer output (`symkey::escape_text`).
    pub(crate) fn printed(&self) -> String {
        symkey::escape_text(&self.shown()).into_owned()
    }
    pub(crate) fn storage_bytes(&self, capacity: bool) -> usize {
        if capacity { self.0.capacity() } else { self.0.len() }
    }
}

/// F of the key text of the slot registering the buffer named NAME,
/// `#:vm2-buffer:` before its spelling, built in one string the thread
/// reuses (F may build another).
pub(super) fn with_buffer_key<R>(name: &BufferName, f: impl FnOnce(&str) -> R) -> R {
    thread_local! { static KEY: std::cell::Cell<String> = const { std::cell::Cell::new(String::new()) }; }
    let mut key = KEY.take();
    key.clear();
    key.push_str("#:vm2-buffer:");
    key.push_str(&name.0);
    let result = f(&key);
    KEY.set(key);
    result
}

#[cfg(test)]
mod tests {
    use super::{BufferName, with_buffer_key};
    use crate::lstring::{StrView, char_string};

    fn multibyte(codes: &[u32]) -> BufferName {
        let mut bytes = Vec::new();
        for &code in codes {
            let mut one = [0; 5];
            let n = char_string(code, &mut one);
            bytes.extend_from_slice(&one[..n]);
        }
        BufferName::from_view(StrView { bytes: &bytes, chars: codes.len(), multibyte: true })
    }

    fn unibyte(bytes: &[u8]) -> BufferName {
        BufferName::from_view(StrView { bytes, chars: bytes.len(), multibyte: false })
    }

    #[test]
    fn names_that_once_met_keep_apart_and_show_what_they_hold() {
        let names = [
            (unibyte(b"\xff"), "\\377"),
            (multibyte(&[0x3f_ffff]), "\\377"),
            (multibyte(&[0x10_ffff]), "\u{10ffff}"),
            (multibyte(&[0x10_ff80]), "\u{10ff80}"),
            (multibyte(&[0xff]), "ÿ"),
            (unibyte(b"\xc3\xa9"), "\\303\\251"),
            (multibyte(&[0xe9]), "é"),
            (multibyte(&[0xfffd]), "\u{fffd}"),
            (multibyte(&[0xd800]), "\\xd800"),
            (multibyte(&[0x11_0000]), "\\x110000"),
            // U+FDD0 before what follows it in a unibyte name's tag and in
            // the escape of byte FF.
            (multibyte(&[0xfdd0, 0xf0800]), "\u{fdd0}\u{f0800}"),
            (multibyte(&[0xfdd0, 0xf07ff, 0xf07ff]), "\u{fdd0}\u{f07ff}\u{f07ff}"),
            (multibyte(&[0xfdd0]), "\u{fdd0}"),
            (BufferName::from("#:vm2-buffer:x"), "#:vm2-buffer:x"),
            (BufferName::from("x"), "x"),
        ];
        for (i, (name, shown)) in names.iter().enumerate() {
            assert_eq!(name.shown(), *shown);
            assert!(names[..i].iter().all(|(other, _)| other != name), "{name:?} is another's spelling");
        }
        assert_eq!(unibyte(b"x"), multibyte(&[0x78]), "ASCII is one name");
        assert_eq!(BufferName::from("a\u{fdd0}é"), multibyte(&[0x61, 0xfdd0, 0xe9]), "text spelt in Rust");
        with_buffer_key(&"é<2>".into(), |key| assert_eq!(key, "#:vm2-buffer:é<2>", "text stands for itself"));
    }

    #[test]
    fn a_unibyte_tag_hides_no_leading_space_and_takes_a_suffix() {
        assert!(unibyte(b" \xff").is_hidden() && multibyte(&[0x20, 0x3f_ffff]).is_hidden());
        assert!(!unibyte(b"\xff ").is_hidden() && !unibyte(b"").is_hidden());
        assert_eq!(unibyte(b"\xff").with_suffix(2), unibyte(b"\xff<2>"));
    }

    #[test]
    fn a_kept_string_spells_only_its_own_kind_of_name() {
        let view = |bytes: &'static [u8], multibyte| StrView { bytes, chars: 0, multibyte };
        let bytes = unibyte(b"\xc3\xa9");
        assert!(bytes.spells(view(b"\xc3\xa9", false)) && !bytes.spells(view(b"\xc3\xa9", true)));
        assert!(BufferName::from("x").spells(view(b"x", false)) && BufferName::from("x").spells(view(b"x", true)));
    }
}
