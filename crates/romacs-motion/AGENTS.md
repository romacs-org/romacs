# crates/romacs-motion

Films, the looping pictures Lisp defines, as pure functions of time.

## Boundary

- No clock reads, GPU, window, evaluator or buffer. Callers pass the time
  since their window's grid began and draw what they are told.

## Contracts

- Nothing is kept for a copy, a mark or a tick. Work is per distinct film
  and cell size, never per copy: `Cast` cannot count copies.
- A kept row holds which cells show which columns, and no time or device
  pixel: it outlives any deadline and may scroll. A frame's `Cast` is made
  as its rows are placed, of the films a pixel of which is drawn.
- `Play::next` is the start of a tick. Wake then, not a refresh later.
- A film never changes. Defined again it is another film, and a scene keeps
  the one it was built with.

## Tests

- `cargo test --profile gate --locked --offline -p romacs-motion`.
