//! The settings a print reads from print.c's variables and from the
//! overrides `prin1` is given (`print_bind_overrides`), for `eval_data.rs`.
use super::{PrintOptions, PrintTarget, Unreadable};
use crate::{Value, known::Known};
use std::cell::{Cell, OnceCell, RefCell};

#[derive(Clone, Copy)]
#[repr(u8)]
pub(super) enum PrintFlag {
    Quoted = 1,
    Newlines = 1 << 1,
    Nonascii = 1 << 2,
    Multibyte = 1 << 3,
    Controls = 1 << 4,
    Circle = 1 << 5,
    Gensym = 1 << 6,
    SymbolsBare = 1 << 7,
}

/// What `print-secrets` makes of text marked `romacs-secret`.
#[derive(Clone, Copy, PartialEq, Eq, Default)]
pub(super) enum Secrets {
    /// t: printed as any text, its mark too.
    #[default]
    Shown,
    /// `star`: each character a `*`, without the mark.
    Starred,
    /// nil: the print signals `print-secret`.
    Refused,
}

/// What a print does with marked text, and what else than a string's own
/// properties marks it.
#[derive(Default)]
pub(super) struct Hiding {
    pub(super) secrets: Secrets,
    /// Whether `romacs-secret` has an alias or a default, read once a print.
    // CELL(Plain)
    pub(super) indirect: OnceCell<bool>,
}

#[derive(Clone, Copy)]
pub(super) enum PrintOption { Length, Level, Secrets, Flag(PrintFlag) }

impl PrintOption {
    pub(super) const VARIABLES: [(Self, Known); 11] = [
        (Self::Secrets, Known::PrintSecrets),
        (Self::Length, Known::PrintLength),
        (Self::Level, Known::PrintLevel),
        (Self::Flag(PrintFlag::Quoted), Known::PrintQuoted),
        (Self::Flag(PrintFlag::Newlines), Known::PrintEscapeNewlines),
        (Self::Flag(PrintFlag::Nonascii), Known::PrintEscapeNonascii),
        (Self::Flag(PrintFlag::Multibyte), Known::PrintEscapeMultibyte),
        (Self::Flag(PrintFlag::Controls), Known::PrintEscapeControlCharacters),
        (Self::Flag(PrintFlag::Circle), Known::PrintCircle),
        (Self::Flag(PrintFlag::Gensym), Known::PrintGensym),
        (Self::Flag(PrintFlag::SymbolsBare), Known::PrintSymbolsBare),
    ];

    /// An override names the variable without its `print-` prefix.
    pub(super) fn named(key: &str) -> Option<Self> {
        Self::VARIABLES.into_iter().find_map(|(option, known)| {
            (known.name().strip_prefix("print-") == Some(key)).then_some(option)
        })
    }
}

impl Default for PrintOptions {
    fn default() -> Self {
        Self {
            graph: RefCell::default(),
            unreadable: Unreadable::Ignored,
            length: None,
            level: None,
            hiding: Hiding::default(),
            flags: PrintFlag::Quoted as u8,
            target: PrintTarget::Stream,
            objects: Cell::new(0),
        }
    }
}

impl PrintOptions {
    pub(super) fn enabled(&self, flag: PrintFlag) -> bool { self.flags & flag as u8 != 0 }

    pub(super) fn set_flag(&mut self, flag: PrintFlag, on: bool) {
        if on { self.flags |= flag as u8; } else { self.flags &= !(flag as u8); }
    }

    pub(super) fn set(&mut self, option: PrintOption, value: Value) {
        match option {
            PrintOption::Length => self.length = value.index_value(),
            // Depth starts at one, so a negative level elides even the first list.
            PrintOption::Level => self.level = value.integer_value().map(|n| usize::try_from(n.max(0)).unwrap_or(usize::MAX)),
            PrintOption::Secrets => self.hiding.secrets = match value {
                Value::TRUE => Secrets::Shown,
                Value::NIL => Secrets::Refused,
                _ => Secrets::Starred,
            },
            PrintOption::Flag(flag) => self.set_flag(flag, value != Value::NIL),
        }
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn level_and_length_overrides_reset_for_each_print() -> crate::Result<()> {
        let mut vm = crate::Vm::new();
        let value = vm.eval_source_raw("(let ((print-level -1))
                                        (list (prin1-to-string '(a b))
                                              (prin1-to-string '(a b) nil '((level . 1)))
                                              (prin1-to-string '(a b) nil '((level . 1) (length . 1)))
                                              (prin1-to-string '(a b) nil t)))")?;
        assert_eq!(vm.display(value)?, r#"("..." "(a b)" "(a ...)" "(a b)")"#);
        Ok(())
    }
}
