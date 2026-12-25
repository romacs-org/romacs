# crates/romacs-vm
The evaluator, collector and host boundary. See `crates/romacs-vm/README.md`
for the route from source to a running function.

## Boundary
- The display is behind the host traits, `crates/romacs-display-protocol`
  and `crates/romacs-layout-input`. Keep the renderer and layout engine out.
- Put a new primitive in its subject under `crates/romacs-vm/src/prims/`.
  A leaf can allocate. To call Lisp return a continuation with live values
  saved in registers, or put the loop in `lisp/vm/`. Keep object references
  behind the heap boundary in `crates/romacs-vm/src/handle.rs`.

## Contracts
- Put collector classifications directly above their declarations.
  `// GC_CLASS(Class)` covers every Vm field and heap Object variant.
  An entry type exposing a public field needs `// GC_PUBLIC: reason`.
  Fields, enums and aliases enclosing a cell or lock in the VM sources
  need `// CELL(Class)`. Use a class from Behind, Plain for no Lisp value.
  See `crates/romacs-vm-test-build/tests/no_remote_references.rs`.
- A call that can collect or reenter Lisp without taking `brand::Gc` needs
  `// REENTRY(callee, class): reason` directly above the call. Explain how
  live values stay rooted. See `crates/romacs-vm-test-build/tests/reentry_sites.rs`.
- An image, store unit or message holds a function only as address-free IR,
  valid for one build. Lowered or machine code belongs to one process, lives
  in at-rest state and is made again at first use. Never put an address in a
  copied field, even as an integer: `SnapshotSafe` accepts `usize`.
- `Function::key` answers `equal` and never names code: two different bodies
  can share it. A function id means something only in one VM and the images
  copied from it. Key anything derived from code by the body's content and
  the exact executable, and keep it safe to delete.
- The session image crosses builds, so it carries data, never code. A live
  image serves only its own session's workers.

## Tests
- `cargo test --profile gate --locked --offline -p romacs-vm --test all -- FILE::`
  runs one integration file, with `--test gnu` one that boots GNU's Lisp and
  `--test counting` one that counts allocations.
- Check primitive declarations with `primitive_registry` and
  `production_registry`, leaf isolation with `primitive_gc_boundary`,
  compile-fail rooting with `compile_boundaries`, and VM-free source rules
  with `tools/check-source-rules` (in `crates/romacs-vm-test-build`).

## Traps
- A line's direction is its paragraph's, and a paragraph starts at a blank
  line. Text that opens no line right to left answers from what its chunks
  keep. After a line that does (Hebrew, Arabic) each pass still searches back
  for the blank line, up to 7,500 lines (`crates/romacs-core/src/bidi.rs`).
  So does one with right-to-left text anywhere, if the paragraph patterns
  are the user's or a display property replaces text.
