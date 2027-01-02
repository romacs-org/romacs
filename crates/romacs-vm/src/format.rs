//! GNU `format` and `format-message`. Read one template, render its fields,
//! then attach text properties in the final string's byte coordinates.
mod output;
mod properties;
mod spec;

use crate::{Result, Value, Vm, lstring, numbers::bignum_ops::NumRef};
use crate::prim::prims::concat::JoinKind;
use output::Output;
use spec::FormatSpec;

const WRONG_ARGUMENT: &str = "Format specifier doesn't match argument type";

impl Vm {
    pub(crate) fn format_values(&mut self, arguments: &[Value], quoting: Option<&str>) -> Result<Value> {
        let (&template, values) = arguments.split_first().ok_or("wrong primitive arity")?;
        let format = self.str_view(template).ok_or("string required")?;
        let byte_template = !format.is_multibyte();
        // Keep the common short template on the stack while field printing
        // borrows the VM, including its symbol and string storage.
        let mut short = [0; 32];
        let long;
        let codes: &[u32] = if format.len() <= short.len() {
            for (slot, code) in short.iter_mut().zip(format.chars()) {
                *slot = code;
            }
            &short[..format.len()]
        } else {
            long = self.template_codes(template)?;
            &long
        };
        let mut out = Output::new(codes.len(), self.format_style(template).is_some(), !byte_template);
        if codes.len() < crate::quit::POLL_STEPS as usize {
            self.write_fields::<false>(&mut out, codes, values, byte_template, quoting)?;
        } else {
            self.write_fields::<true>(&mut out, codes, values, byte_template, quoting)?;
        }
        let (bytes, multibyte, placement) = if out.needs_promote() {
            out.finish_promoted(self)?
        } else {
            out.into_parts()
        };
        if !placement.has_properties() {
            return Ok(self.make_lisp_string(bytes, multibyte));
        }
        self.formatted_string(template, bytes, multibyte, &placement)
    }

    fn template_codes(&mut self, template: Value) -> Result<Vec<u32>> {
        let mut codes = Vec::new();
        let mut byte = 0;
        loop {
            let view = self.str_view(template).ok_or("string required")?;
            let bytes = view.bytes();
            if byte == 0 { codes.reserve(view.len()); }
            let part = lstring::byte_parts(&bytes[byte..], view.is_multibyte(), crate::quit::KERNEL_CHUNK)
                .next()
                .unwrap_or_default();
            codes.extend(lstring::chars_of(part, view.is_multibyte()));
            byte += part.len();
            if byte >= bytes.len() { break; }
            self.native_poll_text()?;
        }
        Ok(codes)
    }

    fn write_fields<const POLL: bool>(&mut self, out: &mut Output, codes: &[u32], values: &[Value], byte_template: bool, quoting: Option<&str>) -> Result<()> {
        let mut argument = 0;
        let mut chars = codes.iter().copied().peekable();
        let mut steps = crate::quit::Steps::default();
        while let Some(code) = chars.next() {
            if POLL && steps.tick() { self.native_poll_text()?; }
            let at = codes.len() - chars.len() - 1;
            out.land(at..at + 1);
            if code != u32::from(b'%') {
                // Requote literal characters only, never text produced by a field.
                out.literal(quoting.map_or(code, |style| requoted(style, code)), byte_template);
                continue;
            }
            let spec = FormatSpec::parse(&mut chars)?;
            let end = codes.len() - chars.len();
            if let Some(index) = spec.argument { argument = index; }
            if spec.conversion == '%' {
                out.land(at + 1..end);
                out.append(b"%", false);
                continue;
            }
            let &value = values.get(argument).ok_or("not enough format arguments")?;
            argument += 1;
            self.write_field(out, &spec, value)?;
            out.land(at + 1..end);
        }
        out.land(codes.len()..codes.len() + 1);
        Ok(())
    }

