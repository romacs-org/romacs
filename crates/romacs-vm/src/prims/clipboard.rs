use super::Value;

// The text on the desktop's CLIPBOARD, nil for none.  The turn waits up to a
// second for the program that owns it; C-g ends the wait.  Lisp owns kill-ring
// and interprogram policy.
defsubr! { name = "romacs--clipboard-text", gnu = "romacs:clipboard", effect = Global,
fn clipboard_text(cx) -> Next { cx.clipboard_text() }}

// Put the string TEXT on the native clipboard of the display the host is attached to.
// Signals an error with no host attached, or when the host cannot set it; a write that
// timed out signals and may still complete.  Returns nil.
defsubr! { name = "romacs--clipboard-set", gnu = "romacs:clipboard", effect = Global,
fn clipboard_set(cx, text: Value) { cx.clipboard_set(text) }}

// Offered CLIPBOARD MIME type strings on the display the host is attached to.
// Signals an error with no host attached, or when the host cannot probe it.
defsubr! { name = "romacs--clipboard-offers", gnu = "romacs:clipboard", effect = Global,
fn clipboard_offers(cx) { cx.clipboard_offers() }}

// Read raw CLIPBOARD image bytes for MIME as a unibyte string, or nil when absent.
// Signals an error with no host attached, or when the host cannot read it.
defsubr! { name = "romacs--clipboard-image", gnu = "romacs:clipboard", effect = Global,
fn clipboard_image(cx, mime: Value) { cx.clipboard_image(mime) }}
