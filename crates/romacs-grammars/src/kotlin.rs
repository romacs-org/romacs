//! Kotlin's grammar with the scanner of `kotlin/scanner.c`, which ends where
//! the crate's own never returns, and reads string content in strings only,
//! where the crate's reads the rest of the text at each error.
use std::ptr;
use std::sync::Once;
use std::sync::atomic::{AtomicPtr, Ordering};
use tree_sitter_language::LanguageFn;
// Its tables, which `kotlin/language.c` copies.
use tree_sitter_kotlin_ng as _;

// SAFETY: `kotlin/language.c` defines it with this signature.
// UNSAFE(a grammar is a C table)
unsafe extern "C" {
    fn romacs_kotlin_language() -> *const ();
}

/// The grammar, made at the first call.
extern "C" fn language() -> *const () {
    static MADE: Once = Once::new();
    static GRAMMAR: AtomicPtr<()> = AtomicPtr::new(ptr::null_mut());
    MADE.call_once(|| {
        // SAFETY: called once, as it must be: it copies the crate's constant
        // grammar into a static of its own and returns that.
        // UNSAFE(a grammar is a C table)
        let grammar = unsafe { romacs_kotlin_language() };
        GRAMMAR.store(grammar.cast_mut(), Ordering::Release);
    });
    GRAMMAR.load(Ordering::Acquire)
}

// SAFETY: `language` returns a valid grammar that lives as long as the process.
// UNSAFE(the crate takes a grammar's function on trust)
pub(crate) const LANGUAGE: LanguageFn = unsafe { LanguageFn::from_raw(language) };