    fn write_field(&mut self, out: &mut Output, spec: &FormatSpec, value: Value) -> Result<()> {
        let string = self.str_view(value);
        if let Some(view) = string && view.is_multibyte() {
            // Precision can hide a character that requires text. Only
            // octets that survive printing and truncation count as bytes.
            let text = spec.counts_columns() && view.len() != view.bytes().len()
                && JoinKind::encoded(view.bytes()) == JoinKind::Text;
            out.note(if text { JoinKind::Text } else { JoinKind::AsciiText });
        }
        if spec.conversion == 's' && let Some(view) = string {
            let styled = self.format_style(value).map(|_| value);
            let raw = !view.is_multibyte();
            if spec.counts_columns() {
                let bytes = view.bytes().to_vec();
                let (field, leading) = spec.text_field(bytes, !raw, Some(&self.width_rule()?));
                out.text(&field, raw, leading, styled, true);
            } else {
                out.text(view.bytes(), raw, 0, styled, false);
            }
            return Ok(());
        }
        let (field, kind) = match spec.conversion {
            'c' => self.character_field(spec, value)?,
            's' | 'S' => self.printed_field(spec, value)?,
            _ => (self.numeric_field(spec, value)?.into_bytes(), JoinKind::Ascii),
        };
        out.append_field(field, kind);
        Ok(())
    }

    fn character_field(&mut self, spec: &FormatSpec, value: Value) -> Result<(Vec<u8>, JoinKind)> {
        let n = value.integer_value().ok_or(WRONG_ARGUMENT)?;
        let code = u32::try_from(n).ok().filter(|&c| c <= lstring::MAX_CHAR)
            .ok_or("format character out of range")?;
        let mut encoded = [0; 5];
        let len = lstring::char_string(code, &mut encoded);
        let rule = spec.counts_columns().then(|| self.width_rule()).transpose()?;
        let bytes = &encoded[..len];
        let text = JoinKind::encoded(bytes) == JoinKind::Text;
        let field = spec.character(bytes.to_vec(), code, rule.as_ref());
        let kind = if text { JoinKind::Text } else { JoinKind::encoded(&field) };
        Ok((field, kind))
    }

    fn printed_field(&mut self, spec: &FormatSpec, value: Value) -> Result<(Vec<u8>, JoinKind)> {
        // %s of a symbol is its name even with print-gensym enabled.
        let name = (spec.conversion == 's').then(|| self.sympos_bare(value).index_if(7))
            .flatten().and_then(|i| self.symbol_names.get(i.checked_sub(1)?)).cloned();
        let printed = match name {
            Some(name) => name,
            None => self.print_render(value, spec.conversion == 'S', Value::NIL, true)?,
        };
        let bytes = crate::symkey::to_internal(&printed).unwrap_or_else(|| printed.into_bytes());
        let rule = spec.counts_columns().then(|| self.width_rule()).transpose()?;
        let text = JoinKind::encoded(&bytes) == JoinKind::Text;
        let field = spec.text(bytes, true, rule.as_ref());
        let kind = if text { JoinKind::Text } else { JoinKind::encoded(&field) };
        Ok((field, kind))
    }

    fn numeric_field(&self, spec: &FormatSpec, value: Value) -> Result<String> {
        use num_bigint::ToBigInt;
        let number = self.numeric_ref(value).ok_or(WRONG_ARGUMENT)?;
        if matches!(spec.conversion, 'e' | 'f' | 'g') {
            if let Some(integer) = self.bigint_value(value)
                && (i64::try_from(&integer).is_ok() || u64::try_from(&integer).is_ok()) {
                return Ok(spec.integer_float(&integer));
            }
            return Ok(spec.float(number.to_f64()));
        }
        Ok(match number {
            NumRef::Fix(n) => spec.fixnum(n),
            NumRef::Big(n) => spec.integer(&n.to_bigint()),
            NumRef::Float(n) if !n.is_finite() && matches!(spec.conversion, 'd' | 'i') => spec.float(n),
            NumRef::Float(n) => spec.truncated_float(&n.to_bigint().ok_or("floating-point overflow")?),
        })
    }
}

/// Character C of a message template in text-quoting STYLE (GNU
/// `substitute-quotes`, help.el): curve turns `` ` `` and `'` into `‘` and `’`,
/// straight turns `` ` `` into `'`, and grave keeps both.
pub(crate) fn requoted(style: &str, c: u32) -> u32 {
    match (style, c) {
        ("curve", 96) => 0x2018,
        ("curve", 39) => 0x2019,
        ("straight", 96) => 39,
        _ => c,
    }
}
