//! GNU Emacs regular expressions, without an evaluator.
//!
//! The crate compiles a pattern given as internal-representation bytes and
//! runs it over a byte slice of internal-representation text.  Everything it
//! needs to know about its host goes through plain-Rust traits:
//!
//! - [`SyntaxLookup`]: syntax classes (per character and, for `syntax-table`
//!   text properties, per position), categories, word boundaries, and the
//!   identities/ticks host caches are keyed by;
//! - [`CaseTable`]: a case-canon table, wrapped in a [`CaseTranslation`];
//! - [`EmacsText`]: a pattern's bytes and multibyteness;
//! - [`host::set_quit_probe`]: the per-thread `C-g` poll.
//!
//! No Lisp value crosses these traits, so nothing the engine retains can be a
//! stale handle into a moving heap.
//!
//! ## Bounds
//!
//! GNU's backtracker is exponential on patterns that can match the same text
//! many ways (`\(a*\)*`), and trying candidates one by one makes a failing
//! scan quadratic even when each attempt is linear.  This one tries matches in
//! the same order, so it gives the same answer, and remembers what has failed
//! once a search has done more work than an ordinary one.  A search without
//! back references then costs at most pattern times text over all its
//! candidates, in either direction.  With one it gives up after a fixed amount
//! of work.  Its stacks and its record have fixed limits.  A search that gives
//! up says why ([`take_matcher_error`]).  The differences from GNU are in
//! `ledger/divergences` (RX1).
//!
//! ## The API is the seam
//!
//! Compile ([`regex_compile_lisp_with_translation`] and friends) to an opaque
//! [`CompiledPattern`], then [`re_search`] / [`re_match`] for
//! [`MatchRegisters`] (per-group byte spans).

// Every unsafe block says why it holds (the unsafe census keeps the count).
#![deny(clippy::undocumented_unsafe_blocks)]
// The API seal, checked by doctests.
#![doc = r#"
## The seal

The compiled-pattern layout is not reachable:

```compile_fail,E0616
let pattern = romacs_regex::regex_compile("a", false, false).unwrap();
let _ = pattern.program;
```
"#]

pub mod case_table;
pub mod emacs_char;
mod engine;
pub mod host;
pub mod syntax_class;
#[cfg(test)]
mod test_utils;

pub use case_table::{CaseTable, EmacsStr, EmacsText, emacs_downcase_compat};
pub use syntax_class::{
    SyntaxClass, standard_syntax_class_for_char, standard_syntax_class_for_code,
};

// Compile.
pub use engine::parse::RegexCompileError;
pub use engine::pattern::{
    CompiledPattern, MatchRegisters, regex_compile, regex_compile_lisp,
    regex_compile_lisp_with_translation,
};
// Match.
pub use engine::run::{matcher_work, take_matcher_error};
pub use engine::search::{
    HorizonMatch, HorizonSearch, re_match, re_match_horizon, re_search, re_search_bounded,
    re_search_horizon,
};
// Host boundary: syntax and case.
pub use engine::class::{char_class_bit, char_in_classes};
pub use engine::syntax::{DefaultSyntaxLookup, SyntaxLookup, default_char_has_category};
pub use engine::translate::CaseTranslation;
