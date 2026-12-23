//! GNU get-file-buffer is expanded-name equality, NOT inode equality.
use super::{Leaf, Next, Step, Value};
use super::fileio::find_file_name_handler;
use crate::prim::leaf::Kind;
use crate::forwarded::VisitKey;

defsubr! { name = "get-file-buffer", gnu = "buffer.c:493", effect = Global,
fn get_file_buffer(cx, filename: Value) -> Next {
    super::fileio::expanding(cx, filename, file_buffer_expanded, vec![])
}}

fn file_buffer_expanded(cx: &mut Leaf<'_>, expanded: Value, _: &[Value]) -> Next {
    let operation = cx.intern("get-file-buffer");
    let f = find_file_name_handler(cx, expanded, operation)?;
    if f != Value::NIL {
        // GNU ignores any handler result other than a buffer.
        return Ok(Step::Call {
            f, args: vec![operation, expanded], saved: vec![],
            then: |cx, value, _| Ok(Step::Done(match cx.kind(value) {
                Kind::Buffer | Kind::ByteBuffer => value,
                _ => Value::NIL,
            })),
        });
    }
    let path = cx.file_name_bytes(expanded)?;
    cx.file_buffer(&VisitKey::Name(path)).map(Step::Done)
}

// A buffer or nil on an indexed lookup. Return t to retain find-buffer's
// Lisp loop for general values, defaults, void locals and advised readers.
defsubr! { name = "romacs--file-number-buffer", gnu = "buffer.c:541", effect = Reads,
fn file_number_buffer(cx, variable: Value, value: Value) {
    cx.file_number_buffer(variable, value)
}}
