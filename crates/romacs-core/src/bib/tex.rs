fn combining_mark(command: char) -> Option<char> {
    Some(match command {
        '"' => '\u{308}',
        '\'' => '\u{301}',
        '\x60' => '\u{300}',
        '^' => '\u{302}',
        '~' => '\u{303}',
        '=' => '\u{304}',
        '.' => '\u{307}',
        'c' => '\u{327}',
        'v' => '\u{30c}',
        'u' => '\u{306}',
        'H' => '\u{30b}',
        'r' => '\u{30a}',
        _ => return None,
    })
}

fn command(chars: &mut std::iter::Peekable<std::str::Chars<'_>>, out: &mut String) {
    let Some(next) = chars.next() else {
        out.push('\\');
        return;
    };
    if matches!(next, '&' | '%' | '_' | '#' | '$' | '{' | '}') {
        out.push(next);
    } else if next.is_ascii_alphabetic() && chars.peek().is_some_and(char::is_ascii_alphabetic)
        || matches!(next, 'o' | 'O' | 'i' | 'l' | 'L')
    {
        let mut word = String::from(next);
        while let Some(c) = chars.next_if(char::is_ascii_alphabetic) {
            word.push(c);
        }
        match word.as_str() {
            "AA" => out.push('Å'),
            "aa" => out.push('å'),
            "ss" => out.push('ß'),
            "O" => out.push('Ø'),
            "o" => out.push('ø'),
            "i" => out.push('ı'),
            "ae" => out.push('æ'),
            "AE" => out.push('Æ'),
            "oe" => out.push('œ'),
            "OE" => out.push('Œ'),
            "l" => out.push('ł'),
            "L" => out.push('Ł'),
            _ => {
                out.push('\\');
                out.push_str(&word);
            }
        }
    } else if let Some(mark) = combining_mark(next) {
        chars.next_if_eq(&' ');
        chars.next_if_eq(&'{');
        match chars.next() {
            Some('}') | None => out.push(next),
            Some(base) => {
                if base == '\\' && chars.next_if_eq(&'i').is_some() {
                    out.push('i');
                } else {
                    out.push(base);
                }
                out.push(mark);
            }
        }
    } else {
        out.push('\\');
        out.push(next);
    }
}

pub(super) fn tex(text: &str) -> String {
    let mut chars = text.chars().peekable();
    let mut out = String::new();
    while let Some(c) = chars.next() {
        match c {
            '{' | '}' => {}
            '\\' => command(&mut chars, &mut out),
            _ => out.push(c),
        }
    }
    icu_normalizer::ComposingNormalizerBorrowed::new_nfc()
        .normalize(&out)
        .into_owned()
}
