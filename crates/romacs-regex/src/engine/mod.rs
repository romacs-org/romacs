//! GNU Emacs regular expressions over one matcher with limits.
//!
//! A pattern compiles ([`regex_compile`](crate::regex_compile)) to a flat
//! program in a [`CompiledPattern`](crate::CompiledPattern). A search
//! ([`Search`](crate::Search)) finds candidate starts, and one matcher runs
//! the program from each, filling [`MatchRegisters`](crate::MatchRegisters).
//!
//! | Module | Contents | GNU regex-emacs.c |
//! |---|---|---|
//! | `parse` | the compiler | `regex_compile`, `at_begline_loc_p`, `handle_interval` |
//! | `charset` | `[...]` | `regex_compile`'s `case '['`, range tables |
//! | `class` | `[[:alpha:]]` classes | `re_wctype_parse`, `re_iswctype` |
//! | `program` | instructions and what is known of each | `analyze_first` |
//! | `one_char` | one-character tests | `execute_charset`, `skip_one_char` |
//! | `subject` | the text, and tests of a position | `AT_WORD_BOUNDARY` |
//! | `run` | the matcher | `re_match_2_internal` |
//! | `run::loops` | loops over one character | `re_match_2_internal`'s `on_failure_jump_smart` |
//! | `gap` | the work between looks for `C-g`, for tests | none |
//! | `run::lockstep` | every path at once, for a search that takes long | none |
//! | `search` | one match, and the search loops | `re_match_2`, `re_search_2` |
//! | `literals`, `required`, `syntax_lead` | what a match must begin with or hold | `re_compile_fastmap` |
//! | `translate` | case folding | `RE_TRANSLATE`, `TRANSLATE` |
//! | `syntax` | the host's syntax and category tables | `SYNTAX`, `CHAR_HAS_CATEGORY` |
//! | `pattern` | the compiled pattern, match registers | `re_pattern_buffer`, `re_registers` |
//!
//! GNU's search.c (the pattern cache, `looking-at`, `string-match`) is the
//! host's: romacs-vm's `regexp.rs`.

mod charset;
pub(crate) mod class;
pub(crate) mod gap;
mod literals;
mod one_char;
pub(crate) mod parse;
pub(crate) mod pattern;
mod program;
mod required;
pub(crate) mod run;
pub(crate) mod search;
pub(crate) mod subject;
pub(crate) mod syntax;
mod syntax_lead;
pub(crate) mod translate;

#[cfg(test)]
#[path = "tests/backward_search_test.rs"]
mod backward_search_tests;
#[cfg(test)]
#[path = "tests/bound_test.rs"]
mod bound_tests;
#[cfg(test)]
#[path = "tests/compile_test.rs"]
mod compile_tests;
#[cfg(test)]
#[cfg(test)]
#[path = "tests/emacs_test.rs"]
mod construct_tests;
#[cfg(test)]
#[path = "tests/gap_test.rs"]
mod gap_tests;
#[cfg(test)]
#[path = "tests/horizon_test.rs"]
mod horizon_tests;
#[cfg(test)]
#[path = "tests/host_boundary_test.rs"]
mod host_boundary_tests;
#[cfg(test)]
#[path = "tests/interval_test.rs"]
mod interval_tests;
#[cfg(test)]
#[path = "tests/loops_test.rs"]
mod loops_tests;
#[cfg(test)]
#[path = "tests/reads_lookup_test.rs"]
mod reads_lookup_tests;
#[cfg(test)]
#[path = "tests/ways_test.rs"]
mod ways_tests;
#[cfg(test)]
#[path = "tests/reference_test.rs"]
mod reference_tests;
#[cfg(test)]
#[path = "tests/required_literals_test.rs"]
mod required_literals_tests;
#[cfg(test)]
#[path = "tests/scan_test.rs"]
mod scan_tests;
#[cfg(test)]
#[path = "tests/start_anchor_test.rs"]
mod start_anchor_tests;
#[cfg(test)]
#[path = "tests/syntax_lead_test.rs"]
mod syntax_lead_tests;
