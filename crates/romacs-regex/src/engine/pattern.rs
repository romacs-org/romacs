//! The compiled pattern, and the registers a match fills.
//!
//! GNU: `struct re_pattern_buffer` and `struct re_registers` in
//! regex-emacs.h.

use super::literals::Literals;
use super::parse::{self, RegexCompileError};
use super::program::{Inst, Program};
use super::required::RequiredByte;
use super::subject::{Assertion, Quit};
use super::translate::CaseTranslation;
use crate::case_table::{EmacsStr, EmacsText};
use crate::emacs_char;
use smallvec::SmallVec;

/// A compiled pattern: the program the matcher runs and what a search
/// derives from it.
///
/// Each evaluator owns its pattern cache: what a search derives on demand
/// is kept in cells, which do not permit concurrent searches.
#[derive(Clone)]
pub struct CompiledPattern {
    pub(crate) program: Program,
    /// Whether the pattern, and the text it searches, are multibyte.
    source: bool,
    target: bool,
    translate: Option<CaseTranslation>,
    pub(crate) literals: Literals,
    pub(crate) required: RequiredByte,
}

/// Compile PATTERN, for the longest match when POSIX, folding case by the
/// standard table when `CASE_FOLD`.
///
/// # Errors
/// GNU's message for an invalid pattern.
pub fn regex_compile(pattern: &str, posix: bool, case_fold: bool) -> Result<CompiledPattern, RegexCompileError> {
    // A Rust string is multibyte text.
    regex_compile_lisp(&EmacsStr::multibyte(pattern.as_bytes()), posix, case_fold)
}

/// [`regex_compile`] of a Lisp string's text.
///
/// # Errors
/// GNU's message for an invalid pattern.
pub fn regex_compile_lisp(pattern: &(impl EmacsText + ?Sized), posix: bool, case_fold: bool) -> Result<CompiledPattern, RegexCompileError> {
    regex_compile_lisp_with_translation(pattern, posix, case_fold.then(CaseTranslation::standard), &|| false)
}

/// [`regex_compile_lisp`] with the host's case translation, if any. It asks
/// QUIT as it goes, which must not run Lisp.
///
/// # Errors
/// GNU's message for an invalid pattern, or a quit.
pub fn regex_compile_lisp_with_translation(
    pattern: &(impl EmacsText + ?Sized),
    posix: bool,
    translate: Option<CaseTranslation>,
    quit: Quit<'_>,
) -> Result<CompiledPattern, RegexCompileError> {
    let multibyte = pattern.is_multibyte();
    let program = parse::compile(pattern.emacs_bytes(), multibyte, posix, translate.as_ref(), quit)?;
    Ok(CompiledPattern {
        program,
        source: multibyte,
        target: multibyte,
        translate,
        literals: Literals::default(),
        required: RequiredByte::default(),
    })
}

impl CompiledPattern {
    #[inline]
    pub(crate) fn multibyte(&self) -> bool {
        self.source
    }

    #[inline]
    pub(crate) fn target_multibyte(&self) -> bool {
        self.target
    }

    /// Whether the text this pattern will be matched against is multibyte.
    /// Compilation takes it to be as the pattern is.
    #[inline]
    pub fn set_target_multibyte(&mut self, multibyte: bool) {
        self.target = multibyte;
    }

    /// The case translation this pattern folds with, or `None` for a
    /// case-sensitive pattern.
    #[inline]
    pub fn translation(&self) -> Option<&CaseTranslation> {
        self.translate.as_ref()
    }

    /// Whether matching may consult the `SyntaxLookup` it is given: for a
    /// syntax class, a word or symbol boundary, a bracket class that reads
    /// the table, or a category. A pattern that does not reads the same
    /// under any table, so a host may pass `DefaultSyntaxLookup` in place of
    /// the one it would otherwise prepare. Conservative: a construct the
    /// compiler then removes (`\w\{0\}`) still counts.
    #[inline]
    pub fn reads_lookup(&self) -> bool {
        self.program.reads_lookup
    }

