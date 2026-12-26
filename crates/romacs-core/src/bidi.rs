//! GNU bidi.c's paragraph direction for `current-bidi-paragraph-direction`
//! (xdisp.c `Fcurrent_bidi_paragraph_direction`): UAX#9 P2 and P3 from the
//! paragraph start GNU's `bidi-paragraph-start-re` finds, skipping isolates,
//! and, where a paragraph has no strong character, the paragraphs before it
//! (HL1), else left to right. A pure function of the accessible text, the
//! starting byte and a regexp matcher; character classes are Unicode's
//! (`unicode-bidi`). A view can expose a replacing display property as
//! a single neutral object through `BidiText::char_at`.
use std::ops::Range;
use unicode_bidi::{BidiClass, bidi_class};

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Direction { LeftToRight, RightToLeft }

/// Whether C is in GNU's category `R` (`characters.el`): a strong
/// right-to-left character, of class R, AL, RLE or RLO.
#[must_use]
pub fn strong_right_to_left(c: char) -> bool {
    matches!(bidi_class(c), BidiClass::R | BidiClass::AL | BidiClass::RLE | BidiClass::RLO)
}

/// The regexps GNU matches with `fast_looking_at`.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Re {
    /// `bidi-paragraph-start-re`, else "^\\(\f\\|[ \t]*\\)$".
    Start,
    /// `bidi-paragraph-separate-re`, else "^[ \t\f]*$".
    Separate,
    /// "[\f\t ]*\n".
    TrailingBlank,
}

/// The default regexps, GNU bidi.c `bidi_initialize`.
pub const START_RE: &str = "^\\(\x0c\\|[ \t]*\\)$";
pub const SEPARATE_RE: &str = "^[ \t\x0c]*$";
pub const TRAILING_BLANK_RE: &str = "[\x0c\t ]*\n";

/// The length of the match of RE at a byte of the text, if it matches.
pub type Looking<'a> = dyn FnMut(Re, usize) -> Option<usize> + 'a;

const MAX_PARAGRAPH_SEARCH: usize = 7500;
const MAX_STRONG_CHAR_SEARCH: usize = 100_000;
/// Characters read between two looks for a quit.
const CHARS_A_LOOK: usize = 1024;
/// Characters without a letter before the text is asked for the first.
const CHARS_A_LEAP: usize = if cfg!(test) { 3 } else { 1024 };

/// A quit is due: what a search has found so far is no answer.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Quit;

/// Read-only text view for `paragraph_direction`: implemented for `&str` and
/// for chunked store buffers without materializing the buffer text.
pub trait BidiText {
    fn len(&self) -> usize;
    fn is_empty(&self) -> bool { self.len() == 0 }
    fn byte_at(&self, at: usize) -> Option<u8>;
    fn floor_boundary(&self, at: usize) -> usize;
    fn char_at(&self, pos: usize) -> Option<(char, usize)>;
    fn previous(&self, pos: usize) -> usize;
    fn line_start(&self, pos: usize) -> usize;
    fn chars_in(&self, start: usize, end: usize) -> usize;
    /// A place in the last line [`START_RE`] matches of those with a newline
    /// of RANGE on both sides, else RANGE's start. None where the text does
    /// not know.
    ///
    /// # Errors
    /// [`Quit`] where one stops the answer.
    fn last_blank(&self, _range: Range<usize>) -> Result<Option<usize>, Quit> { Ok(None) }
    /// The end of the last character before AT that may be a strong one,
    /// else 0. None where the text does not know.
    ///
    /// # Errors
    /// As [`Self::last_blank`].
    fn last_letter(&self, _at: usize) -> Result<Option<usize>, Quit> { Ok(None) }
    /// A place among the CHARS from AT on that no letter and no form feed
    /// comes before.
    ///
    /// # Errors
    /// As [`Self::last_blank`].
    fn letterless(&self, at: usize, _chars: usize) -> Result<usize, Quit> { Ok(at) }
    /// Whether to end a search.
    ///
    /// # Errors
    /// [`Quit`] once one is due.
    fn poll(&self) -> Result<(), Quit> { Ok(()) }
}

/// [`BidiText::poll`] at every [`CHARS_A_LOOK`]th of the STEPS of a loop.
fn step<T: BidiText + ?Sized>(text: &T, steps: &mut usize) -> Result<(), Quit> {
    *steps += 1;
    if steps.is_multiple_of(CHARS_A_LOOK) { text.poll() } else { Ok(()) }
}

