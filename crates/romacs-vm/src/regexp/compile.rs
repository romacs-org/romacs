//! Patterns compiled through the cache (search.c `compile_pattern`), and
//! `search-spaces-regexp`: GNU's regex compiler reads that string's
//! regexp in place of each run of spaces in a pattern (regex-emacs.c
//! `regex_compile`, `case ' '`), so here the pattern's text is expanded likewise
//! before it is compiled. The cache holds each pattern by the text it
//! compiled, which then names the variable's value too, as GNU keys its
//! cache by it; a lookup by a pattern's own text steps aside while the
//! expansion could change it (`unexpanded_pattern`).
use super::{CachedPattern, Fault, PatternId, SearchResult, Translation, search::Subject, syntax};
use crate::{Value, Vm, lstring::OwnedStr};
use romacs_regex::{self as regex, EmacsStr, EmacsText};

pub(super) struct Prepared {
    pub(super) id: PatternId,
    pub(super) source: Option<syntax::SyntaxSource>,
    /// `inhibit-changing-match-data` keeps the match data as it is.
    pub(super) preserve: bool,
}

impl Vm {
    /// What a search of SUBJECT for PATTERN starts with. A pattern that reads
    /// no syntax or category table needs none prepared.
    #[inline]
    pub(super) fn prepare_search(&mut self, pattern: Value, subject: Subject, posix: bool, multibyte: bool) -> SearchResult<Prepared> {
        let [folded, preserve] = self.regexp_obeys()?;
        if let Subject::Literal(_) = subject {
            return Ok(Prepared { id: self.regexp_compiled_literal(pattern, multibyte, posix, folded)?, source: None, preserve });
        }
        let (id, reads_lookup) = match self.regexp_hit(pattern, posix, translation_key(folded), Some(multibyte)) {
            Some(hit) => hit,
            None => self.regexp_missed(pattern, multibyte, posix, folded)?,
        };
        let source = if reads_lookup { Some(self.subject_syntax(subject)?) } else { None };
        Ok(Prepared { id, source, preserve })
    }
    fn subject_syntax(&mut self, subject: Subject) -> SearchResult<syntax::SyntaxSource> {
        match subject {
            Subject::String(string) => self.regexp_syntax(Some(string)),
            Subject::Buffer(index) | Subject::Literal(index) => self.regexp_syntax_of(index, None),
        }
    }
    /// PATTERN compiled, for the longest match when POSIX, with the
    /// TRANSLATION KEY names (built as TRANSLATION), its spaces read as
    /// `search-spaces-regexp` says: the cached one, or a new one cached in
    /// place of the least recently used.
    pub(super) fn regexp_pattern(&mut self, pattern: &OwnedStr, posix: bool, key: Translation,
                                 translation: impl FnOnce() -> Option<regex::CaseTranslation>)
        -> SearchResult<PatternId> {
        let spaces = self.regexp_spaces(&pattern.bytes)?;
        let expanded = spaces.map(|spaces| expand_spaces(&pattern.bytes, spaces)).transpose()
            .map_err(|message| Fault::Text("invalid-regexp", message.to_string()))?.flatten();
        let text = EmacsStr::new(expanded.as_deref().unwrap_or(&pattern.bytes), pattern.multibyte);
        self.regexp_pattern_text(text, posix, key, translation)
    }

    /// `regexp_pattern` of PATTERN's text as it is, which the cache keys.
    fn regexp_pattern_text(&mut self, pattern: EmacsStr<'_>, posix: bool, key: Translation,
                           translation: impl FnOnce() -> Option<regex::CaseTranslation>)
        -> SearchResult<PatternId> {
        let cache = &mut self.mutator_rest.regexp_cache;
        if let Some(slot) = cache.find(pattern, posix, key)
            && let Some((id, _)) = cache.touch(slot, None) {
            return Ok(id);
        }
        let run = |vm: &mut Self| {
            let armed = vm.arm_regexp_quit();
            let compiled = regex::regex_compile_lisp_with_translation(&pattern, posix, translation(), &|| armed.due());
            // One that ended leaves a press to the next poll.
            if compiled.as_ref().is_err_and(regex::RegexCompileError::is_quit) { let due = armed.end(); vm.regexp_quit(due)?; }
            compiled.map_err(|e| if e.is_quit() { Fault::Signal("quit", Vec::new()) } else { Fault::Text("invalid-regexp", e.to_string()) })
        };
        let compiled = if crate::host::inspect_enabled() { self.with_site_leaf(run) } else { run(self) }?;
        // Not the spaces of `[ \t]*`, which no value of the variable replaces.
        let spaced = pattern.emacs_bytes().contains(&b' ') && expand_spaces(pattern.emacs_bytes(), b" ") != Ok(None);
        let entry = CachedPattern { source: pattern.emacs_bytes().into(), spaced,
            multibyte: pattern.is_multibyte(), posix, translation: key,
            compiled: Box::new(compiled), used: 0, serial: 0 };
        Ok(self.mutator_rest.regexp_cache.insert(entry))
    }

