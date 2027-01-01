//! Org exports raw, whitespace-normalized fields. Human-readable rows also
//! follow crossrefs, put given names first and compose TeX accents.
use super::{Bibliography, Entry, Reader};
use std::ops::Range;

impl Bibliography {
    fn value(&self, span: Range<usize>) -> String {
        let mut output = String::new();
        self.expand(span, &mut output, &mut 4096, 0);
        output.split_whitespace().collect::<Vec<_>>().join(" ")
    }

    fn expand(&self, span: Range<usize>, output: &mut String, budget: &mut usize, depth: usize) {
        let mut reader = Reader {
            bytes: &self.bytes,
            i: span.start,
            latin1: self.latin1,
        };
        while reader.i < span.end && *budget > 0 {
            *budget -= 1;
            let bare = !matches!(reader.peek(), Some(b'{' | b'"'));
            let Some(piece) = reader.piece() else { break };
            let text = reader.text(piece);
            if bare
                && depth < 32
                && let Some(value) = self.strings.get(&text.to_ascii_lowercase())
            {
                self.expand(value.clone(), output, budget, depth + 1);
            } else {
                output.push_str(&text);
            }
            if reader.peek() != Some(b'#') {
                break;
            }
            reader.i += 1;
        }
    }

    fn parents<'a>(&'a self, entry: &'a Entry) -> impl Iterator<Item = &'a Entry> {
        std::iter::successors(Some(entry), |item| {
            let field = item.fields.iter().find(|f| f.name == "crossref")?;
            self.entries
                .get(self.lookup(&self.value(field.value.clone()))?)
        })
        .take(32)
    }

    /// Resolve just one display field, preferring the child over its parent.
    #[must_use]
    pub fn field(&self, entry: &Entry, name: &str) -> Option<String> {
        self.parents(entry).find_map(|e| {
            let f = e.fields.iter().find(|f| f.name == name)?;
            Some(display(name, &self.value(f.value.clone())))
        })
    }

    /// All fields for a single entry. Raw preserves TeX for Org's backend.
    #[must_use]
    pub fn fields(&self, entry: &Entry, raw: bool) -> Vec<(String, String)> {
        let mut fields = vec![
            ("type".into(), entry.kind.clone()),
            ("id".into(), entry.key.clone()),
        ];
        for e in self.parents(entry) {
            for field in &e.fields {
                if !raw && fields.iter().any(|(name, _)| name == &field.name) {
                    continue;
                }
                let text = self.value(field.value.clone());
                fields.push((
                    field.name.clone(),
                    if raw {
                        text
                    } else {
                        display(&field.name, &text)
                    },
                ));
            }
            if raw {
                break;
            }
        }
        fields
    }
}

fn display(name: &str, value: &str) -> String {
    if !matches!(name, "author" | "editor") {
        return tex(value);
    }
    let mut names = vec![];
    let mut depth = 0usize;
    let mut start = 0;
    for (i, c) in value.char_indices() {
        match c {
            '{' => depth += 1,
            '}' => depth = depth.saturating_sub(1),
            ' ' if i >= start && depth == 0 && value[i..].starts_with(" and ") => {
                names.push(person(&value[start..i]));
                start = i + 5;
            }
            _ => {}
        }
    }
    names.push(person(&value[start..]));
    names.join(" and ")
}

fn person(text: &str) -> String {
    if text.starts_with('{') && text.ends_with('}') {
        return tex(text);
    }
    let mut parts = text.splitn(3, ',').map(str::trim);
    match (parts.next(), parts.next(), parts.next()) {
        (Some(last), Some(first), None) => tex(&format!("{first} {last}")),
        (Some(last), Some(suffix), Some(first)) => tex(&format!("{first} {last}, {suffix}")),
        _ => tex(text),
    }
}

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

fn tex(text: &str) -> String {
    let mut chars = text.chars().peekable();
    let mut out = String::new();
    while let Some(c) = chars.next() {
        match c {
            '{' | '}' => continue,
            '\\' => {}
            _ => {
                out.push(c);
                continue;
            }
        }
        let Some(&next) = chars.peek() else {
            out.push(c);
            break;
        };
        if matches!(next, '&' | '%' | '_' | '#' | '$' | '{' | '}') {
            out.push(next);
            chars.next();
            continue;
        }
        let Some(mark) = combining_mark(next) else {
            out.push(c);
            continue;
        };
        let mut rest = chars.clone();
        rest.next();
        if next.is_alphabetic() && rest.peek().is_some_and(|x| x.is_alphabetic()) {
            out.push(c);
            continue;
        }
        rest.next_if_eq(&' ');
        rest.next_if_eq(&'{');
        if let Some(base) = rest.next() {
            out.push(base);
            out.push(mark);
            chars = rest;
        }
    }
    icu_normalizer::ComposingNormalizerBorrowed::new_nfc()
        .normalize(&out)
        .into_owned()
}