impl BidiText for str {
    fn len(&self) -> usize { str::len(self) }
    fn byte_at(&self, at: usize) -> Option<u8> { self.as_bytes().get(at).copied() }
    fn floor_boundary(&self, mut at: usize) -> usize {
        at = at.min(self.len());
        while at > 0 && !self.is_char_boundary(at) { at -= 1; }
        at
    }
    fn char_at(&self, pos: usize) -> Option<(char, usize)> {
        self[pos.min(self.len())..].chars().next().map(|c| (c, c.len_utf8()))
    }
    fn previous(&self, pos: usize) -> usize {
        self[..pos].char_indices().next_back().map_or(0, |(at, _)| at)
    }
    fn line_start(&self, pos: usize) -> usize {
        self[..pos].rfind('\n').map_or(0, |at| at + 1)
    }
    fn chars_in(&self, start: usize, end: usize) -> usize {
        self[start..end].chars().count()
    }
}

/// The direction of the paragraph at, or before, POINT (a byte of TEXT,
/// the accessible text): `Fcurrent_bidi_paragraph_direction`'s search from
/// the previous non-blank line, `bidi_paragraph_init` with `NO_DEFAULT_P`.
#[cfg(test)]
fn paragraph_direction<T: BidiText + ?Sized>(text: &T, point: usize, looks: &mut Looking) -> Direction {
    Paragraphs::default().at(text, point, looks).unwrap()
}

/// One pass over a single immutable accessible text and its paragraph
/// patterns. Keep the range searched back to the last paragraph start.
/// Moving either way within that range needs no new first-strong search.
#[derive(Default)]
pub struct Paragraphs {
    /// Ask the text what it knows, instead of walking over its lines.
    asks: bool,
    /// The lines that end a paragraph are those that start one, but for some
    /// with a form feed: [`Re::Separate`] is [`SEPARATE_RE`].
    leaps: bool,
    last: Option<Paragraph>,
}

struct Paragraph {
    start: usize,
    through: usize,
    depth: usize,
    direction: Direction,
}

impl Paragraphs {
    /// A pass that asks [`BidiText::last_blank`] and [`BidiText::last_letter`]:
    /// right where [`Re::Start`] is [`START_RE`], which only blank lines match.
    #[must_use]
    pub fn asking(separate_re: &[u8]) -> Self {
        Self { asks: true, leaps: separate_re == SEPARATE_RE.as_bytes(), last: None }
    }

    /// The direction of the paragraph at POINT.
    ///
    /// # Errors
    /// [`Quit`] once the text has one due.
    pub fn at<T: BidiText + ?Sized>(&mut self, text: &T, point: usize, looks: &mut Looking) -> Result<Direction, Quit> {
        if text.is_empty() { return Ok(Direction::LeftToRight); }
        let pos = paragraph_position(text, point, looks)?;
        let last = self.last.as_ref();
        if let Some(p) = last && p.depth < MAX_PARAGRAPH_SEARCH && (p.start..=p.through).contains(&pos) {
            return Ok(p.direction);
        }
        let (start, depth) = self.start(text, pos, looks)?;
        let direction = match last {
            Some(p) if p.start == start => p.direction,
            _ => self.resolve(text, start, looks)?,
        };
        self.last = Some(Paragraph { start, through: pos, depth, direction });
        Ok(direction)
    }

    fn resolve<T: BidiText + ?Sized>(&self, text: &T, mut start: usize, looks: &mut Looking) -> Result<Direction, Quit> {
        loop {
            text.poll()?;
            match first_strong(text, start, looks, self.leaps)? {
                BidiClass::R | BidiClass::AL => return Ok(Direction::RightToLeft),
                BidiClass::L => return Ok(Direction::LeftToRight),
                _ if start == 0 => return Ok(Direction::LeftToRight),
                _ => {}
            }
            // Those after the last letter have no direction either. Where an
            // object hides the end of one, it reads what the next one does.
            let letter = if self.asks { text.last_letter(start)? } else { None };
            let mut at = letter.unwrap_or(start).min(text.previous(start));
            let mut previous_start = self.start(text, at, looks)?.0;
            while at > 0 && previous_start >= start {
                at = text.previous(at);
                previous_start = self.start(text, at, looks)?.0;
            }
            if let Some(p) = &self.last && (previous_start..start).contains(&p.start) { return Ok(p.direction); }
            start = previous_start;
        }
    }