    /// `search-spaces-regexp`'s text in the current buffer when it is a
    /// string (GNU's STRINGP: any other value is nil), read only for a
    /// PATTERN with a space.
    fn regexp_spaces(&mut self, pattern: &[u8]) -> SearchResult<Option<&[u8]>> {
        if !pattern.contains(&b' ') { return Ok(None); }
        let [value] = self.search_values(|slots| &mut slots.spaces)?;
        Ok(self.str_view(value).map(|view| view.bytes))
    }

    /// Look up the pattern by its own bytes only when a space cannot
    /// expand under `search-spaces-regexp` in the current buffer.
    #[inline]
    pub(super) fn unexpanded_pattern(&self, pattern: Value) -> Option<EmacsStr<'_>> {
        let view = self.str_view(pattern)?;
        let plain = !view.bytes.contains(&b' ') || self.spaces_stay();
        plain.then(|| EmacsStr::new(view.bytes, view.multibyte))
    }

    /// Whether `search-spaces-regexp` is known to replace no space in the
    /// current buffer.
    fn spaces_stay(&self) -> bool {
        self.kept_values(|slots| &slots.spaces).is_some_and(|[value]| self.str_view(value).is_none())
    }

    /// The slot of the string PATTERN's compilation: first the one the same
    /// object had last, if its text is still that one's, else by its text.
    #[inline]
    fn regexp_slot(&mut self, pattern: Value, posix: bool, key: Translation) -> Option<usize> {
        let view = self.str_view(pattern)?;
        if let Some((slot, entry)) = self.mutator_rest.regexp_cache.recent(pattern)
            && entry.is(EmacsStr::new(view.bytes, view.multibyte), posix, key)
            && (!entry.spaced || self.spaces_stay())
        {
            return Some(slot);
        }
        #[cfg(test)]
        super::note(&super::BY_TEXT, 1);
        let slot = self.mutator_rest.regexp_cache.find(self.unexpanded_pattern(pattern)?, posix, key)?;
        self.mutator_rest.regexp_cache.keep_recent(pattern, slot);
        Some(slot)
    }

    /// PATTERN's compilation if the cache has it (`PatternCache::touch`).
    #[inline]
    pub(super) fn regexp_hit(&mut self, pattern: Value, posix: bool, key: Translation, target: Option<bool>) -> Option<(PatternId, bool)> {
        let slot = self.regexp_slot(pattern, posix, key)?;
        self.mutator_rest.regexp_cache.touch(slot, target)
    }

    /// PATTERN for a search of MULTIBYTE text, for the longest match when
    /// POSIX, case-folded with the standard table when FOLDED, from the
    /// pattern cache.
    pub(super) fn regexp_compiled(
        &mut self,
        pattern: &OwnedStr,
        multibyte: bool,
        posix: bool,
        folded: bool,
    ) -> SearchResult<PatternId> {
        // The translation is built only for a pattern the cache lacks: the
        // standard one is a 256-entry table.
        let key = translation_key(folded);
        let id = self.regexp_pattern(pattern, posix, key, || folded.then(regex::CaseTranslation::standard))?;
        self.mutator_rest.regexp_cache.aim(id, multibyte)?;
        Ok(id)
    }
    /// `regexp_compiled` of the string PATTERN, which a cached pattern
    /// answers from the string's own bytes; only a miss copies them.
    pub(super) fn regexp_compiled_string(
        &mut self,
        pattern: Value,
        multibyte: bool,
        posix: bool,
        folded: bool,
    ) -> SearchResult<PatternId> {
        if let Some((id, _)) = self.regexp_hit(pattern, posix, translation_key(folded), Some(multibyte)) { return Ok(id); }
        self.regexp_missed(pattern, multibyte, posix, folded).map(|(id, _)| id)
    }
    /// PATTERN, which `regexp_hit` lacks, compiled.
    #[cold]
    fn regexp_missed(&mut self, pattern: Value, multibyte: bool, posix: bool, folded: bool) -> SearchResult<(PatternId, bool)> {
        let pattern = self.regexp_input(pattern)?;
        let id = self.regexp_compiled(&pattern, multibyte, posix, folded)?;
        Ok((id, self.mutator_rest.regexp_cache.pattern(id)?.reads_lookup()))
    }

    /// The compiled pattern that matches exactly STRING: `search_command`
    /// with RE false is the same search over STRING quoted, which matches
    /// where the literal does, with the same folding, and reads no
    /// `search-spaces-regexp` (GNU's `search_buffer_non_re`).
    pub(super) fn regexp_compiled_literal(&mut self, string: Value, multibyte: bool, posix: bool, folded: bool)
        -> SearchResult<PatternId> {
        let mut quoted = std::mem::take(&mut self.mutator_rest.regexp_cache.quoted);
        quoted.clear();
        let view = self.regexp_subject(string)?;
        for &byte in view.bytes() {
            if b"[*.\\?+^$".contains(&byte) {
                quoted.push(b'\\');
            }
            quoted.push(byte);
        }
        let pattern_multibyte = view.is_multibyte();
        let key = translation_key(folded);
        let quoted_input = EmacsStr::new(&quoted, pattern_multibyte);
        let compiled = self.regexp_pattern_text(quoted_input, posix, key, || folded.then(regex::CaseTranslation::standard))
            .and_then(|id| self.mutator_rest.regexp_cache.aim(id, multibyte).map(|()| id));
        self.mutator_rest.regexp_cache.quoted = quoted;
        compiled
    }
}

