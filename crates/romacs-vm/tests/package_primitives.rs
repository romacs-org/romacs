//! A base64 region coder bundled packages reach.
use romacs_vm::Vm;
include!("support/eval.rs");

/// The octets GNU decodes into a multibyte buffer go in as raw-byte
/// characters (VM2-RAWTEXT1). Pinned GNU: (2 "x\377\357" 2 t).
#[test]
fn base64_decode_region_puts_raw_bytes_in_a_multibyte_buffer() {
    let source = "(prin1-to-string (with-temp-buffer (insert \"x_-8\") (goto-char 2) (list (condition-case e (base64-decode-region 2 5 t) (error e)) (buffer-string) (point) buffer-undo-list)))";
    let actual = eval_display(&mut Vm::new(), source).unwrap();
    let printed: String = serde_json::from_str(&actual).unwrap();
    assert_eq!(printed, "(2 \"x\\377\\357\" 2 t)");
}
