//! Spell checking from Lisp (`crate::spell`): a buffer's languages, its
//! misspelled ranges, a region checked now, and a word's suggestions.
//! Positions here are the buffer's; the text's marks count characters
//! from zero. A wait on the spell thread polls for C-g.

use super::{Fault, Leaf};
use crate::Value;
use crate::spell::dict::Language;
use crate::spell::service;
use std::sync::mpsc::{Receiver, RecvTimeoutError};
use std::time::Duration;

type R<T> = std::result::Result<T, Fault>;

/// How long a wait on the spell thread goes between polls for C-g; the
/// answer ends it at once.
const POLL: Duration = Duration::from_millis(10);

/// How far past a region a check reads to see its edge chunks whole.
const MARGIN: usize = 256;

impl Leaf<'_> {
    /// BUFFER's text, which must be multibyte to be checked.
    fn spell_of(&self, buffer: Value) -> R<&crate::annotations::AnnotatedBuffer> {
        self.vm.spell_text(buffer).ok_or_else(|| Fault::Error("multibyte buffer required".into()))
    }

    /// BUFFER, or the current buffer when nil.
    fn spell_buffer(&mut self, buffer: Value) -> R<Value> {
        if buffer == Value::NIL { self.current_buffer() } else { Ok(buffer) }
    }

    fn spell_string(&self, v: Value) -> R<String> {
        self.string_view(v)?.as_str().map(str::to_owned).ok_or_else(|| Fault::Wrong("stringp", v))
    }

    /// A language as Lisp gives it: (NAME AFF DIC PERSONAL), PERSONAL nil
    /// or a file.
    fn spell_language(&mut self, v: Value) -> R<Language> {
        let parts = self.vm.list_values(v).map_err(Fault::Error)?;
        let [name, aff, dic, personal] = parts.as_slice() else { return Err(Fault::Wrong("listp", v)) };
        let personal = if *personal == Value::NIL { None } else { Some(self.spell_string(*personal)?.into()) };
        Ok(Language { name: self.spell_string(*name)?, aff: self.spell_string(*aff)?.into(), dic: self.spell_string(*dic)?.into(), personal })
    }

    /// LANGUAGES, a list of what `spell_language` reads.
    fn spell_language_list(&mut self, languages: Value) -> R<Vec<Language>> {
        self.vm.list_values(languages).map_err(Fault::Error)?.into_iter().map(|l| self.spell_language(l)).collect()
    }

    /// LANGUAGES, or the current buffer's when nil.
    fn spell_languages_or_buffers(&mut self, languages: Value) -> R<Vec<Language>> {
        if languages != Value::NIL { return self.spell_language_list(languages); }
        let buffer = self.current_buffer()?;
        Ok(self.vm.spell_text(buffer).map(|t| t.spell.borrow().languages().to_vec()).unwrap_or_default())
    }

    /// TEXTS checked against LANGUAGES, waiting for the thread; an error
    /// when their dictionaries failed to load. Those that failed before are
    /// loaded again, and the current buffer's text follows those that now
    /// load, even if another still fails.
    fn spell_check_now(&mut self, languages: &[Language], texts: Vec<String>) -> R<service::Checked> {
        let (wake, arrived) = service::arrival(None);
        service::retry(languages);
        let slot = service::check(service::Job { languages: languages.to_vec(), spans: texts }, Some(wake));
        self.spell_wait(&arrived)?;
        let checked = service::take(&slot).unwrap_or_default();
        let buffer = self.current_buffer()?;
        let changed = self.vm.spell_text(buffer).is_some_and(|text| text.spell.borrow_mut().reconcile(languages, &checked.problems));
        if changed { self.vm.spell_marks_changed(buffer); }
        if checked.problems.is_empty() { Ok(checked) } else { Err(Fault::Error(checked.problems.join("; "))) }
    }

    /// Check BUFFER against LANGUAGES from now on; nil turns checking off.
    pub(crate) fn spell_set_languages(&mut self, languages: Value, buffer: Value) -> R<Value> {
        let buffer = self.spell_buffer(buffer)?;
        let languages = self.spell_language_list(languages)?;
        let changed = self.spell_of(buffer)?.spell.borrow_mut().set_languages(languages);
        if changed { self.vm.spell_marks_changed(buffer); }
        Ok(Value::NIL)
    }

    /// The names of BUFFER's languages.
    pub(crate) fn spell_languages(&mut self, buffer: Value) -> R<Value> {
        let buffer = self.spell_buffer(buffer)?;
        let names: Vec<String> = self.spell_of(buffer)?.spell.borrow().languages().iter().map(|l| l.name.clone()).collect();
        Ok(names.into_iter().rev().fold(Value::NIL, |tail, name| {
            let name = self.make_string(name.into_bytes(), true);
            self.cons(name, tail)
        }))
    }

    /// The misspelled words of BEG..END in the current buffer, each
    /// (START . END), in order.
    pub(crate) fn spell_errors(&mut self, beg: Value, end: Value) -> R<Value> {
        let (beg, end) = self.validate_region(beg, end)?;
        let buffer = self.current_buffer()?;
        let errors = self.spell_of(buffer)?.spell.borrow().errors_in(spell_offset(beg)..spell_offset(end));
        Ok(errors.into_iter().rev().fold(Value::NIL, |tail, r| {
            let pair = self.cons(position(r.start), position(r.end));
            self.cons(pair, tail)
        }))
    }

    /// Check BEG..END of the current buffer now, widened to whole chunks,
    /// waiting for the thread; return its misspelled words as
    /// `spell_errors` does.
    pub(crate) fn spell_check_region(&mut self, beg: Value, end: Value) -> R<Value> {
        let (b, e) = self.validate_region(beg, end)?;
        let buffer = self.current_buffer()?;
        let arrived = {
            let text = self.spell_of(buffer)?;
            if !text.spell.borrow().on() { return Ok(Value::NIL); }
            let (landed, retried) = { let mut spell = text.spell.borrow_mut(); (spell.land(), spell.retry()) };
            if landed || retried { self.vm.spell_marks_changed(buffer); }
            let text = self.spell_of(buffer)?;
            let (from, to) = (spell_offset(b).saturating_sub(MARGIN), (spell_offset(e) + MARGIN).min(text.len_chars()));
            let chars = self.vm.spell_read(buffer, from..to).map_err(Fault::Error)?;
            let local = crate::spell::words::chunk_bounds(&chars, spell_offset(b) - from..spell_offset(e) - from);
            let texts = vec![chars[local.clone()].iter().collect()];
            let span = local.start + from..local.end + from;
            // The loop's wake too: a check C-g leaves out lands when it answers.
            let (wake, arrived) = service::arrival(self.vm.process_jobs.wake());
            self.spell_of(buffer)?.spell.borrow_mut().send(std::slice::from_ref(&span), texts, Some(wake));
            arrived
        };
        self.spell_wait(&arrived)?;
        if self.spell_of(buffer)?.spell.borrow_mut().land() { self.vm.spell_marks_changed(buffer); }
        let problems = {
            let mut spell = self.spell_of(buffer)?.spell.borrow_mut();
            // The error tells them, so no notice does.
            let _ = spell.take_notice();
            spell.problems().join("; ")
        };
        if !problems.is_empty() { return Err(Fault::Error(problems)); }
        self.spell_errors(beg, end)
    }

    /// WORD checked against LANGUAGES (nil: the current buffer's): t when
    /// it is spelled right, else its suggestions, best first.
    pub(crate) fn spell_suggest(&mut self, word: Value, languages: Value) -> R<Value> {
        let text = self.spell_string(word)?;
        let languages = self.spell_languages_or_buffers(languages)?;
        let checked = self.spell_check_now(&languages, vec![text.clone()])?;
        if checked.errors.iter().all(Vec::is_empty) { return Ok(Value::TRUE); }
        let found = self.spell_wait(&service::suggestions(languages, text))?.unwrap_or_default();
        Ok(found.into_iter().rev().fold(Value::NIL, |tail, s| {
            let s = self.make_string(s.into_bytes(), true);
            self.cons(s, tail)
        }))
    }

    /// The misspelled words of STRING in LANGUAGES (nil: the current
    /// buffer's), each (START . END) in characters from zero.
    pub(crate) fn spell_misspelled(&mut self, string: Value, languages: Value) -> R<Value> {
        let text = self.spell_string(string)?;
        let languages = self.spell_languages_or_buffers(languages)?;
        if languages.is_empty() { return Ok(Value::NIL); }
        let errors = self.spell_check_now(&languages, vec![text])?.errors.into_iter().next().unwrap_or_default();
        errors.into_iter().rev().try_fold(Value::NIL, |tail, r| {
            let pair = self.cons(offset(r.start)?, offset(r.end)?);
            Ok(self.cons(pair, tail))
        })
    }

    /// Accept WORD for the session, everywhere: every text checks again.
    pub(crate) fn spell_accept(&mut self, word: Value) -> R<Value> {
        service::accept(self.spell_string(word)?);
        Ok(Value::NIL)
    }

    /// The answer on RECEIVER, polling for C-g while it is computed; None
    /// when the thread is gone.
    fn spell_wait<T>(&mut self, receiver: &Receiver<T>) -> R<Option<T>> {
        self.quittable(|cx| loop {
            match receiver.recv_timeout(POLL) {
                Ok(answer) => return Ok(Some(answer)),
                Err(RecvTimeoutError::Disconnected) => return Ok(None),
                Err(RecvTimeoutError::Timeout) => cx.native_poll()?,
            }
        })
    }
}