/// What a search folds case with.
#[inline]
fn translation_key(folded: bool) -> Translation {
    if folded { Translation::Standard } else { Translation::None }
}

/// The longest text an expansion makes: GNU's compiler signals
/// "Regular expression too big" past `MAX_BUF_SIZE` bytes of compiled
/// pattern, which a pattern's text this long fills (a literal compiles to
/// about a byte a character). An expansion stops at it, however long
/// SPACES or many the runs.
const EXPANSION_MAX: usize = 1 << 15;

/// PATTERN with each run of spaces the regexp compiler reads as a token
/// replaced by SPACES (cut at a NUL, as GNU reads it as a C string), as
/// GNU's compiler reads SPACES in their place (`splice`). A run before a
/// repetition (`*`, `+`, `?`, `\{`) stays, and so does a space in a
/// bracket expression or escaped. None when no run is replaced; the
/// compiler's message when SPACES ends in a lone backslash or the
/// expansion grows past [`EXPANSION_MAX`].
pub(crate) fn expand_spaces(pattern: &[u8], spaces: &[u8]) -> Result<Option<Vec<u8>>, &'static str> {
    let spliced = splice(&spaces[..spaces.iter().position(|&b| b == 0).unwrap_or(spaces.len())]);
    let (mut out, mut copied, mut i) = (Vec::new(), 0, 0);
    // Whether a `:]` may lie ahead: one look to the end finds none for all.
    let mut named = true;
    while i < pattern.len() {
        i = match pattern[i] {
            b' ' => {
                let end = i + pattern[i..].iter().take_while(|&&b| b == b' ').count();
                if !repetition_at(pattern, end) {
                    let spaces = spliced.as_deref().map_err(|&message| message)?;
                    let (before, after) = (i > 0 && pattern[i - 1] == b'$', pattern.get(end) == Some(&b'^'));
                    let parts: [&[u8]; 4] = [&pattern[copied..i], if before { SEPARATE } else { b"" }, spaces,
                                             if after { SEPARATE } else { b"" }];
                    if out.len() + parts.iter().map(|part| part.len()).sum::<usize>() > EXPANSION_MAX {
                        return Err("Regular expression too big");
                    }
                    for part in parts { out.extend_from_slice(part); }
                    copied = end;
                }
                end
            }
            b'[' => bracket_end(pattern, i + 1, &mut named),
            b'\\' => escape_end(pattern, i + 1),
            _ => i + 1,
        };
    }
    if copied == 0 { return Ok(None); }
    if out.len() + pattern.len() - copied > EXPANSION_MAX { return Err("Regular expression too big"); }
    out.extend_from_slice(&pattern[copied..]);
    Ok(Some(out))
}

