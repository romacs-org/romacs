//! Scan one entry. A failed parse resumes only at a physical line boundary.
use super::{Entry, Field, HashMap, Range, next_line};

/// Delimiter matches used only after a failed scan to EOF.
pub(super) fn pairs(bytes: &[u8], stop: &dyn Fn() -> bool) -> HashMap<usize, usize> {
    let mut stack = Vec::new();
    let mut parens = Vec::new();
    let mut result = HashMap::new();
    let mut escaped = false;
    for (i, &c) in bytes.iter().enumerate() {
        if i.is_multiple_of(16384) && stop() {
            break;
        }
        if escaped {
            escaped = false;
            continue;
        }
        match c {
            b'\\' => escaped = true,
            b'{' => stack.push(i),
            // A parenthesized comment ends at the first unbraced ')'.
            b'(' => parens.push((stack.len(), i)),
            b')' | b'}' => {
                while let Some(&(depth, start)) = parens.last() {
                    if depth != stack.len() {
                        break;
                    }
                    parens.pop();
                    if c == b')' {
                        result.insert(start, i + 1);
                    }
                }
                if c == b'}'
                    && let Some(start) = stack.pop()
                {
                    result.insert(start, i + 1);
                }
            }
            _ => {}
        }
    }
    result
}

pub(super) struct Reader<'a> {
    bytes: &'a [u8],
    pub(super) i: usize,
    pub(super) missing_comma: bool,
    braces: Option<&'a HashMap<usize, usize>>,
    stop: &'a dyn Fn() -> bool,
}

impl<'a> Reader<'a> {
    pub(super) fn new(
        bytes: &'a [u8],
        i: usize,
        braces: Option<&'a HashMap<usize, usize>>,
        stop: &'a dyn Fn() -> bool,
    ) -> Self {
        Self {
            bytes,
            i,
            braces,
            stop,
            missing_comma: false,
        }
    }

    pub(super) fn text(&self, span: Range<usize>) -> String {
        String::from_utf8_lossy(&self.bytes[span]).into_owned()
    }

    fn key(&mut self, close: u8) -> Option<String> {
        self.peek()?;
        let start = self.i;
        while let Some(&c) = self.bytes.get(self.i) {
            if c.is_ascii_whitespace() || c == b',' || c == close {
                break;
            }
            // An opener on the next line belongs to recovery. Keep @ in
            // ordinary keys and parentheses in braced DOI keys.
            if matches!(c, b'{' | b'}') || (c == b'(' && self.bytes[start] == b'@') {
                return None;
            }
            self.i += 1;
        }
        (start != self.i).then(|| self.text(start..self.i))
    }

    pub(super) fn peek(&mut self) -> Option<u8> {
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

    pub(super) fn entry(&mut self, at: usize, line: usize) -> Option<Entry> {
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
                entry.key = self.key(close)?;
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
                    self.missing_comma = true;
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

    pub(super) fn piece(&mut self) -> Option<Range<usize>> {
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
        if matches!(close, b'}' | b')')
            && let Some(map) = self.braces
        {
            self.i = *map.get(&(self.i - 1))?;
            return Some(());
        }
        let mut depth = 0usize;
        loop {
            if self.i.is_multiple_of(16384) && (self.stop)() {
                return None;
            }
            let c = *self.bytes.get(self.i)?;
            self.i += 1;
            match c {
                b'\\' => self.i += 1,
                b'{' if self.braces.is_some() => self.i = *self.braces?.get(&(self.i - 1))?,
                b'{' => depth += 1,
                c if c == close && depth == 0 => return Some(()),
                b'}' => depth = depth.checked_sub(1)?,
                _ => {}
            }
        }
    }
}
