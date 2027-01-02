//! Bibliography primitives. Only a page, one entry or the requested
//! diagnostics cross the heap boundary.
use super::{Fault, Integer, Leaf, Out, Value, checked_fixnum};
use super::leaf::references::Content;
pub(crate) use super::leaf::references::References;
use romacs_core::fzf::{self, Corpus};
use romacs_core::bib::{Bibliography, Entry};

// Observe the last publication without collecting or starting any work.
defsubr! { name = "romacs--references-state", gnu = "romacs:references", effect = Global,
fn references_state(cx, file: Value, buffer: Value) {
    cx.reference_state(file, buffer)
}}

// MODE nil parks. Poll and refresh share one job without waiting.
// Return nil, an error, a (request . stamp) to decode or t to retry after eviction.
defsubr! { name = "romacs--references-read", gnu = "romacs:references", effect = Global,
fn references_read(cx, file: Value, asked: Integer, buffer: Value, coding: Value, stamp: Value, mode: Value) -> Next {
    cx.reference_read(file, asked.0, buffer, coding, stamp, mode)
}}

// Finish REQUEST with TEXT, a decoded buffer or an error message.
defsubr! { name = "romacs--references-decoded", gnu = "romacs:references", effect = Global,
fn references_decoded(cx, file: Value, asked: Integer, stamp: Value, text: Value; optional fallback: Value, background: Value) -> Next {
    cx.reference_decoded(file, asked.0, stamp, text, fallback != Value::NIL, background != Value::NIL)
}}

// Return the files evicted so Lisp can discard their CSL tables too.
defsubr! { name = "romacs--references-trim", gnu = "romacs:references", effect = Global,
fn references_trim(cx, bytes: Integer, idle: Integer) {
    cx.reference_trim(usize::try_from(bytes.0).unwrap_or_default(), idle.0.unsigned_abs())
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
fn references_source(cx, file: Value, revision: Value; optional damaged: Value) {
    let source = cx.reference_content(file, revision)?;
    let mut problems = cx.reference_problems(file, damaged != Value::NIL)?;
    if damaged == Value::NIL && problems.is_empty() {
        match source.as_deref() {
            Some(Content::Bib(book)) => problems = &book.problems,
            Some(Content::Json(text)) => return Ok(cx.string(text)),
            None => return Ok(Value::NIL),
        }
    }
    let lines = problems.iter().copied().map(checked_fixnum).collect::<Result<Vec<_>, _>>()?;
    Ok(cx.list(&lines))
}}

struct Row {
    author: String,
    title: String,
    year: String,
}

impl Row {
    fn new(book: &Bibliography, entry: &Entry) -> Self {
        let author = book.field(entry, "author").or_else(|| book.field(entry, "editor")).unwrap_or_default();
        let year = book.year(entry).unwrap_or_default();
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
fn references_page(cx, file: Value, revision: Value, start: Integer, query: Value) {
    let source = cx.reference_content(file, revision)?;
    let Some(Content::Bib(book)) = source.as_deref() else { return Ok(Value::NIL) };
    let first = usize::try_from(start.0).map_err(|_| Fault::Error("Negative bibliography cursor".into()))?;
    let end = first.saturating_add(64).min(book.entries.len());
    let query = cx.string_text(query)?.to_lowercase();
    let mut rows = Vec::new();
    for index in first..end {
        let entry = &book.entries[index];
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
        if !super::fns_distance::possible_match(&needle, &entry.key, limit) { continue; }
        if book.lookup(&entry.key) == Some(i) { keys.push(cx.string(&entry.key)); }
    }
    Ok(cx.list(&keys))
}}

// Build only on completion's first request for this revision. Corpus indices
// are file ordinals so a match can be turned into a row without a second map.
fn build_corpus(content: &Content, stop: crate::worker_jobs::Stop<'_>) -> Option<Corpus> {
    let Content::Bib(book) = content else { return None };
    let mut corpus = Corpus::default();
    let mut accents = fzf::Folded::default();
    for entry in &book.entries {
        if stop() { return None; }
        let Row { author, year, title } = Row::new(book, entry);
        let text = format!("{author} {year} {title}  [{}]", entry.key);
        corpus.original.extend(text.chars().map(u32::from));
        corpus.folded.extend(text.chars().map(lower));
        if !text.is_ascii() {
            corpus.strip(Some((&mut accents, |code| char::from_u32(code).map(lower).ok_or(())))).ok()?;
        }
        corpus.end();
        corpus.classify();
    }
    Some(corpus)
}

fn lower(ch: char) -> u32 {
    u32::from(ch.to_lowercase().next().unwrap_or(ch))
}

// Start or collect the background completion index. Nil means still building.
defsubr! { name = "romacs--references-prepare", gnu = "romacs:references", effect = Global,
fn references_prepare(cx, file: Value, revision: Value) {
    let Some(content) = cx.reference_content(file, revision)? else { return Ok(Value::TRUE) };
    Ok(Value::from_bool(cx.reference_index(file, content, build_corpus)?.is_some()))
}}

// Rank the full revision before projecting only the first page into Lisp.
defsubr! { name = "romacs--references-search", gnu = "romacs:references", effect = Reads,
fn references_search(cx, file: Value, revision: Value, query: Value, exact: Value) {
    cx.quittable(|cx| {
        let Some(content) = cx.reference_content(file, revision)? else { return Ok(Value::NIL) };
        let Content::Bib(book) = content.as_ref() else { return Ok(Value::NIL) };
        let corpus = cx.reference_index(file, content.clone(), build_corpus)?
            .ok_or_else(|| Fault::Error("Bibliography index pending".into()))?;
        let key = book.lookup(&cx.string_text(query)?);
        let mode = if exact == Value::NIL { fzf::Mode::Fuzzy } else { fzf::Mode::Exact };
        let (query, _) = cx.fzf_query(query, Value::TRUE, mode)?;
        let stop = cx.native_stop();
        let Some(order) = fzf::rank(&query, &corpus, Some(2000), &|| stop.due()) else {
            cx.native_poll()?;
            return Err(Fault::Error("Bibliography search interrupted".into()));
        };
        let mut rows = Vec::new();
        for index in key.into_iter().chain(order.into_iter().filter(|&i| Some(i) != key)) {
            let entry = &book.entries[index];
            if book.lookup(&entry.key) != Some(index) { continue; }
            rows.push(Row::new(book, entry).value(cx, file, revision, index, entry)?);
            if rows.len() == 64 { break; }
        }
        Ok(cx.list(&rows))
    })
}}
