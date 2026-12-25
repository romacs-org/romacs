//! GNU bidi.c's paragraph direction for `current-bidi-paragraph-direction`
//! (xdisp.c `Fcurrent_bidi_paragraph_direction`): UAX#9 P2 and P3 from the
//! paragraph start GNU's `bidi-paragraph-start-re` finds, skipping isolates,
//! and, where a paragraph has no strong character, the paragraphs before it
//! (HL1), else left to right. A pure function of the accessible text, the
//! starting byte and a regexp matcher; character classes are Unicode's
//! (`unicode-bidi`). A view can expose a replacing display property as
//! a single neutral object through `BidiText::char_at`.
use std::ops::{Range, RangeInclusive};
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
/// Characters a pass reads past the first of its lines, to save a search
/// back which may have ended at once.
const MAX_LOOK_AHEAD: usize = 10_000;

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
    /// Whether no line of LINES, from one line start to another, can open
    /// with a right-to-left character: false too when that takes a search.
    fn opens_ltr(&self, _lines: Range<usize>) -> bool { false }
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
    Paragraphs::default().at(text, point, looks)
}

/// One pass over a single immutable accessible text and its paragraph
/// patterns. Keep the range searched back to the last paragraph start.
/// Moving either way within that range needs no new first-strong search.
#[derive(Default)]
pub struct Paragraphs {
    last: Option<Paragraph>,
    opened: Option<Opened>,
}

/// What a pass knows of its lines without the start of their paragraph.
#[derive(Default)]
struct Opened {
    /// No line before this one opens right to left.
    ltr: usize,
    /// One before this line may.
    doubt: Option<usize>,
    /// Lines that share a first strong character, and whether it is, or its
    /// lack leaves them, left to right.
    ahead: Option<(RangeInclusive<usize>, bool)>,
    /// Characters read ahead, of [`MAX_LOOK_AHEAD`].
    spent: usize,
}

impl Opened {
    fn ltr_before<T: BidiText + ?Sized>(&mut self, text: &T, line: usize) -> bool {
        if line <= self.ltr { return true; }
        if self.doubt.is_some_and(|doubt| line >= doubt) { return false; }
        let ltr = text.opens_ltr(self.ltr..line);
        if ltr { self.ltr = line; } else { self.doubt = Some(line); }
        ltr
    }

    /// None where [`Self::look_ahead`] gives up.
    fn ltr_from<T: BidiText + ?Sized>(&mut self, text: &T, line: usize, looks: &mut Looking) -> Option<bool> {
        if let Some((lines, ltr)) = &self.ahead && lines.contains(&line) { return Some(*ltr); }
        let (ltr, end) = self.look_ahead(text, line, looks)?;
        self.ahead = Some((line..=text.line_start(end), ltr));
        Some(ltr)
    }

    /// Whether the paragraph from LINE on opens left to right, or with no
    /// strong character at all, and where that shows. None at an isolate,
    /// whose end may be far away, and once [`MAX_LOOK_AHEAD`] is spent.
    fn look_ahead<T: BidiText + ?Sized>(&mut self, text: &T, line: usize, looks: &mut Looking) -> Option<(bool, usize)> {
        let mut at = line;
        while self.spent < MAX_LOOK_AHEAD {
            if let Some((lines, ltr)) = &self.ahead && *lines.start() == at { return Some((*ltr, *lines.end())); }
            let (class, next) = fetch(text, at);
            match class {
                BidiClass::L => return Some((true, at)),
                BidiClass::R | BidiClass::AL => return Some((false, at)),
                BidiClass::LRI | BidiClass::RLI | BidiClass::FSI => return None,
                BidiClass::B if next >= text.len() || at_paragraph_end(next, looks) => return Some((true, at)),
                _ => at = next,
            }
            self.spent += 1;
        }
        None
    }
}

struct Paragraph {
    start: usize,
    through: usize,
    depth: usize,
    direction: Direction,
}

impl Paragraphs {
    /// A pass that asks [`BidiText::opens_ltr`] before it searches. Right
    /// only where paragraphs start at whole lines, as the default patterns
    /// have it, and no object stands for text, which may hide a line's end.
    #[must_use]
    pub fn by_line() -> Self { Self { last: None, opened: Some(Opened::default()) } }

