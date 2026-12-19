//! GNU fileio.c auto-saving and the process-stream DEFUNs. `do-auto-save`
//! is a subr whose loop is the Lisp half (lisp/vm/auto-save.el), over
//! native mode lookup and per-buffer modification state.
use super::{Fault, Leaf, Next, Step, Value};

/// A parked turn takes its dynamic binding with it. A synchronous
/// callback in a different buffer must use ordinary write settings too.
pub(super) fn auto_saving(cx: &mut Leaf<'_>) -> std::result::Result<Option<u32>, Fault> {
    let write = cx.variable_or_nil("romacs--auto-save-write")?;
    let Some((source, modes)) = cx.pair(write) else { return Ok(None) };
    if source != cx.current_buffer()? { return Ok(None); }
    Ok(modes.integer_value().and_then(|bits| u32::try_from(bits).ok()))
}

defsubr! { name = "do-auto-save", gnu = "fileio.c:6315", effect = Global,
fn do_auto_save(cx; optional no_message: Value, current_only: Value) -> Next {
    // The loop runs `auto-save-hook' as keyboard.c safe_run_hooks does,
    // which the command loop's Lisp half defines.
    let args = vec![no_message, current_only];
    if !super::keyboard::is_installed(cx)? { return super::keyboard::install(cx, keyboard_installed, args); }
    keyboard_installed(cx, Value::NIL, &args)
}}

fn keyboard_installed(cx: &mut Leaf<'_>, _: Value, saved: &[Value]) -> Next {
    const HELPER: &str = "romacs--do-auto-save";
    let helper = cx.intern(HELPER);
    if cx.symbol_function(helper)? != Value::NIL {
        return Ok(Step::Call { f: helper, args: saved.to_vec(), then: super::RETURNED, saved: vec![] });
    }
    let form = super::lisp_half(cx, "vm/auto-save.el")?;
    Ok(Step::Call {
        f: cx.intern("eval"), args: vec![form, Value::TRUE], saved: saved.to_vec(),
        then: |cx, _, args| Ok(Step::Call { f: cx.intern(HELPER), args: args.to_vec(), then: super::RETURNED, saved: vec![] }),
    })
}

// fileio.c auto_save_1: the visited file's mode, writable by its owner,
// or 0666 when unavailable.
defsubr! { name = "romacs--auto-save-modes", gnu = "fileio.c:6249", effect = Global,
fn auto_save_modes(cx) -> Next {
    let filename = cx.variable_or_nil("buffer-file-name")?;
    if !matches!(cx.kind(filename), crate::prim::leaf::Kind::String | crate::prim::leaf::Kind::Bytes) {
        return Ok(Step::Done(Value::expect_fixnum(0o666)));
    }
    match crate::host::metadata(cx.string_text(filename)?) {
        Ok(meta) => {
            use std::os::unix::fs::MetadataExt;
            Ok(Step::Done(Value::expect_fixnum((meta.mode() | 0o600) & 0o777)))
        }
        // Remote files don't cooperate with fstatat: ask `file-modes'.
        Err(_) => Ok(Step::Call {
            f: cx.intern("file-modes"), args: vec![filename, Value::NIL], saved: vec![],
            then: |_, modes, _| {
                let bits = modes.integer_value().map_or(0o666, |m| (m | 0o600) & 0o777);
                Ok(Step::Done(Value::expect_fixnum(bits)))
            },
        }),
    }
}}

// Internal: the current buffer's `auto_save_failure_time', set to TIME when
// one is given.
defsubr! { name = "romacs--auto-save-failure-time", gnu = "fileio.c:6489", effect = Global,
fn auto_save_failure_time(cx; optional time: Value) {
    let set = match time { Value::NIL => None, t => Some(t.integer_value().ok_or_else(|| Fault::Wrong("fixnump", t))?) };
    let failure = cx.update_modification(|m| { if let Some(t) = set { m.auto_save_failure = t; } m.auto_save_failure })?;
    Value::integer(failure).map_err(Fault::Error)
}}

