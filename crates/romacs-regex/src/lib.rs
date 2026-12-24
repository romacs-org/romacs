//! GNU Emacs regular expressions, without an evaluator.
//!
//! The crate compiles a pattern given as internal-representation bytes and
//! runs it over a byte slice of internal-representation text.  Everything it
//! needs to know about its host goes through plain-Rust traits:
//!
//! - [`Tables`]: the class each character has, over which stretch of the text,
//!   and the sets it is in, such as syntax classes and categories;
//! - [`CaseTable`]: a case-canon table, wrapped in a [`CaseTranslation`];
//! - [`EmacsText`]: a pattern's bytes and multibyteness.
//!
//! A search and a compilation take the host's probe for `C-g`, a plain `fn`.
//!
//! No Lisp value crosses these traits, so nothing the engine retains can be a
//! stale handle into a moving heap.
//!
//! ## Bounds
//!
//! GNU's backtracker is exponential on patterns that can match the same text
//! many ways (`\(a*\)*`), and trying candidates one by one makes a failing
//! scan quadratic even when each attempt is linear. This one tries matches in
//! the same order, and follows all of them at once when a search has done
//! more work than an ordinary one. Only a pattern with a back reference or one
//! too large may end in [`Stop::GaveUp`]. Memory is limited, and a search can
//! be interrupted throughout. The differences from GNU are in
//! `ledger/divergences` (RX1 and RX2).
//!
//! ## The API is the seam
//!
//! Compile ([`regex_compile_lisp_with_translation`] and friends) to an opaque
//! [`CompiledPattern`], then ask a [`Search`] for a match at a position or the
//! first in a direction, as [`MatchRegisters`] (per-group byte spans).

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
mod standard;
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
pub use engine::run::Stop;
pub use engine::search::{Answer, Found, Search, Window};
// Host boundary: what a text's characters are, and case.
pub use engine::class::{char_class_bit, char_in_classes};
pub use engine::facts::{Facts, Quit, Run, Tables};
pub use standard::default_char_has_category;
pub use engine::translate::CaseTranslation;