    pub fn at<T: BidiText + ?Sized>(&mut self, text: &T, point: usize, looks: &mut Looking) -> Direction {
        if text.is_empty() { return Direction::LeftToRight; }
        let pos = paragraph_position(text, point, looks);
        let last = self.last.as_ref();
        if let Some(p) = last && p.depth < MAX_PARAGRAPH_SEARCH && (p.start..=p.through).contains(&pos) {
            return p.direction;
        }
        if self.plainly_ltr(text, pos, looks) { return Direction::LeftToRight; }
        let last = self.last.as_ref();
        let (start, depth) = paragraph_start(text, pos, looks, last);
        let direction = last.filter(|p| p.start == start)
            .map_or_else(|| self.resolve(text, start, looks), |p| p.direction);
        self.last = Some(Paragraph { start, through: pos, depth, direction });
        direction
    }

    /// Whether the line at POS is left to right wherever its paragraph
    /// starts: no line before it opens right to left, nor does the paragraph
    /// from here on. Saves the search back for the start. A pass that gives
    /// up once goes on as one search, which keeps what it covers.
    fn plainly_ltr<T: BidiText + ?Sized>(&mut self, text: &T, pos: usize, looks: &mut Looking) -> bool {
        let Some(opened) = &mut self.opened else { return false };
        let line = text.line_start(pos);
        if !opened.ltr_before(text, line) { return false; }
        let ltr = opened.ltr_from(text, line, looks);
        if ltr.is_none() { self.opened = None; }
        ltr == Some(true)
    }

    fn resolve<T: BidiText + ?Sized>(&self, text: &T, mut start: usize, looks: &mut Looking) -> Direction {
        loop {
            match first_strong(text, start, looks) {
                BidiClass::R | BidiClass::AL => return Direction::RightToLeft,
                BidiClass::L => return Direction::LeftToRight,
                _ if start == 0 => return Direction::LeftToRight,
                _ => {}
            }
            let (mut previous_start, mut at) = (start, start);
            while at > 0 && previous_start >= start {
                at = text.previous(at);
                previous_start = paragraph_start(text, at, looks, self.last.as_ref()).0;
            }
            if let Some(p) = &self.last && previous_start == p.start { return p.direction; }
            start = previous_start;
        }
    }
}

fn paragraph_position<T: BidiText + ?Sized>(text: &T, point: usize, looks: &mut Looking) -> usize {
    let zv = text.len();
    let mut pos = point.min(zv);
    if pos >= zv && pos > 0 { pos = text.previous(pos); }
    if looks(Re::TrailingBlank, pos).is_some_and(|n| n > 0) {
        while pos < zv && matches!(text.byte_at(pos), Some(b'\n' | b' ' | b'\t' | 0x0c)) {
            if pos == 0 { break; }
            pos -= 1;
        }
        pos = text.floor_boundary(pos);
    }
    if pos > 0 && text.byte_at(pos) == Some(b'\n') { pos += 1; }
    pos
}

/// `bidi_find_paragraph_start`: back over lines from POS until
/// `bidi-paragraph-start-re` matches at one's start, else the beginning.
fn paragraph_start<T: BidiText + ?Sized>(text: &T, mut pos: usize, looks: &mut Looking, last: Option<&Paragraph>) -> (usize, usize) {
    let mut searched = 0;
    while pos > 0 && searched < MAX_PARAGRAPH_SEARCH {
        if let Some(p) = last && pos == p.through {
            searched += p.depth;
            pos = p.start;
            break;
        }
        searched += 1;
        if looks(Re::Start, pos).is_some() { break; }
        pos = text.line_start(text.previous(pos));
    }
    if searched >= MAX_PARAGRAPH_SEARCH { (0, MAX_PARAGRAPH_SEARCH) } else { (pos, searched) }
}

