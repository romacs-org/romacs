//! Text taken out of a unibyte buffer is a unibyte string, its positions
//! bytes, carrying the text's properties (editfns.c `make_buffer_string_both`,
//! `copy_intervals_to_string`), and such a string inserts back with them
//! (insdel.c `insert_from_string_1`, `graft_intervals_into_buffer`), a byte
//! above 127 becoming its raw-byte character in a multibyte buffer.
//! `set-buffer-multibyte` keeps the properties on their text both ways.
//! Against pinned GNU in batch.
use romacs_vm::Vm;
include!("support/eval.rs");

/// The text after a joined character keeps its own properties, where GNU
/// may give it a joined byte's (ledger/divergences/STORE-RECODE-PROPS.md).
#[test]
fn a_joined_bytes_properties_do_not_reach_the_text_after_it() {
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    for (bytes, end) in [("48 49 50 51 52 195 169 120", 7), ("97 195 169 98", 3)] {
        let source = format!("(with-temp-buffer (set-buffer-multibyte nil) (insert (unibyte-string {bytes}))
            (put-text-property 1 {end} 'p 'lead) (put-text-property {end} (1+ {end}) 'p 'continuation) (set-buffer-multibyte t)
            (list (get-text-property 1 'p) (get-text-property (1- {end}) 'p) (get-text-property {end} 'p)))");
        assert_eq!(eval_display(&mut vm, &source).as_deref(), Ok("(lead lead nil)"), "{bytes}");
    }
}
