use super::*;
use crate::{BytePiece, CHUNK_BYTES, TextPiece};
use std::cell::Cell;

#[test]
fn no_right_to_left_character_is_passed_over() {
    for c in '\0'..=char::MAX {
        let class = bidi_class(c);
        let runs = matches!(class, BidiClass::R | BidiClass::AL | BidiClass::RLE | BidiClass::RLO | BidiClass::RLI);
        assert_eq!(right_to_left(c.encode_utf8(&mut [0; 4])) > 0, runs, "{c:?} {class:?}");
    }
}

/// A blank line of one chunk after another, and none in any.
#[test]
fn a_line_cut_by_chunks_is_read_as_one() {
    for (cut, blank) in [(" ", true), ("1", false)] {
        let mut text = Text::new(&TextPiece::plain("1\n\n2\n"));
        for _ in 0..4 { text.insert(text.len_bytes(), &TextPiece::plain(&" ".repeat(CHUNK_BYTES))); }
        text.insert(5 + 2 * CHUNK_BYTES, &TextPiece::plain(cut));
        text.insert(text.len_bytes(), &TextPiece::plain("\n3\n"));
        let place = text.last_blank(0..text.len_bytes(), |_| true).unwrap();
        assert_eq!(place >= 5, blank, "{place}");
    }
}

/// Against a read of the plain text, whatever the chunks and subtrees.
#[test]
fn random_edits_leave_what_a_read_of_the_text_gives() {
    const RARE: [&str; 11] = ["\n", "\n", "\n \t\n", "\n\u{c}\n", "\n\u{c} \n", "\u{c}", " ", "α", "ש", "\u{202b}", "\n\n"];
    let mut dice = 0x9e37_79b9_7f4a_7c15_u64;
    let mut below = |n: usize| {
        dice ^= dice << 13;
        dice ^= dice >> 7;
        dice ^= dice << 17;
        usize::try_from(dice >> 33).unwrap() % n
    };
    let mut found = [0; 3];
    for round in 0..40 {
        let rare = 40 << (round % 6);
        let (mut text, mut plain) = (Text::new(&TextPiece::plain("")), String::new());
        for _ in 0..60 {
            let edge = |at: usize, plain: &str| (0..=at).rev().find(|&at| plain.is_char_boundary(at)).unwrap();
            let at = edge(below(plain.len() + 1), &plain);
            if below(5) == 0 {
                let end = edge((at + below(300)).min(plain.len()), &plain);
                text.remove(at..end, false);
                plain.replace_range(at..end, "");
            } else {
                let more: String = (0..=below(400)).map(|_| RARE.get(below(rare)).copied().unwrap_or("▾")).collect();
                text.insert(at, &TextPiece::plain(&more));
                plain.insert_str(at, &more);
            }
            let from = edge(below(plain.len() + 1), &plain);
            let to = edge(from + below(plain.len() - from + 1), &plain);
            for range in [0..plain.len(), 0..from, from..to] {
                let part = &plain[range.clone()];
                let newlines: Vec<_> = part.match_indices('\n').map(|(at, _)| at).collect();
                let blank = newlines.windows(2).rev().find(|two| {
                    let line = &part[two[0] + 1..two[1]];
                    line == "\u{c}" || line.bytes().all(|b| matches!(b, b' ' | b'\t'))
                });
                let blank = blank.map_or(0..=0, |two| two[0] + 1..=two[1]);
                let place = text.last_blank(range.clone(), |_| true).unwrap() - range.start;
                assert!(blank.contains(&place), "{place} for {blank:?} in {range:?} of {plain:?}");
                let letter = letter(part);
                assert_eq!(text.last_letter(range.clone(), |_| true), Some(range.start + letter), "{range:?} of {plain:?}");
                let mark = part.find(['α', 'ש', '\u{c}']).unwrap_or(part.len());
                let end = text.letterless(range.clone(), |_| true).unwrap() - range.start;
                assert!(end <= mark && end + BLOCK_BYTES + 3 >= mark, "{end} for {mark} in {range:?} of {plain:?}");
                assert_eq!(text.free_of_rtl(range, |_| true), !part.contains(['ש', '\u{202b}']));
                for (n, yes) in [place > 0, letter > 0, part.contains('ש')].into_iter().enumerate() {
                    found[n] += usize::from(yes);
                }
            }
        }
    }
    assert!(found.iter().all(|&n| n > 300 && n < 6900), "{found:?}");
}

#[test]
fn an_answer_from_afar_reads_one_chunk_and_so_does_an_edit() {
    for n in [4, 128] {
        let mut text = Text::new(&TextPiece::plain(&format!("א\n\n{}", "▾ 1\n".repeat(n * CHUNK_BYTES / 6))));
        let reads = Cell::new(0);
        let count = |n| {
            reads.set(reads.get() + n);
            true
        };
        let ask = |text: &Text| {
            let all = 0..text.len_bytes();
            (text.last_blank(all.clone(), count), text.last_letter(all.clone(), count), text.free_of_rtl(all, count))
        };
        assert_eq!(text.last_blank(0..text.len_bytes(), |_| false), None, "a stopped scan answers nothing");
        let answer = (Some(3), Some(2), false);
        assert_eq!(ask(&text), answer);
        reads.set(0);
        assert_eq!(ask(&text), answer);
        assert!(reads.replace(0) <= 3 * CHUNK_BYTES, "each reads the chunk that holds it");
        for _ in 0..20 {
            text.insert(4 + n * CHUNK_BYTES / 12 * 6, &TextPiece::plain("1"));
            assert_eq!(ask(&text), answer);
            assert!(reads.replace(0) <= 6 * CHUNK_BYTES, "and the one edited");
        }
    }
}

#[test]
fn a_line_whose_letters_go_is_blank() {
    let lines = "1\n".repeat(2000);
    let mut text = Text::new(&TextPiece::plain(&format!("{lines}abc  \n{lines}")));
    assert_eq!(text.last_blank(0..text.len_bytes(), |_| true), Some(0));
    text.remove(lines.len()..lines.len() + 3, false);
    let place = text.last_blank(0..text.len_bytes(), |_| true).unwrap();
    assert!((lines.len()..lines.len() + 3).contains(&place), "{place}");
}

#[test]
fn raw_bytes_may_be_letters() {
    let mut text = Text::new(&TextPiece::plain("1\n\n"));
    text.insert(3, &BytePiece::octets("λ".as_bytes()).into_raw_text());
    let all = 0..text.len_bytes();
    assert_eq!(text.last_blank(all.clone(), |_| true), Some(2));
    assert_eq!(text.last_letter(all.clone(), |_| true), Some(all.end));
    assert!(!text.free_of_rtl(all, |_| true) && text.free_of_rtl(0..3, |_| true));
}
