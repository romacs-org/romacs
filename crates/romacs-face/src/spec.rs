//! Face definitions, and what makes one invalid.

use std::sync::Arc;

use crate::attr::{AttrError, Attribute, Attrs, Slot, validate};
use crate::datum::{BoundedDatum, Datum};

/// A face's own definition: its attributes and its inheritance edges.
#[derive(Clone, Debug, PartialEq, Default, romacs_snapshot::Snapshot)]
pub struct FaceDef {
    pub(crate) attrs: Attrs,
    /// `None` when `:inherit` is unspecified; `Some(vec![])` for `nil`.
    pub(crate) inherit: Option<Vec<Arc<str>>>,
}

impl FaceDef {
    pub fn attrs(&self) -> &Attrs {
        &self.attrs
    }

    #[must_use]
    pub fn inherit(&self) -> Option<&[Arc<str>]> {
        self.inherit.as_deref()
    }

    /// Apply one attribute of a live face vector. Unknown keywords are ignored.
    ///
    /// # Errors
    /// Invalid attribute values and malformed `:inherit` lists leave the
    /// definition unchanged.
    pub fn set(
        &mut self,
        face: &str,
        keyword: &str,
        value: &BoundedDatum,
    ) -> Result<(), FaceError> {
        if keyword == ":inherit" {
            self.inherit = parse_inherit(face, value)?;
        } else if let Some(attr) = Attribute::from_keyword(keyword) {
            // Unknown keywords include :font, which needs a font backend.
            self.attrs.set(attr, validate(face, attr, value)?);
        }
        Ok(())
    }

    /// `default' as `face-spec-reset-face' leaves it on a graphical frame:
    /// its decorations start at nil, whatever else it specifies.
    pub fn reset_default(&mut self) {
        if self.inherit.is_none() {
            self.inherit = Some(Vec::new());
        }
        for a in [
            Attribute::Underline,
            Attribute::Overline,
            Attribute::StrikeThrough,
            Attribute::Box,
            Attribute::InverseVideo,
            Attribute::Stipple,
            Attribute::Extend,
        ] {
            if matches!(self.attrs.get(a), Slot::Unspecified) {
                self.attrs
                    .set(a, Slot::Set(crate::attr::Value::Bool(false)));
            }
        }
    }

    pub(crate) fn parents(&self) -> &[Arc<str>] {
        self.inherit.as_deref().unwrap_or(&[])
    }
}

fn parse_inherit(face: &str, value: &Datum) -> Result<Option<Vec<Arc<str>>>, FaceError> {
    let names: Vec<Arc<str>> = match value {
        Datum::Nil => Vec::new(),
        Datum::Symbol(s) if &**s == "unspecified" => return Ok(None),
        Datum::Symbol(s) => vec![s.clone()],
        Datum::List(items) => {
            let mut v = Vec::with_capacity(items.len());
            for d in items {
                match d {
                    Datum::Symbol(s) => v.push(s.clone()),
                    Datum::Nil => v.push("nil".into()),
                    Datum::T => v.push("t".into()),
                    _ => {
                        return Err(FaceError::InvalidInherit {
                            face: face.into(),
                            value: value.to_lisp(),
                        });
                    }
                }
            }
            v
        }
        _ => {
            return Err(FaceError::InvalidInherit {
                face: face.into(),
                value: value.to_lisp(),
            });
        }
    };
    Ok(Some(names))
}

#[derive(Clone, Debug, PartialEq, thiserror::Error)]
pub enum FaceError {
    #[error(transparent)]
    Attr(#[from] AttrError),
    #[error("invalid face inheritance for `{face}': {value}")]
    InvalidInherit { face: String, value: String },
    /// Raised when entries of a remapping lead back to each other. The cycle
    /// is listed in order, first face repeated.
    #[error("face inheritance results in inheritance cycle: {}", cycle.join(" -> "))]
    InheritanceCycle { cycle: Vec<String> },
    #[error("invalid face spec for `{face}': {reason}: {spec}")]
    Spec {
        face: String,
        reason: &'static str,
        spec: String,
    },
}
