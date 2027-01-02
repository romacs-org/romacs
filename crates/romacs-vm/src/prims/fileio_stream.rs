//! Choose a streaming path for `insert-file-contents`. Return to the ordinary
//! decoder when the bytes or coding system require more than a direct insert.
use super::{checked_fixnum, Fault, Leaf, Value};
use romacs_core::file_encoding::{SPECIAL_CR, SPECIAL_NUL};
use romacs_store::{BytePiece, Piece};

#[derive(Clone, Copy)]
enum StreamKind {
    Raw,
    Utf8,
}

fn stream_plan_undecided(
    cx: &mut Leaf<'_>,
    bytes: Value,
    coding: Value,
    attrs: Value,
    eols: Value,
    inhibit_eol: bool,
) -> std::result::Result<Option<(StreamKind, Value)>, Fault> {
    let Some((is_ascii, has_lf)) = cx.file_piece_summary(bytes) else { return Ok(None) };
    let (inhibit_nbd, _) = cx.coding_detection_inhibitors(attrs)?;
    let forbid = (if inhibit_nbd { 0 } else { SPECIAL_NUL })
        | (if inhibit_eol { 0 } else { SPECIAL_CR });
    if is_ascii {
        if cx.vector_get(attrs, checked_fixnum(5)?)? == Value::NIL
            || cx.variable_or_nil("disable-ascii-optimization")? != Value::NIL {
            return Ok(None);
        }
        if cx.quittable(|cx| cx.file_piece_without_special(bytes, forbid))? != Some(true) {
            return Ok(None);
        }
        let final_coding = if cx.kind(eols) == crate::prim::leaf::Kind::Vector && !inhibit_eol && has_lf {
            cx.vector_get(eols, checked_fixnum(0)?)?
        } else {
            coding
        };
        return Ok(Some((StreamKind::Raw, final_coding)));
    }
    let prefer_utf_8 = cx.vector_get(attrs, checked_fixnum(29)?)? != Value::NIL;
    let Some(target) = cx.undecided_utf8_target(prefer_utf_8)? else { return Ok(None) };
    if cx.quittable(|cx| cx.file_piece_valid_utf8(bytes, forbid))? != Some(true) {
        return Ok(None);
    }
    let target_spec = cx.coding_spec(target)?;
    let target_eols = cx.vector_get(target_spec, checked_fixnum(2)?)?;
    let final_coding = if cx.kind(target_eols) != crate::prim::leaf::Kind::Vector {
        target
    } else if cx.kind(eols) != crate::prim::leaf::Kind::Vector {
        let idx = ["unix", "dos", "mac"].iter().position(|e| eols == cx.intern(e)).unwrap_or(0);
        cx.vector_get(target_eols, checked_fixnum(idx)?)?
    } else if !inhibit_eol && has_lf {
        cx.vector_get(target_eols, checked_fixnum(0)?)?
    } else {
        target
    };
    Ok(Some((StreamKind::Utf8, final_coding)))
}

fn stream_plan(cx: &mut Leaf<'_>, bytes: Value, coding: Value) -> std::result::Result<Option<(StreamKind, Value)>, Fault> {
    if bytes == Value::NIL || !cx.is_file_chunks(bytes) {
        return Ok(None);
    }
    let (spec, attrs) = super::fileio::input_coding(cx, coding)?;
    if cx.vector_get(attrs, checked_fixnum(7)?)? != Value::NIL
        || cx.vector_get(attrs, checked_fixnum(10)?)? != Value::NIL
        || cx.vector_get(attrs, checked_fixnum(24)?)? != Value::NIL
    {
        return Ok(None);
    }
    let eols = cx.vector_get(spec, checked_fixnum(2)?)?;
    let inhibit_eol = cx.variable_or_nil("inhibit-eol-conversion")? != Value::NIL;
    let kind = cx.vector_get(attrs, checked_fixnum(3)?)?;
    if kind == cx.intern("undecided") {
        return stream_plan_undecided(cx, bytes, coding, attrs, eols, inhibit_eol);
    }
    let stream_kind = if kind == cx.intern("raw-text") {
        StreamKind::Raw
    } else if kind == cx.intern("utf-8") {
        StreamKind::Utf8
    } else {
        return Ok(None);
    };
    if inhibit_eol || eols == cx.intern("unix") {
        return Ok(Some((stream_kind, coding)));
    }
    if cx.kind(eols) == crate::prim::leaf::Kind::Vector {
        let Some((is_ascii, has_lf)) = cx.file_piece_summary(bytes) else { return Ok(None) };
        if is_ascii && cx.variable_or_nil("disable-ascii-optimization")? != Value::NIL {
            return Ok(None);
        }
        if cx.quittable(|cx| cx.file_piece_without_special(bytes, SPECIAL_CR))? != Some(true) {
            return Ok(None);
        }
        let final_coding = if has_lf { cx.vector_get(eols, checked_fixnum(0)?)? } else { coding };
        return Ok(Some((stream_kind, final_coding)));
    }
    Ok(None)
}

