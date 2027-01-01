//! Bibliography primitives. Only a page, one entry or the requested
//! diagnostics cross the heap boundary.
use super::{Fault, Integer, Leaf, Out, Value, checked_fixnum};
use super::leaf::references::Content;
pub(crate) use super::leaf::references::References;
use romacs_core::bib::{Bibliography, Entry};

// MODE nil only observes the last publication. refresh checks the file,
// poll collects its ticket. BUFFER is the visiting buffer or nil.
defsubr! { name = "romacs--references-sync", gnu = "romacs:references", effect = Global,
fn references_sync(cx, file: Value, buffer: Value, mode: Value) {
    cx.reference_sync(file, buffer, mode)
}}

// Return an alist for KEY (string or ordinal), preserving TeX if RAW.
defsubr! { name = "romacs--references-entry", gnu = "romacs:references", effect = Reads,
fn references_entry(cx, file: Value, revision: Value, key: Value, raw: Value) {
    let source = cx.reference_content(file, revision)?;
    let Some(Content::Bib(book)) = source.as_deref() else { return Ok(Value::NIL) };
    let index = if let Some(i) = key.integer_value() {
        usize::try_from(i).ok()
    } else {
        book.lookup(&cx.string_text(key)?)
    };
    let Some(entry) = index.and_then(|i| book.entries.get(i)) else { return Ok(Value::NIL) };
    let pairs = book.fields(entry, raw != Value::NIL).into_iter().map(|(name, value)| {
        let field = cx.intern(&name);
        let text = cx.string(&value);
        cx.cons(field, text)
    }).collect::<Vec<_>>();
    Ok(cx.list(&pairs))
}}

// File diagnostics as line numbers, or the source text for the CSL reader.
defsubr! { name = "romacs--references-source", gnu = "romacs:references", effect = Reads,
fn references_source(cx, file: Value, revision: Value) {
    match cx.reference_content(file, revision)?.as_deref() {
        Some(Content::Bib(book)) => {
            let broken = cx.reference_broken(file)?;
            let problems = if broken.is_empty() { book.problems.as_slice() } else { broken };
            let lines = problems.iter().copied().map(checked_fixnum).collect::<Result<Vec<_>, _>>()?;
            Ok(cx.list(&lines))
        }
        Some(Content::Json(text)) => Ok(cx.string(text)),
        None => Ok(Value::NIL),
    }
}}

struct Row {
    author: String,
    title: String,
    year: String,
}

impl Row {
    fn new(book: &Bibliography, entry: &Entry) -> Self {
        let author = book.field(entry, "author").or_else(|| book.field(entry, "editor")).unwrap_or_default();
        let year = book.field(entry, "year").or_else(|| {
            let date = book.field(entry, "date")?;
            date.get(..4).filter(|s| s.bytes().all(|c| c.is_ascii_digit())).map(str::to_owned)
        }).unwrap_or_default();
        Self { author, year, title: book.field(entry, "title").unwrap_or_default() }
    }

    fn matches(&self, key: &str, query: &str) -> bool {
        if query.is_empty() { return true; }
        let text = format!("{key} {} {} {}", self.author, self.year, self.title).to_lowercase();
        query.split_whitespace().all(|word| text.contains(word))
    }

    fn value(&self, cx: &mut Leaf<'_>, file: Value, revision: Value, index: usize, entry: &Entry) -> Out {
        let id = cx.list(&[file, revision, checked_fixnum(index)?]);
        let key = cx.string(&entry.key);
        let kind = cx.string(&entry.kind);
        let author = cx.string(&self.author);
        let year = cx.string(&self.year);
        let title = cx.string(&self.title);
        Ok(cx.plist(&[(":id", id), (":key", key), (":type", kind), (":author", author),
            (":year", year), (":title", title), (":file", file), (":line", checked_fixnum(entry.line)?)]))
    }
}

// Return (NEXT . ROWS). Bound work even for a query matching nothing.
defsubr! { name = "romacs--references-page", gnu = "romacs:references", effect = Reads,
fn references_page(cx, file: Value, revision: Value, start: Integer, query: Value; optional unique: Value) {
    let source = cx.reference_content(file, revision)?;
    let Some(Content::Bib(book)) = source.as_deref() else { return Ok(Value::NIL) };
    let first = usize::try_from(start.0).map_err(|_| Fault::Error("Negative bibliography cursor".into()))?;
    let end = first.saturating_add(64).min(book.entries.len());
    let query = cx.string_text(query)?.to_lowercase();
    let mut rows = Vec::new();
    for index in first..end {
        let entry = &book.entries[index];
        if unique != Value::NIL && book.lookup(&entry.key) != Some(index) { continue; }
        let row = Row::new(book, entry);
        if row.matches(&entry.key, &query) {
            rows.push(row.value(cx, file, revision, index, entry)?);
        }
    }
    let next = if end < book.entries.len() { checked_fixnum(end)? } else { Value::NIL };
    let page = cx.list(&rows);
    Ok(cx.cons(next, page))
}}

// Explicit enumeration, or only possible spelling corrections when KEY
// is supplied. Avoid allocating every key just to highlight a typo.
defsubr! { name = "romacs--references-keys", gnu = "romacs:references", effect = Reads,
fn references_keys(cx, file: Value, revision: Value, key: Value, distance: Integer) {
    let source = cx.reference_content(file, revision)?;
    let Some(Content::Bib(book)) = source.as_deref() else { return Ok(Value::NIL) };
    let needle = if key == Value::NIL { String::new() } else { cx.string_text(key)? };
    let limit = usize::try_from(distance.0).unwrap_or_default();
    let mut keys = Vec::new();
    for (i, entry) in book.entries.iter().enumerate() {
        if i % 256 == 0 { cx.quittable(Leaf::native_poll)?; }
        if !needle.is_empty() && needle.len() <= 64 && needle.is_ascii() && entry.key.is_ascii()
            && (needle.len().abs_diff(entry.key.len()) > limit ||
                super::fns_distance::myers_single_u8(needle.as_bytes(), entry.key.as_bytes()) > limit) {
            continue;
        }
        if book.lookup(&entry.key) == Some(i) { keys.push(cx.string(&entry.key)); }
    }
    Ok(cx.list(&keys))
}}