    /// Whether no match can start before BYTE, or at the end of the text
    /// when `None`.
    #[inline]
    pub fn rejects_first_byte(&self, byte: Option<u8>) -> bool {
        match byte {
            Some(byte) => !self.program.first[0].has(byte),
            None => !self.program.nullable,
        }
    }

    /// Whether no match can hold a newline and none reads anything but the
    /// text's characters: no syntax or category, no point (`\=`), no back
    /// reference. `^`, `$`, `` \` `` and `\'` read only their neighbours
    /// and the text's ends.
    pub fn is_line_local(&self) -> bool {
        let program = &self.program;
        !program.reads_lookup
            && !program.posix
            && program.insts.iter().all(|inst| match *inst {
                Inst::Lit { at, len } => !program.pool[at as usize..(at + len) as usize].contains(&b'\n'),
                Inst::One(class) | Inst::Run { class, .. } => !program.classes[class as usize].first().has(b'\n'),
                Inst::Assert(Assertion::Point) | Inst::Backref(_) => false,
                _ => true,
            })
    }

    /// A tighter lower byte bound for a backward search from ORIGIN to
    /// LIMIT of a pattern that must end at POINT, where the search starts:
    /// how far back its longest match can begin. A first loop over one
    /// character does not count past its minimum, since a match that begins
    /// after the iterations beyond it is further right.
    pub fn backward_point_limit(&self, origin: usize, limit: usize, point: usize) -> Option<usize> {
        if origin != point { return None; }
        let width = if self.target { emacs_char::MAX_MULTIBYTE_LENGTH } else { 1 };
        let bytes = self.program.longest_to_point()? * width;
        (bytes < origin.checked_sub(limit)?).then(|| point - bytes)
    }
}

impl Program {
    /// The characters of the longest match of a program without loops,
    /// but for a first one, that always ends in `\=`.
    fn longest_to_point(&self) -> Option<usize> {
        const CAP: usize = 512;
        let [insts @ .., Inst::Assert(Assertion::Point), Inst::Match, Inst::Fail] = &self.insts[..] else { return None };
        let first = insts.iter().position(|inst| !matches!(inst, Inst::Save(_)));
        let mut total = 0;
        for (pc, inst) in insts.iter().enumerate() {
            // Nothing goes back, and nothing passes the final test.
            if inst.successors(pc).any(|next| next <= pc || next > insts.len()) { return None; }
            total += match *inst {
                Inst::Lit { len, .. } => len as usize,
                Inst::One(_) => 1,
                Inst::Run { min, max: 0, .. } if first == Some(pc) => usize::from(min),
                Inst::Run { max: 0, .. } | Inst::Backref(_) => return None,
                Inst::Run { max, .. } => usize::from(max),
                _ => 0,
            };
            if total > CAP { return None; }
        }
        Some(total)
    }
}

/// Match result — stores group start/end positions.
///
/// Mirrors GNU's `struct re_registers` from regex-emacs.h.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct MatchRegisters {
    /// Start positions for each group (group 0 = full match).
    /// -1 means group did not participate in match.
    /// Inline up to 8 groups: GNU reuses one global `search_regs`, so a heap
    /// Vec pair per match would be allocator churn GNU never pays.
    pub start: SmallVec<[i64; 8]>,

    /// End positions for each group.
    pub end: SmallVec<[i64; 8]>,
}

/// GNU stores signed offsets so -1 can denote a missing capture. Slice
/// positions fit in isize and thus in i64 on every supported target.
#[inline]
pub(crate) fn register_position(position: usize) -> i64 {
    i64::try_from(position).expect("a text slice is at most isize::MAX bytes")
}

impl MatchRegisters {
    #[must_use]
    pub fn new(num_groups: usize) -> Self {
        Self {
            start: SmallVec::from_elem(-1, num_groups),
            end: SmallVec::from_elem(-1, num_groups),
        }
    }

    #[must_use]
    pub fn num_regs(&self) -> usize {
        self.start.len()
    }
}