// Internal: the list file do-auto-save writes with stdio, TEXT's bytes in
// FILE, created or truncated as fopen "w" does; a file that cannot be
// opened is not written.
defsubr! { name = "romacs--write-auto-save-list", gnu = "fileio.c:6378", effect = Global,
fn write_auto_save_list(cx, file: Value, text: Value) {
    use std::io::Write;
    let path = cx.string_text(file)?;
    let bytes = cx.string_view(text)?.bytes().to_vec();
    let mut options = crate::host::OpenOptions::new();
    options.write(true).create(true).truncate(true);
    if let Ok(mut out) = crate::host::open_output(&path, &options) {
        // HOST(escape): writes the auto-save file
        let _ = out.write_all(&bytes);
        let _ = Leaf::fileio_close_output(out);
    }
    Ok(Value::NIL)
}}

// Internal: the loop's `BUF_AUTOSAVE_MODIFF (b) = BUF_MODIFF (b)' for the
// current buffer, leaving its saved state and failure time alone.
defsubr! { name = "romacs--auto-saved-tick", gnu = "fileio.c:6480", effect = Global,
fn auto_saved_tick(cx) {
    cx.update_modification(|m| m.autosave_modiff = m.modiff)?;
    Ok(Value::NIL)
}}

defsubr! { name = "set-buffer-auto-saved", gnu = "fileio.c:6518", effect = Global,
fn set_buffer_auto_saved(cx) {
    cx.update_modification(|m| { m.autosave_modiff = m.modiff; m.auto_save_failure = 0; })?;
    let size = cx.buffer_shape()?.z - 1;
    cx.bset("buffer-saved-size", Value::integer(size).map_err(Fault::Error)?)?;
    Ok(Value::NIL)
}}

defsubr! { name = "clear-buffer-auto-save-failure", gnu = "fileio.c:6532", effect = Global,
fn clear_buffer_auto_save_failure(cx) {
    cx.update_modification(|m| m.auto_save_failure = 0)?;
    Ok(Value::NIL)
}}

defsubr! { name = "unix-sync", gnu = "fileio.c:3783", effect = Global,
fn unix_sync(cx) {
    crate::host::sync_all().map_err(|e| Fault::Error(e.to_string()))?;
    Ok(Value::NIL)
}}

/// `file_for_stream`: the standard stream STREAM names, as its descriptor.
fn standard_stream(cx: &mut Leaf<'_>, stream: Value) -> std::result::Result<i32, Fault> {
    if cx.kind(stream) != crate::prim::leaf::Kind::Symbol { return Err(Fault::Wrong("symbolp", stream)); }
    match cx.symbol_name(stream)?.as_str() {
        "stdin" => Ok(0),
        "stdout" => Ok(1),
        "stderr" => Ok(2),
        _ => {
            let message = cx.string("unsupported stream");
            let data = cx.cons(stream, Value::NIL);
            Err(Fault::Signal(cx.intern("error"), cx.cons(message, data)))
        }
    }
}

fn flush(fd: i32) {
    use std::io::Write;
    // HOST(escape): stdout and stderr are sends another process reads
    let _ = match fd { 1 => std::io::stdout().flush(), 2 => std::io::stderr().flush(), _ => Ok(()) };
}

// On POSIX systems a stream is always binary: flush it and answer t.
defsubr! { name = "set-binary-mode", gnu = "fileio.c:6588", effect = Global,
fn set_binary_mode(cx, stream: Value, mode: Value) {
    let _ = mode;
    flush(standard_stream(cx, stream)?);
    Ok(Value::TRUE)
}}

defsubr! { name = "file--close-stream", gnu = "fileio.c:6620", effect = Global,
fn file_close_stream(cx, stream: Value) {
    let fd = standard_stream(cx, stream)?;
    flush(fd);
    if crate::host::close_standard_stream(fd).is_ok() && fd == libc::STDIN_FILENO {
        cx.vm_mut().batch_stdin_closed();
    }
    Ok(Value::NIL)
}}
