//! `regex_corpus PATTERNS FILE FIRST STEP WAY FOLD [each]`: every match of
//! every STEP-th pattern from FIRST, WAY `f`orward, `b`ackward or `c`ompile
//! only. One checksum line, or one per pattern with `each`. A pattern is the
//! hex of its text as Emacs holds it, raw bytes and all; one that does not
//! compile is reported.
use romacs_regex::{DefaultSyntaxLookup, EmacsStr, Search, Stop, Window, regex_compile_lisp};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let a: Vec<String> = std::env::args().skip(1).collect();
    let patterns = std::fs::read_to_string(&a[0])?;
    let text = std::fs::read(&a[1])?;
    let (first, step) = (a[2].parse()?, a[3].parse()?);
    let (way, fold, each) = (a[4].as_str(), a[5] == "1", a.len() > 6);
    let mut sum = 0u64;
    for (n, line) in patterns.lines().enumerate().skip(first).step_by(step) {
        let hex = line.split('\t').next().unwrap_or_default();
        let bytes = (0..hex.len()).step_by(2).map(|i| u8::from_str_radix(&hex[i..i + 2], 16)).collect::<Result<Vec<_>, _>>()?;
        let pattern = match regex_compile_lisp(&EmacsStr::multibyte(&bytes), false, fold) {
            Ok(pattern) => pattern,
            Err(error) => { eprintln!("{n} {error}"); continue }
        };
        let mut overflow = false;
        if each { sum = 0; }
        let forward = way == "f";
        let mut at = if forward { 0 } else { text.len() };
        if way != "c" { loop {
            let (end, last) = if forward { (text.len(), text.len()) } else { (at, 0) };
            let window = Window { text: &text, stop: end, more: false, syntax: &DefaultSyntaxLookup, point: 0, quit: &|| false };
            let mut search = Search::default();
            let r = match search.find(&pattern, window, at, last) {
                Ok(Some(found)) => search.registers(found),
                Ok(None) => break,
                Err(Stop::GaveUp(_)) => { overflow = true; break }
                Err(why) => unreachable!("a whole text and no quit: {why:?}"),
            };
            for (s, e) in r.start.iter().zip(&r.end) {
                sum = sum.wrapping_mul(31).wrapping_add((s * 7 + e).cast_unsigned());
            }
            let (s, e) = (usize::try_from(r.start[0])?, usize::try_from(r.end[0])?);
            if forward {
                at = if e > s { e } else { e + 1 };
                while at < text.len() && text[at] & 0xC0 == 0x80 { at += 1; }
                if at > text.len() { break; }
            } else {
                if s == 0 { break; }
                at = s - 1;
                while text[at] & 0xC0 == 0x80 { at -= 1; }
            }
        } }
        sum = sum.wrapping_mul(31).wrapping_add(u64::from(overflow));
        if each { println!("{n} {sum}{}", if overflow { " overflow" } else { "" }); }
    }
    if !each { println!("{sum}"); }
    Ok(())
}
