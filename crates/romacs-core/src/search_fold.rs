//! Text folded for searching: without case or accents, so that `Αντώνης`,
//! `ΑΝΤΩΝΗΣ` and `αντωνης` are one word.
//!
//! A character folds to its canonical decomposition in lower case, without
//! the nonspacing marks (category Mn).  So text folds alike whichever way
//! its accents are written, and one character may fold to none (an accent)
//! or to several (some Indic vowels).  A Hangul syllable is one letter, not
//! an accented one, and stays whole.

use icu_normalizer::properties::{CanonicalDecompositionBorrowed, Decomposed};
use unicode_general_category::{GeneralCategory, get_general_category};

const DECOMPOSITIONS: CanonicalDecompositionBorrowed<'static> = CanonicalDecompositionBorrowed::new();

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
/// most text is made of, and Hangul syllables.
fn stays(c: char) -> bool {
    matches!(c, 'a'..='z' | 'α'..='ρ' | 'σ'..='ω' | 'а'..='и' | 'к'..='я' | '가'..='힣')
}

fn decompose(c: char, emit: &mut impl FnMut(char)) {
    if stays(c) {
        return emit(c);
    }
    // The accents of those letters, nonspacing marks all.
    if matches!(c, '\u{300}'..='\u{36f}') {
        return;
    }
    match DECOMPOSITIONS.decompose(c) {
        Decomposed::Default => {
            if let Some(c) = letter(c) {
                emit(c);
            }
        }
        Decomposed::Singleton(c) => decompose(c, emit),
        Decomposed::Expansion(first, second) => {
            decompose(first, emit);
            decompose(second, emit);
        }
    }
}

/// What `c`, which has no decomposition, is searched as; None for a mark.
fn letter(c: char) -> Option<char> {
    match c {
        // Letters typed without a stroke or dot that Unicode calls no accent.
        'ø' => Some('o'),
        'ł' => Some('l'),
        'đ' => Some('d'),
        'ı' => Some('i'),
        // One letter or sign in two shapes.
        'ς' => Some('σ'),
        '’' => Some('\''),
        c if c.is_ascii() => Some(c),
        c => (get_general_category(c) != GeneralCategory::NonspacingMark).then_some(c),
    }
}

/// `text` folded.  [`sources`] says where in `text` each character is from.
#[must_use]
pub fn fold(text: &str) -> Vec<char> {
    let mut folded = Vec::with_capacity(text.len());
    text.chars().for_each(|c| fold_char(c, &mut |c| folded.push(c)));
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

#[cfg(test)]
mod tests {
    use super::*;
    use icu_normalizer::DecomposingNormalizerBorrowed;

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
            ("don’t", "don't"),
            ("한국 שׁ", "한국 ש"),
        ] {
            assert_eq!(folded(text), typed);
        }
    }

    /// Of every character (none past these planes decomposes): however its
    /// accents are written it folds alike, and what is folded to itself.
    #[test]
    fn every_character_folds_alike_composed_and_decomposed() {
        let nfd = DecomposingNormalizerBorrowed::new_nfd();
        for c in ('\0'..'\u{30000}').filter(|c| !matches!(c, '가'..='힣')) {
            let text = c.to_string();
            let once = folded(&text);
            assert_eq!(folded(&nfd.normalize(&text)), once, "{c:?} decomposed");
            assert_eq!(folded(&once), once, "{c:?} twice");
        }
    }

    /// A character that folds to two, U+0BCA, is marked whole by either.
    #[test]
    fn spans_are_those_of_the_text() {
        let text = "e\u{301}x\u{bca}y";
        let sources = sources(text);
        assert_eq!(sources, [0, 2, 3, 3, 4, 5]);
        assert_eq!(source_span(&sources, (0, 1)), (0, 2), "with its accent");
        assert_eq!(source_span(&sources, (2, 3)), (3, 4));
        assert_eq!(source_span(&sources, (3, 5)), (3, 5));
    }
}