/// PIECE as a buffer of mode MULTIBYTE takes it, sharing its chunks. None
/// leaves the extended UTF-8 that only the ordinary decoder reads.
fn piece_for(kind: StreamKind, piece: &BytePiece, multibyte: bool) -> Option<Piece> {
    if !multibyte {
        return Some(piece.clone().into());
    }
    let text = match kind {
        StreamKind::Raw => piece.clone().into_raw_text(),
        StreamKind::Utf8 => piece.clone().decode_utf8_mixed(),
    };
    let extended = matches!(kind, StreamKind::Utf8) && text.has_extended_utf8_raw();
    (!extended).then(|| text.into())
}

/// Stream file chunks directly into the current buffer's `romacs-store`
/// without flattening when the decided coding is identity or valid UTF-8.
pub(super) fn try_stream_insert(
    cx: &mut Leaf<'_>,
    bytes: &mut Value,
    coding: &mut Value,
    count: i64,
    switch_unibyte: bool,
) -> std::result::Result<Option<usize>, Fault> {
    if count == 0 {
        return Ok(None);
    }
    let Some((kind, final_coding)) = stream_plan(cx, *bytes, *coding)? else { return Ok(None) };
    let Some(piece) = cx.take_file_chunks(*bytes) else { return Ok(None) };
    let target_multibyte = !cx.buffer_shape()?.unibyte && !switch_unibyte;
    let Some(ready) = piece_for(kind, &piece, target_multibyte) else {
        *bytes = cx.make_file_chunks(piece);
        return Ok(None);
    };
    drop(piece);
    if switch_unibyte {
        cx.fileio_commit_unibyte()?;
    }
    let inserted = cx.insert_piece_before_point(ready)?;
    *coding = final_coding;
    *bytes = Value::NIL;
    Ok(Some(inserted))
}

/// BYTES as the text of a multibyte buffer, and the coding system that
/// decoded them, when they are that text already: ASCII, or valid UTF-8
/// whose line ends stay. None leaves BYTES to the ordinary decoder.
pub(super) fn text_as_read(cx: &mut Leaf<'_>, bytes: Value, coding: Value) -> std::result::Result<Option<(Vec<u8>, Value)>, Fault> {
    let Some((kind, coding)) = stream_plan(cx, bytes, coding)? else { return Ok(None) };
    let same = match kind {
        StreamKind::Raw => cx.file_piece_summary(bytes).is_some_and(|(ascii, _)| ascii),
        StreamKind::Utf8 => cx.quittable(|cx| cx.file_piece_valid_utf8(bytes, 0))? == Some(true),
    };
    if !same { return Ok(None); }
    Ok(cx.take_file_chunks(bytes).map(|piece| (piece.to_raw_vec(), coding)))
}

#[cfg(test)]
mod tests {
    fn streaming_vm() -> crate::Vm {
        let mut vm = crate::Vm::new();
        vm.install_lisp_prelude().unwrap();
        vm.eval_source_raw(
            "(progn
               (define-coding-system-internal 'raw-text ?t 'raw-text nil t nil nil nil nil 0 nil nil nil)
               (define-coding-system-internal 'no-conversion ?= 'raw-text nil t nil nil nil nil 0 t nil 'unix)
               (define-coding-system-internal 'utf-8 ?U 'utf-8 nil t nil nil nil nil 0 nil nil nil nil)
               (define-coding-system-internal 'utf-8-with-signature ?U 'utf-8 nil t nil nil nil nil 0 nil nil nil t)
               (set-coding-system-priority 'utf-8 'raw-text)
               (defun format-decode (_format length &optional _visit) length))",
        )
        .unwrap();
        vm
    }