/// An empty group, which keeps a `$` before a run and a `^` after it the
/// literals GNU reads them as there (a run, even one read as nothing,
/// stands between them and the pattern's end or start).
const SEPARATE: &[u8] = b"\\(?:\\)";

/// SPACES as a pattern reads it in place of a run: raw, so a group in it
/// is numbered and an alternative in it alternates in the pattern, but
/// for a `^` that begins it and an unescaped `$` that ends it, which GNU
/// reads as anchors at the ends of SPACES as at a pattern's
/// (`regex_compile`'s `p == pattern + 1` and `p == pend`): each kept an
/// anchor in a shy group of its own. A lone backslash ending it is GNU's
/// "Trailing backslash".
fn splice(spaces: &[u8]) -> Result<Vec<u8>, &'static str> {
    let trailing = spaces.iter().rev().take_while(|&&b| b == b'\\').count();
    if trailing % 2 == 1 { return Err("Trailing backslash"); }
    let rest = spaces.strip_prefix(b"^");
    let body = rest.unwrap_or(spaces);
    let escapes = body.iter().rev().skip(1).take_while(|&&b| b == b'\\').count();
    let end = body.last() == Some(&b'$') && escapes % 2 == 0;
    let mut out = Vec::with_capacity(spaces.len() + 14);
    if rest.is_some() { out.extend_from_slice(b"\\(?:^\\)"); }
    out.extend_from_slice(if end { &body[..body.len() - 1] } else { body });
    if end { out.extend_from_slice(b"\\(?:$\\)"); }
    Ok(out)
}

/// Whether a repetition operator starts at AT, which a run of spaces
/// before it keeps the spaces literal for.
fn repetition_at(pattern: &[u8], at: usize) -> bool {
    match pattern.get(at) {
        Some(b'*' | b'+' | b'?') => true,
        Some(b'\\') => pattern.get(at + 1) == Some(&b'{'),
        _ => false,
    }
}

/// The end of the escape whose backslash ends before AT: the character
/// after it, two after `\s`, `\S`, `\c`, `\C` and `\_`, and an interval
/// `\{...\}` to its `\}`.
fn escape_end(pattern: &[u8], at: usize) -> usize {
    let len = pattern.len();
    match pattern.get(at) {
        None => len,
        Some(b's' | b'S' | b'c' | b'C' | b'_') => (at + 2).min(len),
        Some(b'{') => pattern[at..].windows(2).position(|w| w == b"\\}").map_or(len, |p| at + p + 2),
        Some(_) => at + 1,
    }
}

/// The end of the bracket expression whose `[` ends before AT, as GNU's
/// compiler reads one: a leading `^`, a first `]` taken as itself, a
/// `[:class:]` skipped whole, a range's end taken as itself. NAMED is
/// cleared once no `:]` lies ahead, so that no later `[:` looks again.
fn bracket_end(pattern: &[u8], at: usize, named: &mut bool) -> usize {
    let len = pattern.len();
    let mut i = at + usize::from(pattern.get(at) == Some(&b'^'));
    let first = i;
    while i < len {
        if *named && pattern[i..].starts_with(b"[:") {
            if let Some(close) = pattern[i + 2..].windows(2).position(|w| w == b":]") {
                i += 2 + close + 2;
                continue;
            }
            *named = false;
        }
        if pattern[i] == b']' && i != first { return i + 1; }
        i += 1;
        if pattern.get(i) == Some(&b'-') && pattern.get(i + 1) != Some(&b']') { i += 2; }
    }
    len
}

#[cfg(test)]
mod tests {
    use super::{bracket_end, expand_spaces};

    /// One `[:` finds that no `:]` follows it for all after it.
    #[test]
    fn an_unclosed_class_is_looked_for_once() {
        let mut named = true;
        assert_eq!(bracket_end(b"[[:a] [[:b]", 1, &mut named), 5);
        assert!(!named);
        assert_eq!(bracket_end(b"[[:a]", 1, &mut named), 5);
        let mut named = true;
        assert_eq!(bracket_end(b"[[:a] b:] c]", 1, &mut named), 12);
        assert!(named);
        // Looked for each time, this takes minutes.
        let many = "[[:".repeat(300_000) + "x]";
        assert_eq!(expand_spaces(many.as_bytes(), b"\\s-+"), Ok(None));
        assert_eq!(expand_spaces((many + " a").as_bytes(), b"\\s-+"), Err("Regular expression too big"));
    }
}
