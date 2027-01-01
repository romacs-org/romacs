//! The body of a printed Lisp value. Recursive elements go back through
//! `print_object` for graph labels, nesting and quit checks.
use super::{KERNEL_CHUNK, PRINT_SECRET, PRINT_STOPPED, PrintFlag, PrintOptions, PrintTarget, Secrets, Unreadable};
use crate::{Result, Value, Vm, data, lstring, properties::{Interval, Key}};
use std::{fmt::Write, ops::Range};

impl Vm {
    pub(super) fn print_body(&self, value: Value, quoted: bool, options: &PrintOptions, depth: usize) -> Result<String> {
        if depth > 100 { return Err("print nesting limit exceeded".into()); }
        if let Some(view) = self.str_view(value) {
            return self.print_string_body(value, view, quoted, options, depth);
        }
        if value.tag() == 3 {
            return self.print_list_body(value, quoted, options, depth);
        }
        if let Some(object @ (data::Object::Vector(values) | data::Object::Record(values))) = self.object_if(value) {
            let n = options.length.unwrap_or(values.len()).min(values.len());
            let mut parts = values[..n].iter().map(|&v| self.print_object(v, quoted, options, depth + 1)).collect::<Result<Vec<_>>>()?;
            if n < values.len() { parts.push("...".into()); }
            return Ok(if matches!(object, data::Object::Record(_)) {
                format!("#s({})", parts.join(" "))
            } else {
                format!("[{}]", parts.join(" "))
            });
        }
        if let Some(data::Object::HashTable(t)) = self.object_if(value) {
            return t.printed(options.length, |v| self.print_object(v, quoted, options, depth + 1));
        }
        self.print_atom(value, quoted, options, depth)
    }

    fn print_string_body(&self, value: Value, view: lstring::StrView<'_>, quoted: bool, options: &PrintOptions, depth: usize) -> Result<String> {
        let hides = options.secrets != Secrets::Shown;
        let mut properties = if quoted || hides { self.print_string_properties(value) } else { Vec::new() };
        let marked = if hides && !properties.is_empty() { self.take_secrets(value, &mut properties)? } else { Vec::new() };
        if !quoted { properties.clear(); }
        let mut out = if marked.is_empty() {
            self.print_string_text(view, view.chars(), quoted, options)?
        } else if options.secrets == Secrets::Refused {
            return Err(PRINT_SECRET.into());
        } else {
            let mut runs = marked.into_iter().peekable();
            let starred = |(i, code)| {
                while runs.next_if(|run| run.end <= i).is_some() {}
                if runs.peek().is_some_and(|run| run.start <= i) { u32::from(b'*') } else { code }
            };
            self.print_string_text(view, view.chars().enumerate().map(starred), quoted, options)?
        };
        if !properties.is_empty() {
            out.insert_str(0, "#(");
            for (start, end, plist) in properties {
                let printed = if options.level.is_some_and(|n| depth + 2 > n) {
                    "...".to_owned()
                } else {
                    let count = plist.len() * 2;
                    let limit = options.length.unwrap_or(count).min(count);
                    let mut parts = Vec::with_capacity(limit);
                    for (key, v) in plist {
                        if parts.len() >= limit { break; }
                        parts.push(self.print_object(key.symbol(), true, options, depth + 2)?);
                        if parts.len() >= limit { break; }
                        parts.push(self.print_object(v, true, options, depth + 2)?);
                    }
                    if limit < count { parts.push("...".into()); }
                    format!("({})", parts.join(" "))
                };
                write!(out, " {start} {end} {printed}").unwrap();
            }
            out.push(')');
        }
        Ok(out)
    }

    /// Properties use byte coordinates; printed intervals use Lisp characters.
    /// This snapshot copies keys and Values without allocating Lisp data.
    pub(super) fn print_string_properties(&self, value: Value) -> Vec<Interval> {
        let Some(data::Object::String(s) | data::Object::RawString(s)) = self.object_if(value) else { return Vec::new(); };
        if s.properties.is_empty() { return Vec::new(); }
        let (bytes, len, single_byte) = (s.bytes(), s.len(), !s.is_multibyte() || s.is_ascii());
        let (mut byte_pos, mut char_pos) = (0usize, 0usize);
        let mut char_at = |target: usize| -> usize {
            if single_byte { return target; }
            debug_assert!(target >= byte_pos);
            char_pos += bytes[byte_pos..target].iter().filter(|&&b| b & 0xc0 != 0x80).count();
            byte_pos = target;
            char_pos
        };
        let mut runs = Vec::new();
        for (range, set) in s.properties.runs().iter(0..bytes.len()) {
            if set.is_empty() { continue; }
            let start = char_at(range.start);
            let end = char_at(range.end).max(start + 1).min(len);
            let properties = set.props().iter().map(|p| (crate::store_val::key_from_store(p.key), self.store_pool.resolve(&p.value))).collect();
            runs.push((start, end, properties));
        }
        runs
    }

