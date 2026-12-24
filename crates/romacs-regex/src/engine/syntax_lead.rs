//! The syntax-aware first-character set: candidates for a pattern that can
//! start with a syntax class.
//!
//! GNU's `analyze_first` gives up on a leading `\sC` ("this match depends
//! on text properties"), and `re_search_2` then enters the matcher at every
//! position. Here the caller says how far one table reaches
//! ([`Run`](super::facts::Run)), and over each such stretch a search passes
//! the characters no path can start with.

use super::one_char::{Reader, members};
use super::program::{First, Inst, Program};

/// What a match can start with: one of `bytes`, an ASCII character whose
/// syntax class is in `classes` (bit `1 << class`), or any other character.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct SyntaxLead {
    pub(crate) bytes: u128,
    pub(crate) classes: u16,
}

/// The answers for the ASCII bytes one search has asked about, by table 0.
pub(crate) struct LeadMemo([Option<bool>; 128]);

impl LeadMemo {
    pub(crate) fn new() -> Self {
        Self([None; 128])
    }
}

impl SyntaxLead {
    /// The set of PROGRAM, when a syntax class is part of it and it is not
    /// everything. The first-byte scan serves a program without one.
    ///
    /// Every zero-width test is taken as holding and every branch both ways.
    pub(crate) fn of(program: &Program) -> Option<Self> {
        if !program.reads_lookup || program.nullable || program.first[0] != First::ALL { return None; }
        let mut lead = Self::default();
        let mut seen = vec![false; program.insts.len()];
        let mut left = vec![0];
        while let Some(pc) = left.pop() {
            if std::mem::replace(&mut seen[pc], true) { continue; }
            match program.insts[pc] {
                Inst::Lit { .. } => lead.bytes |= program.first[pc].ascii(),
                Inst::One(class) | Inst::Run { class, .. } => {
                    let (bytes, classes) = program.classes[class as usize].lead()?;
                    lead.bytes |= bytes;
                    lead.classes |= classes;
                    if matches!(program.insts[pc], Inst::Run { min: 0, .. }) { left.push(pc + 1); }
                }
                Inst::Backref(_) | Inst::Match => return None,
                inst => left.extend(inst.successors(pc)),
            }
        }
        (lead.classes != 0 && lead.classes != u16::MAX).then_some(lead)
    }

    /// Whether a match can start with BYTE where TABLE gives its class. A
    /// bracket class may test the characters that fold with it.
    #[inline]
    pub(crate) fn admits(&self, byte: u8, table: u64, memo: &mut LeadMemo, reader: &Reader<'_>) -> bool {
        if byte >= 0x80 { return true; }
        if table != 0 { return self.leads(byte, table, reader); }
        *memo.0[usize::from(byte)].get_or_insert_with(|| self.leads(byte, table, reader))
    }

    #[inline(never)]
    fn leads(&self, byte: u8, table: u64, reader: &Reader<'_>) -> bool {
        let leads = |c| self.classes >> (reader.class_in(table, u32::from(c)) as u16) & 1 != 0;
        self.bytes >> byte & 1 != 0 || if reader.kin.is_none() { leads(byte) } else { reader.kin(byte).is_none_or(|kin| members(kin).any(leads)) }
    }
}