    /// The start of the paragraph at POS, and the lines searched for it.
    fn start<T: BidiText + ?Sized>(&self, text: &T, pos: usize, looks: &mut Looking) -> Result<(usize, usize), Quit> {
        let last = self.last.as_ref();
        if self.asks && let Some(start) = known_start(text, pos, looks, last)? { return Ok((start, 0)); }
        paragraph_start(text, pos, looks, last)
    }
}

/// The last line up to POS that [`Re::Start`] matches, else the beginning.
fn known_start<T: BidiText + ?Sized>(text: &T, pos: usize, looks: &mut Looking, last: Option<&Paragraph>) -> Result<Option<usize>, Quit> {
    let line = text.line_start(pos);
    let (from, start) = last.filter(|p| p.through <= line).map_or((0, 0), |p| (p.through, p.start));
    if line == from { return Ok(Some(start)); }
    // The text knows of no line without a newline, as its last one may be.
    if looks(Re::Start, line).is_some() { return Ok(Some(line)); }
    Ok(text.last_blank(from..line)?.map(|blank| if blank == from { start } else { text.line_start(blank) }))
}

fn paragraph_position<T: BidiText + ?Sized>(text: &T, point: usize, looks: &mut Looking) -> Result<usize, Quit> {
    let zv = text.len();
    let mut pos = point.min(zv);
    if pos >= zv && pos > 0 { pos = text.previous(pos); }
    if looks(Re::TrailingBlank, pos).is_some_and(|n| n > 0) {
        let mut steps = 0;
        while pos < zv && matches!(text.byte_at(pos), Some(b'\n' | b' ' | b'\t' | 0x0c)) {
            if pos == 0 { break; }
            pos -= 1;
            step(text, &mut steps)?;
        }
        pos = text.floor_boundary(pos);
    }
    if pos > 0 && text.byte_at(pos) == Some(b'\n') { pos += 1; }
    Ok(pos)
}

/// `bidi_find_paragraph_start`: back over lines from POS until
/// `bidi-paragraph-start-re` matches at one's start, else the beginning.
fn paragraph_start<T: BidiText + ?Sized>(text: &T, mut pos: usize, looks: &mut Looking, last: Option<&Paragraph>) -> Result<(usize, usize), Quit> {
    let mut searched = 0;
    while pos > 0 && searched < MAX_PARAGRAPH_SEARCH {
        if let Some(p) = last && pos == p.through {
            searched += p.depth;
            pos = p.start;
            break;
        }
        searched += 1;
        if looks(Re::Start, pos).is_some() { break; }
        text.poll()?;
        pos = text.line_start(text.previous(pos));
    }
    Ok(if searched >= MAX_PARAGRAPH_SEARCH { (0, MAX_PARAGRAPH_SEARCH) } else { (pos, searched) })
}

/// `find_first_strong_char` from POS: the class of the first strong
/// character, past isolates, or the neutral it stopped at (the end of the
/// paragraph or of the text, or a search too long).
fn first_strong<T: BidiText + ?Sized>(text: &T, pos: usize, looks: &mut Looking, leaps: bool) -> Result<BidiClass, Quit> {
    let (mut class, mut pos) = fetch_skipping_isolates(text, pos)?;
    let (mut examined, mut steps, mut leap) = (1, 0, CHARS_A_LEAP);
    while !matches!(class, BidiClass::L | BidiClass::R | BidiClass::AL) && examined < MAX_STRONG_CHAR_SEARCH {
        step(text, &mut steps)?;
        if pos >= text.len() { return Ok(BidiClass::B); }
        if class == BidiClass::B && at_paragraph_end(pos, looks) { break; }
        if class == BidiClass::B && leaps && examined > leap {
            let next = leap_from(text, pos, MAX_STRONG_CHAR_SEARCH - examined)?;
            examined += text.chars_in(pos, next);
            (pos, leap) = (next, examined + CHARS_A_LEAP);
            if examined >= MAX_STRONG_CHAR_SEARCH || at_paragraph_end(pos, looks) { break; }
        }
        let (next_class, next) = fetch_skipping_isolates(text, pos)?;
        examined += text.chars_in(pos, next);
        (class, pos) = (next_class, next);
    }
    Ok(class)
}

