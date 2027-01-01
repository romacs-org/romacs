//! Read-only bibliography index. Locations are byte offsets in the original
//! input (including CRLF), never character positions in a visiting buffer.
use std::collections::HashMap;
use std::ops::Range;

mod resolve;
#[cfg(test)]
mod tests;

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Dialect {
    BibTex,
    BibLatex,
}

pub struct Entry {
    pub key: String,
    pub kind: String,
    pub span: Range<usize>,
    pub line: usize,
    fields: Vec<Field>,
}

struct Field {
    name: String,
    value: Range<usize>,
}

pub struct Bibliography {
    bytes: Vec<u8>,
    latin1: bool,
    strings: HashMap<String, Range<usize>>,
    keys: HashMap<String, usize>,
    pub entries: Vec<Entry>,
    /// One-based starting lines of entries that could not be read.
    pub problems: Vec<usize>,
}

impl Bibliography {
    /// Index entries, leaving field contents in place until requested.
    #[must_use]
    pub fn parse(bytes: Vec<u8>, dialect: Dialect) -> Self {
        let latin1 = std::str::from_utf8(&bytes).is_err();
        let mut book = Self {
            bytes,
            latin1,
            strings: HashMap::new(),
            keys: HashMap::new(),
            entries: vec![],
            problems: vec![],
        };
        let mut pos = 0;
        let mut line = 1;
        while let Some(offset) = memchr::memchr(b'@', &book.bytes[pos..]) {
            let at = pos + offset;
            line += lines(&book.bytes[pos..at]);
            let mut reader = Reader {
                bytes: &book.bytes,
                i: at + 1,
                latin1,
            };
            match reader.entry(at, line) {
                Some(entry) => {
                    if entry.kind.eq_ignore_ascii_case("string") {
                        for field in entry.fields {
                            book.strings.insert(field.name, field.value);
                        }
                    } else if dialect.accepts(&entry.kind) {
                        book.keys.insert(entry.key.clone(), book.entries.len());
                        book.entries.push(entry);
                    }
                    pos = reader.i;
                }
                None => {
                    // Only resynchronise after the entire entry failed.
                    // A line starting with @ inside balanced text is data.
                    if book.bytes[at..reader.i.min(book.bytes.len())]
                        .iter()
                        .any(|c| matches!(c, b'{' | b'('))
                    {
                        book.problems.push(line);
                    }
                    pos = next_line(&book.bytes, at);
                }
            }
            line += lines(&book.bytes[at..pos]);
        }
        book
    }

    /// The last definition wins for Org. Rows still enumerate every entry.
    #[must_use]
    pub fn lookup(&self, key: &str) -> Option<usize> {
        self.keys.get(key).copied()
    }
}

fn lines(bytes: &[u8]) -> usize {
    memchr::memchr_iter(b'\n', bytes).count()
}

fn next_line(bytes: &[u8], at: usize) -> usize {
    memchr::memchr(b'\n', &bytes[at..]).map_or(bytes.len(), |n| at + n + 1)
}

impl Dialect {
    // Default entry sets of bibtex-entry-alist, including Conference.
    fn accepts(self, kind: &str) -> bool {
        match kind.to_ascii_lowercase().as_str() {
            "article" | "book" | "booklet" | "conference" | "inbook" | "incollection"
            | "inproceedings" | "manual" | "mastersthesis" | "misc" | "phdthesis"
            | "proceedings" | "techreport" | "unpublished" => true,
            "mvbook" | "bookinbook" | "suppbook" | "collection" | "mvcollection"
            | "suppcollection" | "dataset" | "online" | "patent" | "periodical"
            | "suppperiodical" | "mvproceedings" | "reference" | "mvreference" | "inreference"
            | "report" | "software" | "thesis" => self == Self::BibLatex,
            _ => false,
        }
    }
}

struct Reader<'a> {
    bytes: &'a [u8],
    i: usize,
    latin1: bool,
}

impl Reader<'_> {
    fn text(&self, span: Range<usize>) -> String {
        let bytes = &self.bytes[span];
        if self.latin1 {
            bytes.iter().copied().map(char::from).collect()
        } else {
            String::from_utf8_lossy(bytes).into_owned()
        }
    }

    fn peek(&mut self) -> Option<u8> {
        while self.bytes.get(self.i).is_some_and(u8::is_ascii_whitespace) {
            self.i += 1;
        }
        self.bytes.get(self.i).copied()
    }

    fn name(&mut self) -> Option<Range<usize>> {
        let start = self.i;
        while self
            .bytes
            .get(self.i)
            .is_some_and(|c| !c.is_ascii_whitespace() && !b"{}(),=#\"".contains(c))
        {
            self.i += 1;
        }
        (self.i != start).then_some(start..self.i)
    }

    fn entry(&mut self, at: usize, line: usize) -> Option<Entry> {
        let name = self.name()?;
        let kind = self.text(name);
        let close = match self.peek()? {
            b'{' => b'}',
            b'(' => b')',
            _ => return None,
        };
        self.i += 1;
        let mut entry = Entry {
            kind,
            line,
            span: at..at,
            key: String::new(),
            fields: vec![],
        };
        if entry.kind.eq_ignore_ascii_case("comment") || entry.kind.eq_ignore_ascii_case("preamble")
        {
            self.balanced(close)?;
        } else {
            if !entry.kind.eq_ignore_ascii_case("string") {
                self.peek()?;
                let key = self.name()?;
                entry.key = self.text(key);
                if self.peek()? != close {
                    if self.peek()? != b',' {
                        return None;
                    }
                    self.i += 1;
                }
            }
            while self.peek()? != close {
                if self.bytes[self.i] == b'%' {
                    self.i = next_line(self.bytes, self.i);
                    continue;
                }
                entry.fields.push(self.field()?);
                if self.peek()? == b',' {
                    self.i += 1;
                } else if self.peek()? != close {
                    return None;
                }
            }
            self.i += 1;
        }
        entry.span.end = self.i;
        Some(entry)
    }

    fn field(&mut self) -> Option<Field> {
        let span = self.name()?;
        let name = self.text(span);
        if self.peek()? != b'=' {
            return None;
        }
        self.i += 1;
        self.peek()?;
        let start = self.i;
        loop {
            self.piece()?;
            let end = self.i;
            if self.peek()? != b'#' {
                let name = name
                    .strip_prefix("OPT")
                    .or_else(|| name.strip_prefix("ALT"))
                    .unwrap_or(&name);
                return Some(Field {
                    name: name.to_ascii_lowercase(),
                    value: start..end,
                });
            }
            self.i += 1;
            self.peek()?;
        }
    }

    fn piece(&mut self) -> Option<Range<usize>> {
        let close = match *self.bytes.get(self.i)? {
            b'{' => b'}',
            b'"' => b'"',
            _ => return self.name(),
        };
        self.i += 1;
        let start = self.i;
        self.balanced(close)?;
        Some(start..self.i - 1)
    }

    fn balanced(&mut self, close: u8) -> Option<()> {
        let mut depth = 0usize;
        loop {
            let c = *self.bytes.get(self.i)?;
            self.i += 1;
            match c {
                b'\\' => self.i += 1,
                b'{' => depth += 1,
                c if c == close && depth == 0 => return Some(()),
                b'}' => depth = depth.checked_sub(1)?,
                _ => {}
            }
        }
    }
}
