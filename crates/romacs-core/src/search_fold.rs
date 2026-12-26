//! Text folded for searching: without case or accents, so that `Αντώνης`,
//! `ΑΝΤΩΝΗΣ` and `αντωνης` are one word.
//!
//! A character folds to its canonical decomposition in lower case, without
//! the marks that are accents: those of combining class 200 and above, and
//! the Hebrew and Arabic points, 10 to 35.  The other classes are kept, for
//! there marks tell words apart: vowels of Hindi and Thai (0, 103), nukta,
//! kana voicing and virama (7 to 9), the tones of Thai and Lao (107, 122).
//!
//! So text folds alike whichever way its accents are written, and one
//! character may fold to none (an accent) or to several (a Hangul syllable
//! to its letters).

use icu_normalizer::properties::{
    CanonicalCombiningClassMapBorrowed, CanonicalDecompositionBorrowed, Decomposed,
};

const DECOMPOSITIONS: CanonicalDecompositionBorrowed<'static> =
    CanonicalDecompositionBorrowed::new();
const CLASSES: CanonicalCombiningClassMapBorrowed<'static> =
    CanonicalCombiningClassMapBorrowed::new();

/// Give EMIT what `c` folds to.
#[inline]
pub fn fold_char(c: char, emit: &mut impl FnMut(char)) {
    if c.is_ascii() {
        emit(c.to_ascii_lowercase());
    } else if stays(c) {
        emit(c);
    } else {
        c.to_lowercase().for_each(|c| decompose(c, emit));
    }
}

/// Whether `c` folds to itself, told without a table: the small letters
/// most text is made of, and the letters of today's Hangul syllables.
fn stays(c: char) -> bool {
    matches!(c, 'a'..='z' | 'α'..='ρ' | 'σ'..='ω' | 'а'..='и' | 'к'..='я'
        | '\u{1100}'..='\u{1112}' | '\u{1161}'..='\u{1175}' | '\u{11a8}'..='\u{11c2}')
}

/// Give EMIT `c` without its accents, in the case it has.
#[inline]
pub fn strip_char(c: char, emit: &mut impl FnMut(char)) {
    if c.is_ascii() {
        emit(c);
    } else {
        decompose(c, emit);
    }
}

fn decompose(c: char, emit: &mut impl FnMut(char)) {
    if stays(c) {
        return emit(c);
    }
    // The accents of those letters, all of class 202 to 240.
    if matches!(c, '\u{300}'..='\u{333}') {
        return;
    }
    match DECOMPOSITIONS.decompose(c) {
        Decomposed::Default => undecomposed(c, emit),
        Decomposed::Singleton(c) => decompose(c, emit),
        Decomposed::Expansion(first, second) => {
            decompose(first, emit);
            decompose(second, emit);
        }
    }
}

/// Give EMIT what `c`, which has no decomposition, is searched as.
fn undecomposed(c: char, emit: &mut impl FnMut(char)) {
    match c {
        // Letters typed without a stroke or dot that Unicode calls no accent.
        'ø' => emit('o'),
        'Ø' => emit('O'),
        'ł' => emit('l'),
        'Ł' => emit('L'),
        'đ' => emit('d'),
        'Đ' => emit('D'),
        'ı' => emit('i'),
        // One letter or sign written two ways.
        'ς' => emit('σ'),
        'ß' => "ss".chars().for_each(emit),
        'ẞ' => "SS".chars().for_each(emit),
        '’' => emit('\''),
        // Variation selectors: the same character, drawn otherwise.
        '\u{180b}'..='\u{180d}'
        | '\u{180f}'
        | '\u{fe00}'..='\u{fe0f}'
        | '\u{e0100}'..='\u{e01ef}' => {}
        c if c.is_ascii() || !matches!(CLASSES.get_u8(c), 10..=35 | 200..) => emit(c),
        _ => {}
    }
}

/// `text` folded.  [`sources`] says where in `text` each character is from.
#[must_use]
pub fn fold(text: &str) -> Vec<char> {
    let mut folded = Vec::with_capacity(text.len());
    text.chars()
        .for_each(|c| fold_char(c, &mut |c| folded.push(c)));
    folded
}

/// For each character of `fold(text)` the offset in `text`, in characters,
/// of the one it is from, then the number of characters in `text`.
#[must_use]
pub fn sources(text: &str) -> Vec<usize> {
    let mut sources = Vec::with_capacity(text.len() + 1);
    let mut chars = 0;
    for c in text.chars() {
        fold_char(c, &mut |_| sources.push(chars));
        chars += 1;
    }
    sources.push(chars);
    sources
}

/// The characters of the text that `start..end` of its fold is from, with
/// the accents that follow, by the text's [`sources`].
#[must_use]
pub fn source_span(sources: &[usize], (start, end): (usize, usize)) -> (usize, usize) {
    if start == end {
        return (sources[start], sources[start]);
    }
    let last = sources[end - 1];
    let after = sources[end..].iter().find(|&&at| at > last);
    (sources[start], after.copied().unwrap_or(last + 1))
}

