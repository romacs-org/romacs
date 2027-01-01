//! What a grammar's queries were found to be, kept as data.
//!
//! Analysis explores the grammar for tens of millions of instructions and
//! decides a few bytes: one bit per step, the symbols a repetition can
//! start at, or where the query is impossible. Those bytes are a pure
//! function of the grammar and the query's text, so they outlive the
//! process (`query_store`): a query met before is parsed, and its
//! decision looked up.
use super::model::{Error, ErrorKind, Program, Symbol, query_index};
use std::collections::HashMap;
use twox_hash::XxHash3_128;

/// The most decisions kept for a grammar. Its modes make a few hundred. A
/// program making queries afresh is what the bound is for.
const CAPACITY: usize = 4096;
/// A record's head: its body's length and checksum.
const HEAD: usize = 4 + 8;

#[derive(Clone, Debug, PartialEq)]
pub(super) enum Decision {
    Possible { guaranteed: Vec<bool>, repetitions: Vec<Symbol> },
    /// A structure error at this offset of the text.
    Impossible { steps: usize, offset: u32 },
}

impl Decision {
    pub(super) fn possible(program: &Program) -> Self {
        Self::Possible {
            guaranteed: program.steps.iter().map(|step| step.parent_guaranteed).collect(),
            repetitions: program.repetitions.clone(),
        }
    }

    /// Give PROGRAM, whose text this decides, what analysis would.
    pub(super) fn apply(&self, program: &mut Program) -> Result<(), Error> {
        match self {
            Self::Impossible { offset, .. } => Err(Error { offset: *offset as usize, kind: ErrorKind::Structure }),
            Self::Possible { guaranteed, repetitions } => {
                for (step, &bit) in program.steps.iter_mut().zip(guaranteed) {
                    step.parent_guaranteed = bit;
                }
                program.repetitions.clone_from(repetitions);
                Ok(())
            }
        }
    }

    fn steps(&self) -> usize {
        match self {
            Self::Possible { guaranteed, .. } => guaranteed.len(),
            Self::Impossible { steps, .. } => *steps,
        }
    }

    fn encode(&self, key: u128, out: &mut Vec<u8>) {
        let mut body = key.to_le_bytes().to_vec();
        body.extend(query_index(self.steps()).to_le_bytes());
        match self {
            Self::Impossible { offset, .. } => {
                body.push(0);
                body.extend(offset.to_le_bytes());
            }
            Self::Possible { guaranteed, repetitions } => {
                body.push(1);
                body.extend(guaranteed.chunks(8).map(|bits| {
                    bits.iter().enumerate().fold(0, |byte, (at, &bit)| byte | u8::from(bit) << at)
                }));
                body.extend(repetitions.iter().flat_map(|symbol| symbol.to_le_bytes()));
            }
        }
        out.extend(query_index(body.len()).to_le_bytes());
        out.extend(checksum(&body));
        out.extend(body);
    }

    fn decode(mut body: &[u8]) -> Option<(u128, Self)> {
        let key = u128::from_le_bytes(take(&mut body)?);
        let steps = u32::from_le_bytes(take(&mut body)?) as usize;
        let [tag] = take(&mut body)?;
        if tag == 0 {
            let offset = u32::from_le_bytes(take(&mut body)?);
            return Some((key, Self::Impossible { steps, offset }));
        }
        let (bits, symbols) = body.split_at_checked(steps.div_ceil(8))?;
        let guaranteed = (0..steps).map(|step| bits[step / 8] >> (step % 8) & 1 == 1).collect();
        let repetitions = symbols.as_chunks().0.iter().map(|&symbol| Symbol::from_le_bytes(symbol)).collect();
        Some((key, Self::Possible { guaranteed, repetitions }))
    }
}

/// The key of a query's text.
pub(super) fn key(source: &[u8]) -> u128 {
    XxHash3_128::oneshot(source)
}

fn checksum(body: &[u8]) -> [u8; 8] {
    let [low, _] = *XxHash3_128::oneshot(body).to_le_bytes().as_chunks().0 else { unreachable!("sixteen bytes") };
    low
}

fn take<const N: usize>(bytes: &mut &[u8]) -> Option<[u8; N]> {
    let (head, rest) = bytes.split_first_chunk()?;
    *bytes = rest;
    Some(*head)
}

/// The first record of BYTES, which then start after it.
fn record(bytes: &mut &[u8]) -> Option<(u128, Decision)> {
    let length = u32::from_le_bytes(*bytes.first_chunk()?) as usize;
    let body = bytes.get(HEAD..HEAD.checked_add(length)?)?;
    if bytes[4..HEAD] != checksum(body) {
        return None;
    }
    *bytes = &bytes[HEAD + length..];
    Decision::decode(body)
}

/// A grammar's decisions by query text.
#[derive(Default)]
pub(super) struct Decisions {
    known: HashMap<u128, Decision>,
    /// Those made since `take_fresh`, encoded.
    fresh: Vec<u8>,
}

impl Decisions {
    /// The decisions BYTES hold, and whether BYTES can take more: a record
    /// cut short or damaged ends them, and so does the most kept.
    pub(super) fn decode(mut bytes: &[u8]) -> (Self, bool) {
        let known: HashMap<_, _> = std::iter::from_fn(|| record(&mut bytes)).take(CAPACITY).collect();
        let sound = bytes.is_empty() && known.len() < CAPACITY;
        (Self { known, fresh: Vec::new() }, sound)
    }

    /// The decision for the text of KEY, which parsed to STEPS steps.
    pub(super) fn get(&self, key: u128, steps: usize) -> Option<&Decision> {
        self.known.get(&key).filter(|decision| decision.steps() == steps)
    }

    pub(super) fn add(&mut self, key: u128, decision: Decision) {
        if self.known.len() < CAPACITY {
            decision.encode(key, &mut self.fresh);
            self.known.insert(key, decision);
        }
    }

    pub(super) fn take_fresh(&mut self) -> Vec<u8> {
        std::mem::take(&mut self.fresh)
    }

    /// Every decision, encoded.
    #[cfg(feature = "test-hooks")]
    pub(super) fn encode(&self) -> Vec<u8> {
        let mut out = Vec::new();
        for (&key, decision) in &self.known {
            decision.encode(key, &mut out);
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_damaged_record_ends_what_is_read() {
        let mut decisions = Decisions::default();
        let possible = Decision::Possible { guaranteed: [true, false, true].repeat(3), repetitions: vec![7, 300] };
        decisions.add(1, possible.clone());
        let whole = decisions.fresh.len();
        decisions.add(2, Decision::Impossible { steps: 4, offset: 9 });
        let bytes = decisions.take_fresh();
        for cut in whole + 1..bytes.len() {
            let (read, complete) = Decisions::decode(&bytes[..cut]);
            assert!(!complete && read.get(1, 9) == Some(&possible) && read.known.len() == 1, "cut at {cut}");
        }
        for at in 0..bytes.len() {
            let mut damaged = bytes.clone();
            damaged[at] ^= 1;
            assert!(!Decisions::decode(&damaged).1, "a flipped bit at {at}");
        }
        let (read, complete) = Decisions::decode(&bytes);
        assert!(complete && read.known == decisions.known);
        assert_eq!(read.get(1, 8), None, "a program of other steps is not the one decided");
    }
}