/// `find_first_strong_char` from POS: the class of the first strong
/// character, past isolates, or the neutral it stopped at (the end of the
/// paragraph or of the text, or a search too long).
fn first_strong<T: BidiText + ?Sized>(text: &T, pos: usize, looks: &mut Looking) -> BidiClass {
    let (mut class, mut pos) = fetch_skipping_isolates(text, pos);
    let mut examined = 1;
    while !matches!(class, BidiClass::L | BidiClass::R | BidiClass::AL) && examined < MAX_STRONG_CHAR_SEARCH {
        if pos >= text.len() { return BidiClass::B; }
        if class == BidiClass::B && at_paragraph_end(pos, looks) { break; }
        let (next_class, next) = fetch_skipping_isolates(text, pos);
        examined += text.chars_in(pos, next);
        (class, pos) = (next_class, next);
    }
    class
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
fn fetch_skipping_isolates<T: BidiText + ?Sized>(text: &T, pos: usize) -> (BidiClass, usize) {
    let (mut class, mut next) = fetch(text, pos);
    if matches!(class, BidiClass::LRI | BidiClass::RLI | BidiClass::FSI) {
        let mut level = 1;
        while level > 0 && class != BidiClass::B {
            (class, next) = fetch(text, next);
            match class {
                BidiClass::LRI | BidiClass::RLI | BidiClass::FSI => level += 1,
                BidiClass::PDI => level -= 1,
                _ => {}
            }
        }
    }
    (class, next)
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

    #[test]
    fn a_pass_over_hard_lines_agrees_with_independent_lookups() {
        let text = "שלום\nabc\n123\n\n123\n\nabc\nשלום\n\n\nمرحبا";
        let lines: Vec<_> = std::iter::once(0).chain(text.match_indices('\n').map(|(i, _)| i + 1)).collect();
        let mut paragraphs = Paragraphs::default();
        for &at in lines.iter().chain(lines.iter().rev()) {
            assert_eq!(paragraphs.at(text, at, &mut looks(text)), direction(text, at), "at {at}");
        }
    }

    /// Text whose lines before any one are known to open left to right.
    struct Known<'a> { text: &'a str, read: std::cell::Cell<usize> }

    impl BidiText for Known<'_> {
        fn len(&self) -> usize { self.text.len() }
        fn byte_at(&self, at: usize) -> Option<u8> { self.text.byte_at(at) }
        fn floor_boundary(&self, at: usize) -> usize { self.text.floor_boundary(at) }
        fn char_at(&self, pos: usize) -> Option<(char, usize)> {
            self.read.set(self.read.get() + 1);
            self.text.char_at(pos)
        }
        fn previous(&self, pos: usize) -> usize { self.text.previous(pos) }
        fn line_start(&self, pos: usize) -> usize { self.text.line_start(pos) }
        fn chars_in(&self, start: usize, end: usize) -> usize { self.text.chars_in(start, end) }
        fn opens_ltr(&self, _: Range<usize>) -> bool { true }
    }

    /// The characters a pass reads for LINES of TEXT, each as a search has it.
    fn reads(text: &str, lines: impl IntoIterator<Item = usize>) -> usize {
        let known = Known { text, read: 0.into() };
        let (mut by_line, mut search) = (Paragraphs::by_line(), Paragraphs::default());
        for at in lines {
            assert_eq!(by_line.at(&known, at, &mut looks(text)), search.at(text, at, &mut looks(text)), "at {at}");
        }
        known.read.get()
    }

    #[test]
    fn lines_without_letters_look_ahead_once_for_the_pass() {
        for end in ["", "abc", "\n\nשלום"] {
            let text = format!("{}{end}", "123\n".repeat(500));
            let lines = (0..500).map(|line| 4 * line);
            let (down, up) = (reads(&text, lines.clone()), reads(&text, lines.rev()));
            assert!(down.max(up) < 2 * text.len(), "{down} characters read down, {up} up");
        }
    }

    /// The letter before settles these lines at once in a search back.
    #[test]
    fn a_look_ahead_gives_up_on_what_may_be_far_away() {
        for line in ["\u{2066}", "1"] {
            let text = format!("α\n{line}{}א", "x1".repeat(100_000).replace('x', if line == "1" { "1" } else { "x" }));
            let read = reads(&text, [3, 3, 0]);
            assert!(read < 2 * MAX_LOOK_AHEAD, "{read} characters read");
        }
    }

    #[test]
    fn a_pass_that_gave_up_or_spent_its_look_ahead_searches() {
        let paragraph = format!("α\n{}\n\n", "1".repeat(3000));
        let read = reads(&paragraph.repeat(20), (0..20).map(|n| 3 + n * paragraph.len()));
        assert!(read < 2 * MAX_LOOK_AHEAD, "{read} characters read for twenty paragraphs");
        let isolate = "\u{2066}x\u{2069}1\n\n";
        let read = reads(&format!("{isolate}{paragraph}"), [0, isolate.len() + 3]);
        assert!(read < 100, "{read} characters read");
    }

    #[test]
    fn a_cached_search_cannot_extend_the_paragraph_search_limit() {
        let text = format!("abc\n\nשלום\n{}x", "x\n".repeat(MAX_PARAGRAPH_SEARCH));
        let mut paragraphs = Paragraphs::default();
        for at in text.match_indices('\n').map(|(i, _)| i + 1) {
            paragraphs.at(text.as_str(), at, &mut looks(&text));
        }
        let last = text.len() - 1;
        assert_eq!(paragraphs.at(text.as_str(), last, &mut looks(&text)), direction(&text, last));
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