/// The line that a search of CHARS from the line at POS comes to past others
/// without a letter or the end of the paragraph, else POS. An object there may
/// hide the newline that ends an isolate.
fn leap_from<T: BidiText + ?Sized>(text: &T, pos: usize, chars: usize) -> Result<usize, Quit> {
    let line = text.line_start(text.letterless(pos, chars)?);
    let clear = line > pos && text.last_blank(pos..line)? == Some(pos) && text.char_at(line - 1) == Some(('\n', 1));
    Ok(if clear { line } else { pos })
}

/// `bidi_at_paragraph_end`'s answer >= -1: a separator or a new paragraph
/// starts at POS.
fn at_paragraph_end(pos: usize, looks: &mut Looking) -> bool {
    looks(Re::Separate, pos).is_some() || looks(Re::Start, pos).is_some()
}

/// `bidi_fetch_char_skip_isolates`: the class of the character at POS, or
/// after an isolate initiator, of the one that closes it or ends its
/// paragraph; and the byte after it. The end of the text is a paragraph
/// separator.
fn fetch_skipping_isolates<T: BidiText + ?Sized>(text: &T, pos: usize) -> Result<(BidiClass, usize), Quit> {
    let (mut class, mut next) = fetch(text, pos);
    if matches!(class, BidiClass::LRI | BidiClass::RLI | BidiClass::FSI) {
        let (mut level, mut steps) = (1, 0);
        while level > 0 && class != BidiClass::B {
            step(text, &mut steps)?;
            (class, next) = fetch(text, next);
            match class {
                BidiClass::LRI | BidiClass::RLI | BidiClass::FSI => level += 1,
                BidiClass::PDI => level -= 1,
                _ => {}
            }
        }
    }
    Ok((class, next))
}

