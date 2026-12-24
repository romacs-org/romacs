//! The last short parse's end, kept so that a parse from the same start to
//! a later position goes on from it. `syntax-ppss` parses from one old state
//! to each position asked, and a `syntax-propertize-function` asks at every
//! match: without this each answer reads the same few thousand characters
//! again. The state goes on exactly (`crate::syntax_scan::Continuation`),
//! so an answer is what one parse from the start gives, in every element.
//! A parse long enough for summaries is theirs: they outlive an edit.
use super::{position, resumable, scan, summary, Context, Decline, ParseState, R, Scanner, SyntaxIndex, Text};

/// The shortest parse worth keeping.
pub(super) const LEAST: i64 = 256;

/// The parse from FROM in START, under CONTEXT in a text accessible from
/// BEGV, that was in STATE at TO.
#[derive(Clone, Debug, romacs_snapshot::Snapshot)]
pub(super) struct Kept {
    context: Context,
    begv: i64,
    from: i64,
    start: ParseState,
    to: i64,
    state: ParseState,
}

impl Kept {
    /// Whether it reads the character at offset AT.
    pub(super) fn reads(&self, at: usize) -> bool {
        position(at) < self.to
    }
}

/// Whether a scan can stop at TO and go on exactly, whatever the character
/// there is or becomes: the one before it starts no pair.
fn ends_token<T: Text>(scanner: &Scanner<'_, T>, to: i64) -> bool {
    let before = scanner.text.syntax(scanner.text.pos(to - 1));
    !matches!(before & 0xff, scan::SESCAPE | scan::SCHARQUOTE) && !scan::comstartend_first(before)
}

impl SyntaxIndex {
    /// Whether a parse of CHARS characters, with a depth stop where TARGET
    /// is one, is long enough for the index to answer.
    pub(crate) fn answers(chars: i64, target: i64) -> bool {
        Self::pays(chars) || (target == i64::MIN && chars >= LEAST)
    }

    /// `parse` where summaries pay; a shorter parse by the scanner, going on
    /// from the one kept where that leads to TO, and then kept itself.
    pub(super) fn answer<T: Text>(&mut self, scanner: &mut Scanner<'_, T>, chars: usize, context: Context,
                                  (from, to, target): (i64, i64, i64), state: &mut ParseState) -> R<bool> {
        if target != i64::MIN || Self::pays(to - from) {
            return self.parse(scanner, chars, context, (from, to, target), state);
        }
        let start = state.clone();
        if let Some(kept) = self.leading_to(&context, scanner.begv.char, (from, to), state) {
            *state = kept.state.clone();
            summary::scan(scanner, state, kept.to, to, target)?;
            self.stats.served += 1;
        } else {
            self.stats.declined[Decline::Short as usize] += 1;
            scanner.scan_sexps_forward(state, scanner.text.pos(from), to, target, false, 0)?;
        }
        if resumable(state) && ends_token(scanner, to) {
            self.kept = Some(Box::new(Kept { context, begv: scanner.begv.char, from, start, to, state: state.clone() }));
        }
        Ok(true)
    }

    /// The parse kept, where it is the start of the one from FROM in STATE
    /// to TO.
    fn leading_to(&self, context: &Context, begv: i64, (from, to): (i64, i64), state: &ParseState) -> Option<&Kept> {
        self.kept.as_deref().filter(|kept| {
            kept.from == from && kept.to <= to && kept.begv == begv && kept.context == *context && kept.start == *state
        })
    }

    /// The text or its properties changed from offset START on.
    pub(super) fn drop_kept(&mut self, start: usize) {
        if self.kept.as_ref().is_some_and(|kept| kept.reads(start)) {
            self.kept = None;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::syntax_index::parse_tests::Propertied;
    use crate::syntax_scan::tests::{random_table, random_text, Plain, Rng, ALPHABET};
    use crate::syntax_scan::Options;
    use std::collections::BTreeMap;

    /// Parses from a few starts to rising and falling positions, with
    /// edits and `syntax-table` properties put on either side of where the
    /// last one ended, are one scan's, field for field.
    #[test]
    fn a_parse_going_on_from_the_last_is_one_scan() {
        let mut rng = Rng(0x0dd_ba11_5eed_1234);
        let mut served = 0;
        for case in 0..200 {
            let table = random_table(&mut rng);
            let mut text = random_text(&mut rng, 1200);
            let mut properties: Vec<Option<i32>> = vec![None; text.len()];
            let options = Options { comment_end_can_be_escaped: rng.chance(50), ..Options::default() };
            let context = Context { properties: true, escaped_ends: options.comment_end_can_be_escaped, ..Context::default() };
            let mut index = SyntaxIndex::default();
            let (from, mut to) = (position(rng.below(3)), 300);
            for step in 0..60 {
                let near = (super::super::offset(to) + rng.below(5)).saturating_sub(3).min(text.len() - 1);
                if rng.chance(30) {
                    let syntax = rng.chance(80).then(|| table[usize::from(ALPHABET[rng.below(ALPHABET.len())])]);
                    properties[near] = syntax;
                    index.touch(near, near + 1);
                }
                if rng.chance(10) {
                    let inserted = random_text(&mut rng, 2);
                    index.edit(near, near + 1, 2);
                    properties.splice(near..=near, [None, None]);
                    text.splice(near..=near, inserted);
                }
                to = if rng.chance(15) { to - 20 } else { to + position(rng.below(30)) }.clamp(300, position(text.len()));
                let plain = Plain { text: text.clone(), table: |c: u8| table[usize::from(c)] };
                let plain = Propertied { plain: &plain, properties: &properties };
                let ppss = BTreeMap::new();
                let mut scanner = Scanner { begv: plain.pos(1), zv: plain.pos(i64::MAX), text: &plain, options, ppss: &ppss, defun_start: None, modiff: 1 };
                let (mut expected, mut state) = (ParseState::default(), ParseState::default());
                scanner.scan_sexps_forward(&mut expected, plain.pos(from), to, i64::MIN, false, 0).unwrap();
                assert_eq!(index.answer(&mut scanner, text.len(), context.clone(), (from, to, i64::MIN), &mut state), Ok(true));
                assert_eq!(state, expected, "case {case} step {step}: {from}..{to} {:?}", String::from_utf8_lossy(&text));
            }
            served += index.stats.served;
        }
        assert!(served > 4000, "{served} of 12000 went on from the last");
    }
}
