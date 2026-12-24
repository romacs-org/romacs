//! The literals every match of a pattern begins with, and the scans that
//! find them. Only a case-sensitive pattern has them: folded ones cost more
//! to find than they saved on real files.

use super::pattern::CompiledPattern;
use super::program::{Inst, Program};
use memchr::memmem::FinderRev;
use regex_automata::util::prefilter::Prefilter;
use regex_automata::{MatchKind, Span};
use std::cell::OnceCell;

/// Bytes a search must have ahead before it derives a pattern's literals.
pub(crate) const LITERAL_SCAN_SPAN: usize = 256;
const MAX_LITERALS: usize = 128;
/// A longer literal is cut: its start is still required.
const MAX_LITERAL_LEN: usize = 64;
/// Instructions visited to find them, paths counted apart.
const MAX_VISITS: usize = 16_384;

/// A pattern's literal scans, each made by the first search that wants it.
#[derive(Clone, Default)]
pub(crate) struct Literals {
    forward: OnceCell<Option<LiteralScan>>,
    backward: OnceCell<Option<FinderRev<'static>>>,
}

#[derive(Clone)]
pub(crate) struct LiteralScan {
    prefilter: Prefilter,
    ascii: bool,
    /// Bytes in the longest literal, two at least.
    pub(crate) longest: usize,
}

impl Literals {
    /// The forward scan, made now if BUILD.
    #[inline]
    pub(crate) fn forward(&self, pattern: &CompiledPattern, build: bool) -> Option<&LiteralScan> {
        let scan = if build { self.forward.get_or_init(|| LiteralScan::of(pattern)) } else { self.forward.get()? };
        scan.as_ref().filter(|scan| scan.ascii || pattern.multibyte() == pattern.target_multibyte())
    }

    /// The backward scan, for a pattern with one literal.
    #[inline]
    pub(crate) fn backward(&self, pattern: &CompiledPattern) -> Option<&FinderRev<'static>> {
        let finder = self.backward.get_or_init(|| match prefixes(pattern)?.as_slice() {
            [literal] if literal.len() >= 2 => Some(FinderRev::new(literal).into_owned()),
            _ => None,
        });
        finder.as_ref().filter(|finder| pattern.multibyte() == pattern.target_multibyte() || finder.needle().is_ascii())
    }
}

impl LiteralScan {
    #[cold]
    fn of(pattern: &CompiledPattern) -> Option<Self> {
        let literals = prefixes(pattern)?;
        let longest = literals.iter().map(Vec::len).max()?;
        // The first-byte scan finds single bytes as fast.
        if longest < 2 { return None; }
        let prefilter = Prefilter::new(MatchKind::LeftmostFirst, &literals).filter(Prefilter::is_fast)?;
        Some(Self { prefilter, ascii: literals.iter().all(|literal| literal.is_ascii()), longest })
    }

    /// Where the first literal within WINDOW starts.
    #[inline]
    pub(crate) fn find(&self, text: &[u8], window: Span) -> Option<usize> {
        self.prefilter.find(text, window).map(|hit| hit.start)
    }
}

/// The literals one of which starts every match of PATTERN, sorted.
fn prefixes(pattern: &CompiledPattern) -> Option<Vec<Vec<u8>>> {
    if pattern.translation().is_some() { return None; }
    let mut found = prefixes_of(&pattern.program)?;
    found.sort_unstable();
    found.dedup();
    Some(found)
}

/// Follow every path from the start for as long as it is literal. `None` if
/// one can begin otherwise, or there are too many.
fn prefixes_of(program: &Program) -> Option<Vec<Vec<u8>>> {
    let mut found = Vec::new();
    let mut left = vec![(0, Vec::new())];
    for _ in 0..MAX_VISITS {
        let Some((pc, mut prefix)) = left.pop() else { return Some(found) };
        let next = match program.insts[pc] {
            Inst::Lit { at, len } => {
                let len = (len as usize).min(MAX_LITERAL_LEN);
                prefix.extend_from_slice(&program.pool[at as usize..at as usize + len]);
                [Some(pc + 1), None]
            }
            Inst::Run { class, min: 1.., .. } => {
                let only = program.classes[class as usize].only().and_then(|c| u8::try_from(c).ok());
                prefix.extend(only.filter(u8::is_ascii));
                [None, None]
            }
            Inst::Assert(_) | Inst::Save(_) | Inst::Open(_) | Inst::Clear(_) | Inst::Zero(_) | Inst::Inc { .. } => [Some(pc + 1), None],
            Inst::Split { first: a, second: b } => [Some(a as usize), Some(b as usize)],
            Inst::Check { exit, .. } => [Some(pc + 1), Some(exit as usize)],
            // The count is zero on the way in.
            Inst::Need { body, .. } => [Some(body as usize), None],
            _ => [None, None],
        };
        // A path ends where it would go back.
        let ends = prefix.len() >= MAX_LITERAL_LEN || next == [None, None] || next.iter().flatten().any(|&next| next <= pc);
        if ends {
            if prefix.is_empty() || found.len() == MAX_LITERALS { return None; }
            prefix.truncate(MAX_LITERAL_LEN);
            found.push(prefix);
        } else {
            left.extend(next.into_iter().flatten().map(|next| (next, prefix.clone())));
        }
    }
    None
}