    /// VIEW's text printed, its characters CODES.
    fn print_string_text(&self, view: lstring::StrView<'_>, codes: impl Iterator<Item = u32>, quoted: bool, options: &PrintOptions) -> Result<String> {
        let mut out = if quoted { String::from("\"") } else { String::new() };
        let mut codes = codes.peekable();
        let mut hex = false;
        // Only an octal escape needs the next code, even across a poll.
        for start in (0..view.len()).step_by(KERNEL_CHUNK) {
            if start != 0 && self.native_stop_due() { return Err(PRINT_STOPPED.into()); }
            for _ in 0..KERNEL_CHUNK {
                let Some(code) = codes.next() else { break };
                // print.c: a unibyte string's raw byte is an octal escape
                // under print-escape-nonascii, else its raw-byte character;
                // princ to a function passes the byte itself (print_string_1).
                let raw = !view.is_multibyte() && code >= 128 && (quoted || options.target != PrintTarget::Callback);
                if code > lstring::MAX_5_BYTE_CHAR || (raw && options.enabled(PrintFlag::Nonascii)) {
                    let byte = if code > lstring::MAX_5_BYTE_CHAR { code - lstring::BYTE8_OFFSET } else { code };
                    write!(out, "\\{byte:03o}").unwrap();
                    hex = false;
                } else if raw {
                    crate::symkey::push_char(&mut out, lstring::BYTE8_OFFSET + code);
                    hex = false;
                } else if quoted && options.enabled(PrintFlag::Multibyte) && code >= 128 {
                    write!(out, "\\x{code:04x}").unwrap(); hex = true;
                } else if let Some(c) = char::from_u32(code) {
                    if hex && c.is_ascii_hexdigit() { out.push_str("\\ "); }
                    hex = false;
                    match c {
                        '\"' | '\\' if quoted => { out.push('\\'); out.push(c); }
                        '\n' if quoted && options.enabled(PrintFlag::Newlines) => out.push_str("\\n"),
                        '\u{c}' if quoted && options.enabled(PrintFlag::Newlines) => out.push_str("\\f"),
                        _ if quoted && options.enabled(PrintFlag::Controls) && (code < 32 || code == 127) => {
                            let width = if code > 63 || codes.peek().is_some_and(|c| (48..=55).contains(c)) { 3 } else if code > 7 { 2 } else { 1 };
                            write!(out, "\\{code:0width$o}").unwrap();
                        }
                        // Printed text is decoded as a symbol key (symkey.rs).
                        crate::symkey::ESC => { out.push(c); out.push(c); }
                        _ => out.push(c),
                    }
                } else { crate::symkey::push_char(&mut out, code); hex = false; }
            }
        }
        if quoted { out.push('\"'); }
        Ok(out)
    }

    /// The characters of string VALUE marked `romacs-secret`. With some, its
    /// PROPERTIES go too: a checksum of the secret, say, tells of it.
    pub(super) fn take_secrets(&self, value: Value, properties: &mut Vec<Interval>) -> Result<Vec<Range<usize>>> {
        let decides = |&(key, _): &(Key, Value)| key == Key::ROMACS_SECRET || key == Key::CATEGORY;
        if !properties.iter().any(|(_, _, plist)| plist.iter().any(decides)) {
            return Ok(Vec::new());
        }
        let marked = self.string_property_ranges(value, Key::ROMACS_SECRET)?;
        if !marked.is_empty() { properties.clear(); }
        Ok(marked)
    }

