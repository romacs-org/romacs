# crates/romacs-store

The buffer store: versioned text, markers, properties and overlays as Rust
data, edited by ops.

## Boundary

- No dependency on the VM. A Lisp value is `V: Value`, a counted handle the
  VM roots while a copy lives; `Value` says when the store clones one.
- A Lisp marker or overlay is a handle to an `AnchorId`. The VM keeps the
  handle; the position lives here.
- Readers (snapshots) never mutate a node; a write copies its path.

## Contracts

- Positions are byte offsets into GNU's internal form, below 4 GiB: a longer
  edit is `Error::TooLong`. `Text` converts to characters and lines, O(log n).
- `Buffer::apply` takes one `Op`, bumps the version and returns a
  `Delta` (old range, new length, removed text and runs, changed property
  segments) for the VM's undo and indexes. No op is kept.
- A payload is a `TextPiece` or a `BytePiece`. Bytes become text only by
  `into_raw_text` or `decode_utf8_mixed`. `apply` refuses a non-ASCII payload
  of the other mode with `Error::Mode`. ASCII fits both.
- Indirect buffers share a text. Each buffer's point and narrowing are a plain `Place` the VM keeps; `apply` shifts the
  one it is given, and other buffers' places are parked as anchors.
- Edits and property changes stay inside the place's narrowing (GNU
  signals `args-out-of-range`); markers and overlays may lie outside it.
- Overlays: geometry and typed fields (`evaporate`, `invisible`) a
  snapshot restores, a treap per owner; the VM reads its own plists. A query or edit costs O(owners + (1 + k)
  log o): k found, or moved plus the empty ones where it deletes; an
  empty evaporating overlay goes at once.
- `set-buffer-multibyte`: O(1) keeping bytes, else O(n + m log m).
- Undo and locals stay in the VM.

## Tests

- `cargo test --offline -p romacs-store`: unit tests and editing semantics.

## Traps

- A snapshot shares the anchors' and overlays' chunks under a trie; its first
  edit copies the trie's top (32 pointers) and the paths and chunks it touches.

## Decisions

- One sequencer per buffer and a rope, not a CRDT: Zed's model cost 16x an
  insert. No replicas, ever.
- Text and property runs choose roots by subtree count at each join. Draws
  are local to the editing thread. Reusing an item must not reuse a priority.
  Anchor and overlay trees still derive priorities from their arena slots.
- `insert-and-inherit` is the VM's: GNU reads a category's plist at insert time.
