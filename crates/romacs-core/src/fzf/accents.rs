// SPDX-License-Identifier: MIT
//! Matching without accents.  A candidate that has accents is kept a second
//! time without them, and a query's terms lose theirs, so that `καφες` finds
//! `καφές`.  What a match's rank and marks need of the text as written is
//! asked here.  Case stays as it is: the caller folds it.
use super::{Corpus, Item, Kind, Query, Scratch, Term, algorithm::fuzzy_index, match_item};
use crate::search_fold::{source_span, strip_char};

/// A candidate that is the same without accents.
const AS_WRITTEN: u32 = u32::MAX;

/// What each character of one or two bytes is without its accents, or
/// `NOT_ONE` where that is not one character.
static NEAR: std::sync::LazyLock<Vec<u32>> = std::sync::LazyLock::new(|| (0..0x800).map(|code| {
    let mut found = vec![];
    read_code(code, &mut |c| found.push(c));
    if let [one] = found[..] { one } else { NOT_ONE }
}).collect());

/// No character's code.
const NOT_ONE: u32 = u32::MAX;

/// Give EMIT what CODE is without its accents: itself when no character.
#[inline]
fn strip_code(code: u32, emit: &mut impl FnMut(u32)) {
    match NEAR.get(code as usize) {
        Some(&one) if one != NOT_ONE => emit(one),
        _ => read_code(code, emit),
    }
}

fn read_code(code: u32, emit: &mut impl FnMut(u32)) {
    match char::from_u32(code) {
        Some(c) => strip_char(c, &mut |c| emit(u32::from(c))),
        None => emit(code),
    }
}

impl Query {
    /// Whether ITEM matches, without the score: for fuzzy terms it is enough
    /// that their characters are there in order.
    pub(super) fn finds(&self, s: &mut Scratch, item: Item<'_>) -> bool {
        let ordered = |term: &Term| {
            let text = if term.sensitive { item.original } else { item.folded };
            fuzzy_index(text, &term.text).is_some()
        };
        let fuzzy = |term: &Term| term.kind == Kind::Fuzzy && !term.inverse;
        if self.sets.iter().flatten().all(fuzzy) {
            self.sets.iter().all(|set| set.iter().any(ordered))
        } else {
            match_item(s, self, item, false).is_some()
        }
    }

    /// The query without accents.  A term of accents alone does not filter,
    /// as an empty one does not.
    #[must_use]
    pub fn accentless(&self) -> Self {
        let mut sets = self.sets.clone();
        for set in &mut sets {
            for term in &mut *set {
                for code in std::mem::take(&mut term.text) {
                    strip_code(code, &mut |code| term.text.push(code));
                }
            }
            set.retain(|term| !term.text.is_empty());
        }
        sets.retain(|set| !set.is_empty());
        let sortable = sets.iter().flatten().any(|term| !term.inverse);
        Self { sets, sortable, typed: None }
    }

    /// Rank a candidate TYPED finds before an equally good one.
    #[must_use]
    pub fn typed_as(mut self, typed: Self) -> Self {
        self.typed = (self.sets != typed.sets).then(|| Box::new(typed));
        self
    }
}

/// The candidates that are another text without their accents.
#[derive(Default)]
pub(super) struct Accentless {
    texts: Option<Box<Corpus>>,
    /// Each candidate's place in TEXTS, up to the last that has one.
    places: Vec<u32>,
}

impl Accentless {
    pub(super) fn clear(&mut self) {
        self.places.clear();
        if let Some(texts) = &mut self.texts {
            texts.clear();
        }
    }

    pub(super) fn classify(&mut self) {
        if let Some(texts) = &mut self.texts {
            texts.classify();
        }
    }

    pub(super) fn item(&self, i: usize) -> Option<Item<'_>> {
        let place = *self.places.get(i).filter(|&&place| place != AS_WRITTEN)?;
        Some(self.texts.as_ref()?.item(place as usize))
    }
}

impl Corpus {
    /// Keep the candidate being appended, whose codes are in ORIGINAL, without
    /// its accents too, before [`Self::end`].  The corpus those are in, for
    /// the caller to fold what it has just been given; None when there are none.
    pub fn strip(&mut self) -> Option<&mut Self> {
        let start = self.bounds.last().map_or(0, |&(_, end)| end);
        let written = &self.original[start..];
        let texts = self.accentless.texts.get_or_insert_default();
        let from = texts.original.len();
        for &code in written {
            strip_code(code, &mut |code| texts.original.push(code));
        }
        if texts.original[from..] == *written {
            texts.original.truncate(from);
            return None;
        }
        self.accentless.places.resize(self.bounds.len(), AS_WRITTEN);
        self.accentless.places.push(u32::try_from(texts.bounds.len()).ok()?);
        texts.end();
        Some(texts)
    }

    /// Whether QUERY, which candidate I matches, matches it as typed.
    pub(super) fn as_typed(&self, s: &mut Scratch, query: &Query, i: usize) -> bool {
        let same = query.typed.is_none() && self.accentless.item(i).is_none();
        same || query.typed.as_deref().unwrap_or(query).finds(s, self.written(i))
    }

    /// The POSITIONS [`match_item`] gave for candidate I in its text as
    /// written, a letter's own accents with it.
    #[must_use]
    pub fn written_positions(&self, i: usize, positions: Vec<usize>) -> Vec<usize> {
        if self.accentless.item(i).is_none() {
            return positions;
        }
        let written = self.written(i).original;
        let mut sources = Vec::with_capacity(written.len() + 1);
        for (at, &code) in written.iter().enumerate() {
            strip_code(code, &mut |_| sources.push(at));
        }
        sources.push(written.len());
        positions.into_iter().flat_map(|at| {
            let (start, end) = source_span(&sources, (at, at + 1));
            start..end
        }).collect()
    }
}