    fn print_list_body(&self, value: Value, quoted: bool, options: &PrintOptions, depth: usize) -> Result<String> {
        if options.level.is_some_and(|n| depth + 1 > n) { return Ok("...".into()); }
        let (mut car, mut cdr) = self.cons_pair(value)?;
        if options.enabled(PrintFlag::Quoted) && let Some((arg, Value::NIL)) = self.cons_pair_if(cdr)
            && let Some(printed) = self.print_shorthand(car, arg, quoted, options, depth) { return printed; }
        if options.length == Some(0) { return Ok("(...)".into()); }
        let circle = options.enabled(PrintFlag::Circle);
        let (mut tortoise, mut offset) = (value, 0);
        let mut out = String::new();
        out.push('(');
        for count in 1usize.. {
            out.push_str(&self.print_object(car, quoted, options, depth + 1)?);
            if cdr == Value::NIL { break; }
            out.push(' ');
            if !cdr.tag_is(3) || (circle && self.print_cdr_shared(cdr, options)) {
                out.push_str(". ");
                out.push_str(&self.print_object(cdr, quoted, options, depth + 1)?);
                break;
            }
            if options.length == Some(count) { out.push_str("..."); break; }
            // print.c moves the tortoise at offsets 0, 2, 6, 14, ... before
            // checking for a repeat. The offset itself is what Lisp sees.
            if (count + 2).is_power_of_two() {
                (tortoise, offset) = (cdr, count);
            } else if cdr == tortoise {
                let _ = write!(out, ". #{offset}");
                break;
            }
            (car, cdr) = self.cons_pair(cdr)?;
        }
        out.push(')');
        Ok(out)
    }

    fn print_atom(&self, value: Value, quoted: bool, options: &PrintOptions, depth: usize) -> Result<String> {
        if self.print_unreadable(value)
            && let Some(answer) = self.unreadable_answer(value, options, depth)? {
            return Ok(answer);
        }
        // Text from Lisp data joins output decoded as symbol keys (symkey.rs).
        if let Ok(state) = self.buffer_state(value) {
            return Ok(match &state.name {
                Some(name) if quoted => format!("#<buffer {}>", name.printed()),
                Some(name) => name.printed(),
                None => "#<killed buffer>".into(),
            });
        }
        if let Some(text) = self.marker_text(value, true) { return Ok(text); }
        if let Some(name) = value.index_if(7).and_then(|n| n.checked_sub(1)).and_then(|n| self.symbol_names.get(n)).map(|n| crate::symkey::lisp_text(n)) {
            let prefix = if options.enabled(PrintFlag::Gensym) && self.printed_as_gensym(value) { "#:" } else { "" };
            return Ok(symbol_text(&name, quoted, prefix));
        }
        if let Some(data::Object::Obarray(table)) = self.object_if(value) {
            return Ok(format!("#<obarray n={}>", self.obarray_count(table)));
        }
        if let Some(text) = self.print_positioned(value, quoted, options, depth)? { return Ok(text); }
        if let Some(text) = self.printed_process(value, quoted) { return Ok(text); }
        if let Some(data::Object::CharTable(table)) = self.object_if(value) {
            return self.print_char_table_slots("#^", &table.print_slots(), quoted, options, depth);
        }
        if let Some(data::Object::SubCharTable(node)) = self.object_if(value) {
            return self.print_sub_char_table_body(node, quoted, options, depth);
        }
        if let Some(text) = self.print_display_object(value, options, depth)? { return Ok(text); }
        self.display(value).map(|text| crate::symkey::escape_text(&text).into_owned())
    }

    fn unreadable_answer(&self, value: Value, options: &PrintOptions, depth: usize) -> Result<Option<String>> {
        match &options.unreadable {
            Unreadable::Ignored => {}
            Unreadable::Met(objects) => objects.borrow_mut().push(value),
            Unreadable::Answered(answers, next) => {
                let answer = answers.get(next.get()).copied().unwrap_or(Value::NIL);
                next.set(next.get() + 1);
                if self.str_view(answer).is_some() { return self.print_body(answer, false, options, depth).map(Some); }
                if answer != Value::NIL { return Ok(Some(String::new())); }
            }
            Unreadable::Refused => return Err("Romacs VM print-unreadable-function from this printer is unsupported".into()),
        }
        Ok(None)
    }
}

fn symbol_text(name: &str, quoted: bool, prefix: &str) -> String {
    if name.is_empty() { return if prefix.is_empty() { "##" } else { prefix }.into(); }
    if !quoted { return format!("{prefix}{name}"); }
    let numeric = crate::reader::numeric_token(name);
    let confusing = numeric || name.starts_with('?') || (name.starts_with('.') && !name.chars().nth(1).is_some_and(char::is_alphabetic));
    let mut text = String::from(prefix);
    for (i, c) in name.chars().enumerate() {
        if (i == 0 && confusing) || c <= ' ' || c == '\u{a0}' || "\"\\';#(),`[]".contains(c) { text.push('\\'); }
        text.push(c);
    }
    text
}
