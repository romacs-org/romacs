//! Lisp forms a VM with the prelude must answer as pinned GNU does, one a
//! row: `agree` names every row whose printed answers differ.
#[path = "gnu_batch.rs"]
mod gnu_batch;
include!("eval_printed.rs");

/// Fail with each of ROWS that Romacs, a new VM a row, answers otherwise
/// than pinned GNU, one GNU process answering SHARING rows in turn: 1 for
/// rows whose answer depends on what an earlier one leaves.
pub fn agree(rows: &[impl AsRef<str>], sharing: usize) {
    let programs: Vec<String> = rows.iter().map(|row| format!("(prin1 {})", row.as_ref())).collect();
    let answers = programs.chunks(sharing).flat_map(gnu_batch::outputs);
    let wrong: Vec<String> = rows.iter().zip(answers).filter_map(|(row, gnu)| {
        let row = row.as_ref();
        let mut vm = romacs_vm::Vm::new();
        vm.install_lisp_prelude().unwrap();
        vm.set_collection_floor(1);
        let ours = eval_printed(&mut vm, &format!("(prin1-to-string {row})")).unwrap_or_else(|e| format!("error: {e}"));
        (ours != gnu).then(|| format!("{row}\n  GNU    {gnu}\n  Romacs {ours}"))
    }).collect();
    assert!(wrong.is_empty(), "{}", wrong.join("\n"));
}