    #[test]
    fn stream_plan_keeps_literal_controls_across_chunks() {
        use super::StreamKind;
        let mut vm = streaming_vm();
        let mut cx = super::Leaf::new(&mut vm);
        let coding = cx.intern("undecided");
        let ascii = cx.intern("undecided-unix");
        let utf8 = cx.intern("utf-8-unix");
        let mut plan = |prefix: &[u8], last, tail: &[u8]| {
            let mut first = vec![b'a'; 32 * 1024];
            first[..prefix.len()].copy_from_slice(prefix);
            first[32 * 1024 - 1] = last;
            let piece = romacs_store::BytePiece::from_raw_chunks([first, tail.to_vec()]);
            let bytes = cx.make_file_chunks(piece);
            let Ok(result) = super::stream_plan(&mut cx, bytes, coding) else { panic!("stream planning failed") };
            result
        };
        assert!(matches!(plan(b"", 0x1b, b"(B\x0e\x0f\n"), Some((StreamKind::Raw, name)) if name == ascii));
        assert!(matches!(plan(b"\x1b(B", 0xc3, b"\xa9\x0e\x0f\n"), Some((StreamKind::Utf8, name)) if name == utf8));
        for tail in [b"(B\r\n", b"(B\0\n"] {
            assert!(plan(b"", 0x1b, tail).is_none());
        }
        for tail in [b"\xa9\r\n", b"\xa9\0\n"] {
            assert!(plan(b"\x1b(B", 0xc3, tail).is_none());
        }
        assert!(plan(b"\xef\xbb\xbf", 0x1b, b"(B\n").is_none());
    }

    #[test]
    fn streaming_write_region_and_undecided_round_trip_multi_chunk() {
        let dir = std::env::temp_dir().join(format!("romacs-stream-rw-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let src = dir.join("src.txt");
        let out_unix = dir.join("out-unix.txt");
        let out_dos = dir.join("out-dos.txt");
        let out_bom = dir.join("out-bom.txt");
        let out_raw = dir.join("out-raw.bin");

        // > 96 KiB UTF-8 file spanning 3+ chunks with split multi-byte chars.
        let mut payload = vec![b'a'; 32 * 1024 - 1];
        payload.extend_from_slice("é\n\x1b$B$\"\x1b(B".as_bytes());
        payload.resize(64 * 1024 - 1, b'b');
        payload.extend_from_slice("日\n".as_bytes());
        payload.resize(96 * 1024 - 2, b'c');
        payload.extend_from_slice("😀\n".as_bytes());
        std::fs::write(&src, &payload).unwrap();

        let mut vm = streaming_vm();
        let form = format!(
            "(with-temp-buffer
               (insert-file-contents {src:?} t)
               (let ((read-cs last-coding-system-used))
                 (let ((coding-system-for-write 'utf-8-unix))
                   (write-region nil nil {out_unix:?} nil 'silent))
                 (let ((coding-system-for-write 'utf-8-dos))
                   (write-region nil nil {out_dos:?} nil 'silent))
                 (let ((coding-system-for-write 'utf-8-with-signature-unix))
                   (write-region nil nil {out_bom:?} nil 'silent))
                 (with-temp-buffer
                   (set-buffer-multibyte nil)
                   (let ((coding-system-for-read 'no-conversion))
                     (insert-file-contents {src:?}))
                   (let ((coding-system-for-write 'no-conversion))
                     (write-region nil nil {out_raw:?} nil 'silent)))
                 (list read-cs (buffer-size))))"
        );
        let res = vm.eval_source_raw(&form).unwrap();
        assert_eq!(vm.display(res).unwrap(), "(utf-8-unix 98301)");
        assert_eq!(std::fs::read(&out_unix).unwrap(), payload);
        assert_eq!(std::fs::read(&out_raw).unwrap(), payload);
        let mut expected_bom = vec![0xEF, 0xBB, 0xBF];
        expected_bom.extend_from_slice(&payload);
        assert_eq!(std::fs::read(&out_bom).unwrap(), expected_bom);
        let expected_dos: Vec<u8> = payload
            .iter()
            .flat_map(|&b| if b == b'\n' { vec![b'\r', b'\n'] } else { vec![b] })
            .collect();
        assert_eq!(std::fs::read(&out_dos).unwrap(), expected_dos);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