fn fetch<T: BidiText + ?Sized>(text: &T, pos: usize) -> (BidiClass, usize) {
    match text.char_at(pos) {
        Some((c, w)) => (bidi_class(c), pos + w),
        None => (BidiClass::B, pos),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Line-anchored defaults, as the regexp engine answers them.
    fn looks(text: &str) -> impl FnMut(Re, usize) -> Option<usize> + '_ {
        move |re, at| {
            let line_start = at == 0 || text.as_bytes()[at - 1] == b'\n';
            let rest = &text[at..];
            let line = &rest[..rest.find('\n').unwrap_or(rest.len())];
            match re {
                Re::Start => (line_start && (line.starts_with('\x0c') && line.len() == 1 || line.bytes().all(|b| b == b' ' || b == b'\t')))
                    .then_some(line.len()),
                Re::Separate => (line_start && line.bytes().all(|b| matches!(b, b' ' | b'\t' | 0x0c))).then_some(line.len()),
                Re::TrailingBlank => (line.bytes().all(|b| matches!(b, b' ' | b'\t' | 0x0c)) && rest.len() > line.len()).then_some(line.len() + 1),
            }
        }
    }

    fn direction(text: &str, point: usize) -> Direction {
        paragraph_direction(text, point, &mut looks(text))
    }

    /// Text that answers for its blank lines and letters, and counts the
    /// characters and lines read of it. A quit is due after QUIT of them.
    struct Answering<'a> { text: &'a str, object: Range<usize>, read: std::cell::Cell<usize>, quit: usize }

    impl BidiText for Answering<'_> {
        fn len(&self) -> usize { self.text.len() }
        fn byte_at(&self, at: usize) -> Option<u8> {
            self.read.set(self.read.get() + 1);
            self.text.byte_at(at)
        }
        fn floor_boundary(&self, at: usize) -> usize { self.text.floor_boundary(at) }
        fn char_at(&self, pos: usize) -> Option<(char, usize)> {
            self.read.set(self.read.get() + 1);
            if self.object.contains(&pos) { return Some(('\u{fffc}', self.object.end - pos)); }
            self.text.char_at(pos)
        }
        fn previous(&self, pos: usize) -> usize { self.text.previous(pos) }
        fn line_start(&self, pos: usize) -> usize {
            self.read.set(self.read.get() + 1);
            self.text.line_start(pos)
        }
        fn chars_in(&self, start: usize, end: usize) -> usize { self.text.chars_in(start, end) }
        fn last_blank(&self, range: Range<usize>) -> Result<Option<usize>, Quit> {
            self.poll()?;
            let mut lines = looks(self.text);
            let blank = self.text[range.clone()].rmatch_indices('\n').skip(1).map(|(at, _)| range.start + at + 1)
                .find(|&at| lines(Re::Start, at).is_some());
            Ok(Some(blank.unwrap_or(range.start)))
        }
        fn last_letter(&self, at: usize) -> Result<Option<usize>, Quit> {
            self.poll()?;
            Ok(Some(self.text[..at].char_indices().rev().find(|(_, c)| c.is_alphabetic()).map_or(0, |(at, c)| at + c.len_utf8())))
        }
        fn letterless(&self, at: usize, chars: usize) -> Result<usize, Quit> {
            self.poll()?;
            let end = self.text[at..].char_indices().nth(chars).map_or(self.text.len(), |(to, _)| at + to);
            Ok(self.text[at..end].find(|c: char| c == '\u{c}' || c.is_alphabetic()).map_or(end, |to| at + to))
        }
        fn poll(&self) -> Result<(), Quit> { if self.read.get() >= self.quit { Err(Quit) } else { Ok(()) } }
    }

    #[test]
    fn a_pass_over_hard_lines_agrees_with_independent_lookups() {
        let text = "שלום\nabc\n123\n\n123\n\nabc\nשלום\n\n\n123\n\n456\n\nمرحبا";
        let lines: Vec<_> = std::iter::once(0).chain(text.match_indices('\n').map(|(i, _)| i + 1)).collect();
        let known = Answering { text, object: 0..0, read: 0.into(), quit: usize::MAX };
        for mut paragraphs in [Paragraphs::default(), Paragraphs::asking(SEPARATE_RE.as_bytes())] {
            for &at in lines.iter().chain(lines.iter().rev()) {
                assert_eq!(paragraphs.at(&known, at, &mut looks(text)), Ok(direction(text, at)), "at {at}");
            }
        }
    }

    #[test]
    fn a_long_paragraph_has_its_own_start_and_not_the_beginning_of_the_text() {
        let text = format!("abc\n\nשלום\n{}", "x\n".repeat(2 * MAX_PARAGRAPH_SEARCH));
        let known = Answering { text: &text, object: 0..0, read: 0.into(), quit: usize::MAX };
        let mut paragraphs = Paragraphs::asking(SEPARATE_RE.as_bytes());
        for at in [text.len() - 2, text.len() / 2, 5, 0] {
            let rtl = paragraphs.at(&known, at, &mut looks(&text)) == Ok(Direction::RightToLeft);
            assert_eq!(rtl, at > 0, "at {at}");
        }
    }

    /// The two kinds of pass over texts of a few pieces, some with an object.
    #[test]
    fn a_pass_that_asks_gives_what_a_search_gives() {
        const PIECES: [&str; 14] = ["\n", "\n", "\n", "1", "1", "1", " ", "\u{c}", "α", "ש", "\u{2066}", "\u{2069}", "\u{2029}", "\n1\n1\n"];
        let mut dice = 0x9e37_79b9_7f4a_7c15_u64;
        let mut below = |n: usize| {
            dice ^= dice << 13;
            dice ^= dice >> 7;
            dice ^= dice << 17;
            usize::try_from(dice >> 33).unwrap() % n
        };
        for round in 0..20_000 {
            let text: String = (0..below(24)).map(|_| PIECES[below(PIECES.len() - 3 * (round % 2))]).collect();
            let [a, b, point] = [(); 3].map(|()| text.floor_char_boundary(below(text.len() + 1)));
            let object = if round % 3 == 0 { a..b } else { 0..0 };
            let known = Answering { text: &text, object, read: 0.into(), quit: usize::MAX };
            // Now and then every line with a 1 ends a paragraph.
            let own = round % 5 == 0;
            let mut asking = Paragraphs::asking(if own { b"^1" } else { SEPARATE_RE.as_bytes() });
            let mut searching = Paragraphs::default();
            let mut looks = |re, at| {
                if own && re == Re::Separate { (known.line_start(at) == at && text[at..].starts_with('1')).then_some(1) } else { looks(&text)(re, at) }
            };
            for at in [point, 0, text.len()] {
                assert_eq!(asking.at(&known, at, &mut looks), searching.at(&known, at, &mut looks), "at {at} of {text:?}, object {:?}", known.object);
            }
        }
    }

    /// The isolate goes on past the object, over the letter after it.
    #[test]
    fn an_object_over_a_newline_leaves_the_isolate_before_it_open() {
        let text = "111\n\u{2066}1\nש1\nα";
        let object = text.match_indices('\n').nth(1).map(|(at, _)| at..at + 1).unwrap();
        let known = Answering { text, object, read: 0.into(), quit: usize::MAX };
        for mut paragraphs in [Paragraphs::default(), Paragraphs::asking(SEPARATE_RE.as_bytes())] {
            assert_eq!(paragraphs.at(&known, 0, &mut looks(text)), Ok(Direction::LeftToRight));
        }
    }

    #[test]
    fn lines_without_a_letter_are_passed_over_to_the_first() {
        for (lines, direction) in [(20_000, Direction::RightToLeft), (MAX_STRONG_CHAR_SEARCH, Direction::LeftToRight)] {
            let text = format!("{}ש", "123\n".repeat(lines));
            let known = Answering { text: &text, object: 0..0, read: 0.into(), quit: usize::MAX };
            assert_eq!(Paragraphs::asking(SEPARATE_RE.as_bytes()).at(&known, 40_000, &mut looks(&text)), Ok(direction));
            assert!(known.read.get() < 50, "{} characters read", known.read.get());
        }
    }

    /// Not the search that a text without an answer takes, which here meets
    /// an isolate far from point.
    #[test]
    fn a_quit_ends_a_search_and_the_scans_in_it() {
        let isolate = format!("\u{2067}{}\u{2069}א", "a".repeat(100 * CHARS_A_LOOK));
        let lookup = format!("{isolate}\n\nא\nabc\nabc");
        let [blanks, digits, lines] = ["\n", "1", "1\n"].map(|piece| piece.repeat(100 * CHARS_A_LOOK));
        for (text, at) in [(&lookup, lookup.len() - 1), (&isolate, 0), (&blanks, blanks.len() - 1), (&digits, 0), (&lines, lines.len() - 2)] {
            for mut paragraphs in [Paragraphs::default(), Paragraphs::asking(SEPARATE_RE.as_bytes())] {
                let known = Answering { text, object: 0..0, read: 0.into(), quit: 1 };
                assert_eq!(paragraphs.at(&known, at, &mut looks(text)), Err(Quit));
                assert!(known.read.get() < 2 * CHARS_A_LOOK, "{} characters read", known.read.get());
            }
        }
    }

    #[test]
    fn paragraphs_without_letters_are_passed_over_at_once() {
        let numbers = "123\n\n".repeat(1000);
        for (head, direction) in [("", Direction::LeftToRight), ("שלום\n\n", Direction::RightToLeft)] {
            let text = format!("{head}{numbers}");
            let known = Answering { text: &text, object: 0..0, read: 0.into(), quit: usize::MAX };
            for from_end in [2, 7, 12] {
                let at = text.len() - from_end;
                assert_eq!(Paragraphs::asking(SEPARATE_RE.as_bytes()).at(&known, at, &mut looks(&text)), Ok(direction));
            }
            assert!(known.read.get() < 50, "{} characters read", known.read.get());
        }
    }

    #[test]
    fn a_cached_search_cannot_extend_the_paragraph_search_limit() {
        let text = format!("abc\n\nשלום\n{}x", "x\n".repeat(MAX_PARAGRAPH_SEARCH));
        let mut paragraphs = Paragraphs::default();
        for at in text.match_indices('\n').map(|(i, _)| i + 1) {
            paragraphs.at(text.as_str(), at, &mut looks(&text)).unwrap();
        }
        let last = text.len() - 1;
        assert_eq!(paragraphs.at(text.as_str(), last, &mut looks(&text)), Ok(direction(&text, last)));
    }

    #[test]
    fn the_first_strong_character_of_the_paragraph_decides() {
        use Direction::*;
        assert_eq!(direction("", 0), LeftToRight);
        assert_eq!(direction("hello", 2), LeftToRight);
        assert_eq!(direction("שלום abc", 4), RightToLeft);
        assert_eq!(direction("123 שלום abc", 0), RightToLeft);
        // Each paragraph has its own direction; a blank line separates them.
        let text = "abc\n\nשלום\n";
        assert_eq!(direction(text, 0), LeftToRight);
        assert_eq!(direction(text, 5), RightToLeft);
        // On a blank line or at the end, the paragraph before.
        assert_eq!(direction(text, 4), LeftToRight);
        assert_eq!(direction(text, text.len()), RightToLeft);
        // No strong character: the paragraphs before, else left to right.
        assert_eq!(direction("שלום\n\n123\n", 11), RightToLeft);
        assert_eq!(direction("123 !", 1), LeftToRight);
        // An isolate's contents do not count.
        assert_eq!(direction("\u{2067}abc\u{2069}שלום", 0), RightToLeft);
    }
}
