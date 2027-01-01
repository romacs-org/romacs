//! How the engine calls each legacy primitive, decided once per primitive
//! instead of on every call: its kernel, the adapter its faults go through,
//! and whether a call site may run it with no activation.
//!
//! A call site caches its primitive's descriptor (`threaded::EntryCache`) and
//! stamps it with `Vm::world_version`, which every function-cell write
//! advances (`Vm::define_function`): a cached site calls the kernel without
//! resolving the symbol again, and any `fset`, `defalias`, advice or
//! `fmakunbound` anywhere makes it resolve once more. Other per-slot caches
//! (A3a's `t2_dispatch`) take the same two things: `legacy_call` and the
//! world-version contract.
use crate::{Primitive, Result, Value, Vm};
use std::sync::OnceLock;

/// A legacy primitive's kernel: the VM, the primitive, the first argument's
/// stack index and the argument count.
pub(crate) type Kernel = fn(&mut Vm, Primitive, usize, usize) -> Result<Value>;

/// The channel a primitive's faults take to become Lisp signals.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum Adapter {
    /// The kernel's `Err` text, classified by `Vm::primitive_condition`.
    Plain,
    /// `error`: a typed condition built from its format arguments.
    DisplayError,
    /// `define-error`, `error-message-string`, `get`, `put`.
    Condition,
    /// The hash table primitives: `Vm::hash_call`'s signal.
    Hash,
    /// The search primitives: `Vm::regexp_call`'s escape.
    Regexp,
}

/// No activation on the happy path: the primitive runs no Lisp, reads no
/// stack frame and cannot collect, so nothing can see a missing frame; one
/// is recorded only when it fails (`threaded::cached_primitive`).
pub(crate) const NO_ACTIVATION: u8 = 1;

/// A legacy primitive as the engine calls it.
#[derive(Clone, Copy)]
pub(crate) struct CallDesc {
    pub(crate) kernel: Kernel,
    pub(crate) adapter: Adapter,
    pub(crate) flags: u8,
}

/// P's descriptor.
pub(crate) fn legacy_call(p: Primitive) -> &'static CallDesc {
    static TABLE: OnceLock<Vec<CallDesc>> = OnceLock::new();
    let table = TABLE.get_or_init(|| crate::PRIMITIVES.iter().map(|&(_, p)| describe(p)).collect());
    &table[p as usize]
}

fn describe(p: Primitive) -> CallDesc {
    CallDesc { kernel: p.kernel::<true>(), adapter: adapter(p), flags: flags(p) }
}

fn adapter(p: Primitive) -> Adapter {
    use Primitive::{DefineError, DisplayError, ErrorMessage, Get, Put};
    match p {
        DisplayError => Adapter::DisplayError,
        DefineError | ErrorMessage | Get | Put => Adapter::Condition,
        p if crate::hash::is_hash_primitive(p) => Adapter::Hash,
        p if crate::regexp::is_regexp_primitive(p) => Adapter::Regexp,
        _ => Adapter::Plain,
    }
}

/// Audited: these run no Lisp, read no frame and do not collect. A hash call
/// whose test is a Lisp function changes nothing here: the engine enters its
/// Lisp half in its place (`threaded::enter_hash_half`).
///
/// The matches at one place qualify by what each does while it runs, not by
/// being searches (`regexp::frame_tests` holds them to it):
/// - What they allocate (a condition's data, a pattern compiled, a flat
///   syntax table, the match data) only allocates: a collection waits for the
///   engine's next poll or a Lisp entry, and neither comes before they return.
/// - They leave point alone, so no write claim makes the turn wait.
///   `re-search-forward` and its kin move it, and keep their frame.
/// - A C-g, input or a debug event ends the match, and its escape is raised
///   once the frame is recorded, as an error is.
/// - An inspection reads the call from its site
///   (`Vm::site_leaf_function`), as the matcher cannot record a frame.
fn flags(p: Primitive) -> u8 {
    use Primitive::{Aref, Assq, BufferSubstring, Get, Gethash, HashTableCount, LookingAt, MatchString,
        Puthash, Remhash, StringMatch, SymbolValue};
    match p {
        Gethash | Puthash | Remhash | HashTableCount | SymbolValue | Aref | Assq | Get
        | BufferSubstring | MatchString | LookingAt | StringMatch => NO_ACTIVATION,
        _ => 0,
    }
}
