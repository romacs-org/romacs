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
        'ł' => emit('l'),
        'đ' => emit('d'),
        'ı' => emit('i'),
        // One letter or sign written two ways.
        'ς' => emit('σ'),
        'ß' => "ss".chars().for_each(emit),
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
