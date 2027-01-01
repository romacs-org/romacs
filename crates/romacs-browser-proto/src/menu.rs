//! A page's own menu takes precedence. When it declines the click, Chromium
//! supplies these targets and the editing operations it allows there.
use romacs_record::{Error, Reader, Writer};

use crate::prompt::{read_list, write_list};

/// Empty strings mean absent. An oversized target is absent too and named
/// in OMITTED, so it can never be opened, saved or cut as a prefix.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ContextMenu {
    pub serial: u64,
    pub x: i32,
    pub y: i32,
    pub link: String,
    pub raw_link: String,
    pub image: String,
    pub selection: String,
    pub editable: bool,
    /// Chromium's `CM_EDITFLAG` bits, including Cut (4), Copy (8), Paste (16).
    pub edit_flags: u32,
    pub misspelling: String,
    pub suggestions: Vec<String>,
    pub omitted: Vec<String>,
}

impl ContextMenu {
    pub(crate) fn write(&self, w: Writer) -> Writer {
        let w = w.u64(self.serial).u32(self.x.cast_unsigned()).u32(self.y.cast_unsigned())
            .str(&self.link).str(&self.raw_link).str(&self.image).str(&self.selection)
            .u8(u8::from(self.editable)).u32(self.edit_flags).str(&self.misspelling);
        write_list(write_list(w, &self.suggestions), &self.omitted)
    }

    pub(crate) fn read(r: &mut Reader<'_>) -> Result<Self, Error> {
        Ok(Self {
            serial: r.u64()?, x: r.u32()?.cast_signed(), y: r.u32()?.cast_signed(),
            link: r.str()?.to_owned(), raw_link: r.str()?.to_owned(), image: r.str()?.to_owned(),
            selection: r.str()?.to_owned(), editable: r.u8()? != 0, edit_flags: r.u32()?,
            misspelling: r.str()?.to_owned(), suggestions: read_list(r)?, omitted: read_list(r)?,
        })
    }
}
