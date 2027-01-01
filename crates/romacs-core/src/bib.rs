//! Read-only bibliography index. Locations are byte offsets in the original
//! input (including CRLF), never character positions in a visiting buffer.
use std::collections::HashMap;
use std::ops::Range;

mod resolve;
mod scan;
mod tex;
use scan::Reader;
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
    strings: HashMap<String, Range<usize>>,
    keys: HashMap<String, usize>,
    pub entries: Vec<Entry>,
    /// One-based starting lines of entries that could not be read.
    pub problems: Vec<usize>,
}

impl Bibliography {
    /// Index UTF-8 bytes, leaving field contents in place until requested.
    /// Invalid input must be decoded by the host before indexing.
    #[must_use]
    pub fn parse(bytes: Vec<u8>, dialect: Dialect) -> Self {
        let mut book = Self::empty(bytes);
        book.index(dialect, &|| false);
        book
    }

    fn empty(bytes: Vec<u8>) -> Self {
        Self {
            bytes,
            strings: HashMap::new(),
            keys: HashMap::new(),
            entries: vec![],
            problems: vec![],
        }
    }

    /// Return no partial index if a newer request cancelled this read.
    #[must_use]
    pub fn parse_until(bytes: Vec<u8>, dialect: Dialect, stop: &dyn Fn() -> bool) -> Option<Self> {
        let mut book = Self::empty(bytes);
        book.index(dialect, stop);
        (!stop()).then_some(book)
    }

    fn index(&mut self, dialect: Dialect, stop: &dyn Fn() -> bool) {
        if std::str::from_utf8(&self.bytes).is_err() {
            self.problems.push(1);
            return;
        }
        let mut pos = if self.bytes.starts_with(b"\xef\xbb\xbf") {
            3
        } else {
            0
        };
        let mut line = 1;
        let mut braces = None;
        while pos < self.bytes.len() && !stop() {
            let at = pos;
            while matches!(self.bytes.get(pos), Some(b' ' | b'\t' | b'\r')) {
                pos += 1;
            }
            if self.bytes.get(pos) != Some(&b'@') {
                pos = next_line(&self.bytes, pos);
            } else {
                let mut reader = Reader::new(&self.bytes, pos + 1, braces.as_ref(), stop);
                if let Some(entry) = reader.entry(pos, line) {
                    pos = reader.i;
                    if reader.missing_comma {
                        self.problems.push(line);
                    }
                    self.record(entry, dialect);
                } else {
                    self.problems.push(line);
                    // Repeated unclosed fields must not each rescan to EOF.
                    if reader.i >= self.bytes.len() && braces.is_none() {
                        braces = Some(scan::pairs(&self.bytes, stop));
                    }
                    pos = next_line(&self.bytes, pos);
                }
            }
            line += lines(&self.bytes[at..pos]);
        }
    }

    fn record(&mut self, entry: Entry, dialect: Dialect) {
        if entry.kind.eq_ignore_ascii_case("string") {
            for field in entry.fields {
                self.strings.insert(field.name, field.value);
            }
        } else if dialect.accepts(&entry.kind) {
            self.keys.insert(entry.key.clone(), self.entries.len());
            self.entries.push(entry);
        } else if !entry.kind.eq_ignore_ascii_case("comment")
            && !entry.kind.eq_ignore_ascii_case("preamble")
        {
            self.problems.push(entry.line);
        }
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
