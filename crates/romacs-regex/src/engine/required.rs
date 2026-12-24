//! One ASCII byte every match of a pattern consumes, so that a short search
//! whose text lacks it fails at once. The host matches every file name
//! against its handler and `auto-mode-alist` patterns, and most of those need
//! a byte the name has not. Only the rarest is tested ([`RARITY`]): one
//! missing byte suffices, and a test that does not reject is pure cost.

use super::literals::LITERAL_SCAN_SPAN;
use super::pattern::CompiledPattern;
use super::program::{Inst, Program};
use std::cell::Cell;

/// The bytes to choose from, rarest first in file names and text:
/// punctuation, digits, then letters from the least frequent in English.
/// `.` and `/` are missing on purpose: nearly every file name holds both.
const RARITY: &[u8] = b":~#@!$%^&*+=|;,<>?'`\\\"[]{}()0123456789qjzxkvbpgwyfmculdrhsnioate";

/// Literal bytes a pattern may have for the search over them to be worth it.
const MAX_POOL: usize = 1 << 16;

/// How far a pattern's required byte is known.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) enum Required {
    #[default]
    Unseen,
    /// The second short search derives the byte, so a pattern searched once
    /// pays nothing for it.
    SeenOnce,
    /// No byte is required, or the pattern folds case.
    Absent,
    Byte(u8),
}

#[derive(Clone, Debug, Default)]
pub(crate) struct RequiredByte(Cell<Required>);

impl RequiredByte {
    /// Whether a search should ask [`rejects`]: one load, false for good
    /// once the pattern has nothing to test.
    #[inline]
    pub(crate) fn may_reject(&self) -> bool {
        self.0.get() != Required::Absent
    }

    #[cfg(test)]
    pub(crate) fn state(&self) -> Required {
        self.0.get()
    }
}

/// Whether a search with its lowest start at LOWEST and its matches ending
/// by STOP surely fails, for want of the byte.
#[inline(never)]
pub(crate) fn rejects(pattern: &CompiledPattern, text: &[u8], lowest: usize, stop: usize) -> bool {
    let state = &pattern.required.0;
    if pattern.translation().is_some() || pattern.program.nullable {
        state.set(Required::Absent);
        return false;
    }
    if lowest >= stop || stop - lowest >= LITERAL_SCAN_SPAN { return false; }
    let known = match state.get() {
        Required::Unseen => Required::SeenOnce,
        Required::SeenOnce => derive(&pattern.program).map_or(Required::Absent, Required::Byte),
        known => known,
    };
    state.set(known);
    matches!(known, Required::Byte(byte) if !text[lowest..stop].contains(&byte))
}

/// The rarest byte every match of a case-sensitive program consumes.
pub(crate) fn derive(program: &Program) -> Option<u8> {
    if program.pool.len() > MAX_POOL { return None; }
    let held = |byte: u8| program.insts.iter().any(|inst| consumes(program, inst, byte));
    RARITY.iter().copied().find(|&byte| held(byte) && !matches_without(program, byte))
}

/// Whether passing INST surely consumes BYTE. An ASCII byte in a literal is
/// that character in either representation.
fn consumes(program: &Program, inst: &Inst, byte: u8) -> bool {
    match *inst {
        Inst::Lit { at, len } => program.pool[at as usize..(at + len) as usize].contains(&byte),
        Inst::One(class) | Inst::Run { class, min: 1.., .. } => program.classes[class as usize].only() == Some(u32::from(byte)),
        _ => false,
    }
}

/// Whether some path reaches a match without consuming BYTE, every branch
/// taken both ways and every count ignored.
fn matches_without(program: &Program, byte: u8) -> bool {
    let mut seen = vec![false; program.insts.len()];
    let mut left = vec![0];
    while let Some(pc) = left.pop() {
        let inst = &program.insts[pc];
        if std::mem::replace(&mut seen[pc], true) || consumes(program, inst, byte) { continue; }
        if *inst == Inst::Match { return true; }
        left.extend(inst.successors(pc));
    }
    false
}
