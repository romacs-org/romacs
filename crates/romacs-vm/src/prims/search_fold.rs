//! Text folded for searching (`romacs_core::search_fold`), for Lisp.
use super::{Fault, Value};
use crate::data::StrBytes;
use crate::lstring::{StrView, char_string};
use crate::quit::KERNEL_CHUNK;
use romacs_core::search_fold::fold_char;

// (romacs-search-fold STRING): STRING as it is searched, without case or
// accents: "αντωνησ" for "Αντώνης", "O’Møller" as "o'moller".  Raw bytes and
// characters outside Unicode stay as they are.  STRING itself when that is
// what it folds to, else a new string without text properties; an accent
// written as a character of its own is left out, so it may be shorter.
defsubr! { name = "romacs-search-fold", gnu = "romacs:search", effect = Pure,
fn romacs_search_fold(cx, string: Value) {
    let view = cx.string_ref(string).ok_or_else(|| Fault::Wrong("stringp", string))?;
    let multibyte = view.is_multibyte();
    let bytes = if view.bytes().len() <= KERNEL_CHUNK {
        let mut bytes = StrBytes::with_capacity(view.bytes().len());
        append_folded(&mut bytes, view.chars(), multibyte);
        bytes
    } else {
        let copy = cx.string_view(string)?;
        cx.quittable(|cx| cx.unless_stopped(|stop| folded_polled(copy.view(), || stop.due())))?
    };
    if cx.string_ref(string).is_some_and(|view| *view.bytes() == *bytes) { return Ok(string); }
    Ok(cx.make_string(bytes, multibyte))
}}

/// The bytes of a long `view`'s text folded; None when `stopped`, asked
/// between its parts, says to stop.
fn folded_polled(view: StrView<'_>, stopped: impl Fn() -> bool) -> Option<StrBytes> {
    let mut bytes = StrBytes::with_capacity(view.bytes().len());
    for part in view.char_parts(KERNEL_CHUNK) {
        if stopped() { return None; }
        append_folded(&mut bytes, part, view.is_multibyte());
    }
    Some(bytes)
}

/// Add what `codes`, of a string that is `multibyte` or not, fold to.
fn append_folded(bytes: &mut StrBytes, codes: impl Iterator<Item = u32>, multibyte: bool) {
    let mut encoded = [0; 5];
    for code in codes {
        // A unibyte string's byte is no Latin-1 character.
        match char::from_u32(code).filter(|c| multibyte || c.is_ascii()) {
            Some(c) => fold_char(c, &mut |c| bytes.extend_from_slice(c.encode_utf8(&mut encoded).as_bytes())),
            None if multibyte => {
                let width = char_string(code, &mut encoded);
                bytes.extend_from_slice(&encoded[..width]);
            }
            None => bytes.push(crate::lstring::low_byte(code)),
        }
    }
}

#[cfg(test)]
mod tests {
    use crate::Vm;

    #[test]
    fn folds_text_and_keeps_what_is_no_text() {
        let mut vm = Vm::new();
        for (source, expected) in [
            ("(romacs-search-fold \"Συλλογή της ΑΝΑΤΟΜΊΑΣ, 1\")", "\"συλλογη τησ ανατομιασ, 1\""),
            // Itself when nothing changes, with its properties.
            ("(let ((s (propertize \"ascii 1\" 'p 1))) (eq s (romacs-search-fold s)))", "t"),
            // Bytes: \\311 is no É.  A raw byte, a surrogate and a code past Unicode.
            ("(let ((s (romacs-search-fold (unibyte-string 65 201)))) (list (multibyte-string-p s) (append s nil)))", "(nil (97 201))"),
            ("(append (romacs-search-fold (string 201 4194249 55296 2097152)) nil)", "(101 4194249 55296 2097152)"),
            // Longer than one part between two polls.
            ("(let ((s (romacs-search-fold (make-string 20000 ?Ά)))) (list (length s) (aref s 19999)))", "(20000 945)"),
        ] {
            let value = vm.eval_source_raw(source).unwrap();
            assert_eq!(vm.display(value).unwrap(), expected, "{source}");
        }
    }
}