/// Finds a word in a text given one folded character at a time: work linear
/// in both (Knuth, Morris and Pratt), and only the word is kept.
pub struct Matcher<T> {
    word: Vec<T>,
    /// How much of the word's start also ends it up to each character.
    borders: Vec<usize>,
    /// How much of the word the characters given last are.
    matched: usize,
    /// Where those are from, in a ring as long as the word.
    places: Vec<usize>,
    next: usize,
}

impl<T> Default for Matcher<T> {
    fn default() -> Self {
        Self { word: Vec::new(), borders: Vec::new(), matched: 0, places: Vec::new(), next: 0 }
    }
}

impl<T: Copy + PartialEq> Matcher<T> {
    /// Add `c` to the word, before any text is given.
    pub fn want(&mut self, c: T) {
        self.borders.push(self.borders.last().map_or(0, |&matched| self.after(matched, c)));
        self.word.push(c);
        self.places.push(0);
    }

    #[must_use]
    pub fn is_empty(&self) -> bool { self.word.is_empty() }

    /// Give the text's next character, from `place`: the place of the word's
    /// first once it is whole, after which it takes no more.
    pub fn give(&mut self, c: T, place: usize) -> Option<usize> {
        self.matched = self.after(self.matched, c);
        if self.matched == 0 { return None; }
        self.places[self.next] = place;
        self.next = (self.next + 1) % self.word.len();
        (self.matched == self.word.len()).then(|| self.places[self.next])
    }

    /// How much of the word is matched once `c` follows `matched` of it.
    fn after(&self, mut matched: usize, c: T) -> usize {
        while matched > 0 && self.word[matched] != c { matched = self.borders[matched - 1]; }
        matched + usize::from(self.word[matched] == c)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use icu_normalizer::DecomposingNormalizerBorrowed;

    thread_local!(static COMPARED: std::cell::Cell<usize> = const { std::cell::Cell::new(0) });
    #[derive(Clone, Copy)]
    struct Counted(char);
    impl PartialEq for Counted {
        fn eq(&self, other: &Self) -> bool {
            COMPARED.set(COMPARED.get() + 1);
            self.0 == other.0
        }
    }

    #[test]
    fn a_word_that_nearly_repeats_in_the_text_costs_what_both_are_long() {
        let mut matcher = Matcher::default();
        "a".repeat(1000).chars().chain(['b']).for_each(|c| matcher.want(Counted(c)));
        assert!((0..100_000).all(|at| matcher.give(Counted('a'), at).is_none()));
        assert!(COMPARED.get() < 4 * 101_000, "{} comparisons", COMPARED.get());
        assert_eq!(matcher.give(Counted('b'), 100_000), Some(99_000));
    }

    fn folded(text: &str) -> String {
        fold(text).into_iter().collect()
    }

    #[test]
    fn what_people_type_is_what_they_find() {
        for (text, typed) in [
            ("Αντώνης ΐ ᾳ", "αντωνησ ι α"),
            ("Việt Đỗ", "viet do"),
            ("Møller Łódź İı", "moller lodz ii"),
            ("Ёлкин Й", "елкин и"),
            ("Straße don’t ❤\u{fe0f}", "strasse don't ❤"),
            ("שָׁלוֹם كِتَاب أ", "שלום كتاب ا"),
            // Not accents: Hindi vowels and virama, Thai vowels and tones, kana voicing.
            ("की हिन्दी", "की हिन्दी"),
            ("กี่ น้ำ", "กี่ น้ำ"),
            ("が", "か\u{3099}"),
            ("한", "\u{1112}\u{1161}\u{11ab}"),
        ] {
            assert_eq!(folded(text), typed);
        }
    }

    /// Of every character (none past these planes decomposes): however its
    /// accents are written it folds alike, and what is folded to itself.
    #[test]
    fn every_character_folds_alike_composed_and_decomposed() {
        let nfd = DecomposingNormalizerBorrowed::new_nfd();
        for c in '\0'..'\u{30000}' {
            let text = c.to_string();
            let once = folded(&text);
            assert_eq!(folded(&nfd.normalize(&text)), once, "{c:?} decomposed");
            assert_eq!(folded(&once), once, "{c:?} twice");
        }
    }

    /// So one table serves a search that ignores case and one that does not.
    #[test]
    fn every_character_without_accents_is_its_fold_but_for_case() {
        for c in '\0'..'\u{30000}' {
            let mut stripped = String::new();
            strip_char(c, &mut |c| stripped.push(c));
            let lower: String = stripped.chars().flat_map(char::to_lowercase).collect();
            assert_eq!(lower, folded(&c.to_string()), "{c:?} without accents is {stripped:?}");
        }
    }

    /// A character that folds to two, U+0BCA, is marked whole by either, and
    /// a syllable by the letters it begins with.
    #[test]
    fn spans_are_those_of_the_text() {
        let text = "e\u{301}x\u{bca}y";
        let sources = sources(text);
        assert_eq!(sources, [0, 2, 3, 3, 4, 5]);
        assert_eq!(source_span(&sources, (0, 1)), (0, 2), "with its accent");
        assert_eq!(source_span(&sources, (2, 3)), (3, 4));
        assert_eq!(source_span(&sources, (3, 5)), (3, 5));
        assert_eq!(source_span(&super::sources("한국"), (0, 2)), (0, 1));
    }
}