/// Buffer position P as a text offset.
fn spell_offset(p: i64) -> usize {
    usize::try_from(p - 1).unwrap_or(0)
}

/// Character offset O as a Lisp integer.
fn offset(o: usize) -> R<Value> {
    Value::integer(i64::try_from(o).unwrap_or(i64::MAX)).map_err(Fault::Error)
}

/// Text offset O as a buffer position.
fn position(o: usize) -> Value {
    Value::integer(i64::try_from(o).unwrap_or(i64::MAX - 1) + 1).unwrap_or(Value::NIL)
}

#[cfg(test)]
mod tests {
    use crate::Vm;

    /// A session whose text was checked while its dictionary was broken,
    /// which has since been repaired.
    fn repaired(name: &str) -> (Vm, std::path::PathBuf) {
        let dir = std::env::temp_dir().join(format!("romacs-spell-leaf-{name}-{}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("dictionary dir");
        let [aff, dic] = ["t.aff", "t.dic"].map(|file| dir.join(file));
        std::fs::write(&aff, "SET UTF-8\n").expect("aff");
        std::fs::write(&dic, b"1\nhe\xffllo\n").expect("broken dic");
        let mut vm = Vm::new();
        let (aff, language) = (aff.display().to_string(), dic.display().to_string());
        vm.eval_source(&format!(r#"(progn (insert "hello qwzx") (romacs-spell-set-languages (list (list "t" {aff:?} {language:?} nil))))"#))
            .expect("setup");
        for form in [REGION, SUGGEST, MISSPELLED] {
            let error = vm.eval_source(form).and_then(crate::Local::display).expect_err("broken");
            assert!(error.contains("UTF-8"), "{form}: {error}");
        }
        let buffer = vm.buffer_cell();
        assert!(vm.spell_text(buffer).expect("text").spell.borrow_mut().take_notice().is_none(), "the error told it");
        std::fs::write(&dic, "1\nhello\n").expect("repaired dic");
        (vm, dir)
    }

    const REGION: &str = "(romacs-spell-check-region (point-min) (point-max))";
    const SUGGEST: &str = r#"(romacs-spell-suggest "helo")"#;
    const MISSPELLED: &str = r#"(romacs-spell-misspelled "helo hello")"#;

    /// Each request the user makes reads a repaired dictionary again, and
    /// what the text checked without it no longer counts as checked.
    #[test]
    fn every_explicit_request_reads_a_repaired_dictionary_again() {
        for (name, form, answer) in [("region", REGION, "((7 . 11))"), ("suggest", SUGGEST, "(\"hello\")"), ("misspelled", MISSPELLED, "((0 . 4))")] {
            let (mut vm, dir) = repaired(name);
            let printed = vm.eval_source(form).and_then(crate::Local::display).expect(name);
            assert_eq!(printed, answer, "{name}");
            let buffer = vm.buffer_cell();
            {
                let spell = vm.spell_text(buffer).expect("text").spell.borrow();
                assert!(spell.problems().is_empty(), "{name}");
                assert_eq!(spell.settled(0..10), form == REGION, "{name}");
            }
            let printed = vm.eval_source(REGION).and_then(crate::Local::display).expect(name);
            assert_eq!(printed, "((7 . 11))", "{name}: the misspelling is found");
            std::fs::remove_dir_all(dir).expect("cleanup");
        }
    }
}
