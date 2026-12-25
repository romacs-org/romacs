//! What a frame's default face is realised over.

use crate::attr::{Attribute, Attrs, Height, Slot, Value};
use crate::spec::FaceError;

/// The frame's base attributes beneath the default face: fully specified and
/// absolute, so every realised face is too. The one exception is
/// `:distant-foreground`, which GNU's default face also leaves unspecified
/// (it is absent from `face-attribute-name-alist`).
#[derive(Clone, Debug, PartialEq, romacs_snapshot::Snapshot)]
pub struct Base(Attrs);

impl Base {
    pub fn attrs(&self) -> &Attrs {
        &self.0
    }

    /// Check the attributes supplied by the frame.
    ///
    /// # Errors
    /// Except for `:distant-foreground`, no slot may be unspecified, reset
    /// or set to a relative height.
    pub fn new(attrs: Attrs) -> Result<Base, FaceError> {
        for a in Attribute::ALL {
            if a == Attribute::DistantForeground {
                continue;
            }
            match attrs.get(a) {
                Slot::Set(Value::Height(Height::Relative(_))) | Slot::Unspecified | Slot::Reset => {
                    return Err(FaceError::Spec {
                        face: "default".into(),
                        reason: "frame base attribute is not absolute",
                        spec: a.keyword().into(),
                    });
                }
                Slot::Set(_) => {}
            }
        }
        Ok(Base(attrs))
    }
}
