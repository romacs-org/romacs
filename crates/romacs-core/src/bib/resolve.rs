//! Org exports raw, whitespace-normalized fields. Human-readable rows also
//! follow crossrefs and compose TeX accents, preserving name order.
use super::tex::tex;
use super::{Bibliography, Entry, Reader};
use std::ops::Range;

impl Bibliography {
    fn value(&self, span: Range<usize>) -> String {
        let mut output = String::new();
        self.expand(span, &mut output, &mut 4096, 0);
        output.split_whitespace().collect::<Vec<_>>().join(" ")
    }

    fn expand(&self, span: Range<usize>, output: &mut String, budget: &mut usize, depth: usize) {
        let mut reader = Reader::new(&self.bytes, span.start, None, &|| false);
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
            } else if bare && let Some(month) = month(&text) {
                output.push_str(month);
            } else {
                output.push_str(&text);
            }
            if reader.peek() != Some(b'#') {
                break;
            }
            reader.i += 1;
        }
    }

    pub(super) fn parents<'a>(&'a self, entry: &'a Entry) -> impl Iterator<Item = &'a Entry> {
        let mut visited = Vec::new();
        std::iter::successors(Some(entry), move |item| {
            visited.push(item.span.start);
            let field = item.fields.iter().find(|f| f.name == "crossref")?;
            self.entries
                .get(self.lookup(&self.value(field.value.clone()))?)
                .filter(|parent| !visited.contains(&parent.span.start))
        })
        .take(32)
    }

    /// Resolve just one display field, preferring the child over its parent.
    #[must_use]
    pub fn field(&self, entry: &Entry, name: &str) -> Option<String> {
        self.parents(entry).find_map(|e| {
            let f = e.fields.iter().find(|f| f.name == name)?;
            Some(tex(&self.value(f.value.clone())))
        })
    }

    /// Prefer a local date over a year inherited through crossref.
    #[must_use]
    pub fn year(&self, entry: &Entry) -> Option<String> {
        self.parents(entry).find_map(|e| {
            let local = |name| {
                e.fields
                    .iter()
                    .find(|f| f.name == name)
                    .map(|f| self.value(f.value.clone()))
            };
            local("year").or_else(|| {
                let date = local("date")?;
                date.get(..4)
                    .filter(|s| s.bytes().all(|c| c.is_ascii_digit()))
                    .map(str::to_owned)
            })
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
                fields.push((field.name.clone(), if raw { text } else { tex(&text) }));
            }
            if raw {
                break;
            }
        }
        fields
    }
}

fn month(name: &str) -> Option<&'static str> {
    const MONTHS: [&str; 12] = [
        "January",
        "February",
        "March",
        "April",
        "May",
        "June",
        "July",
        "August",
        "September",
        "October",
        "November",
        "December",
    ];
    (name.len() == 3).then(|| {
        MONTHS
            .into_iter()
            .find(|m| m[..3].eq_ignore_ascii_case(name))
    })?
}
