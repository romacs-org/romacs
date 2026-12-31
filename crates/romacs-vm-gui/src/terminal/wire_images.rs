//! Version 5 appends raster descriptors and retirements to DAMAGE. PIXELS
//! streams their RGBA in descriptor order before the first ROWS packet.

use std::collections::HashSet;
use std::sync::Arc;

use romacs_record::{Error, Reader, Writer};
use romacs_vm::{TerminalImageKey as Key, TerminalImages, TerminalRaster};

use super::kitty::{MAX_IMAGES, MAX_TERMINAL_IMAGE_BYTES};
use super::proto::{count, kind};

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Slice {
    pub column: usize,
    pub key: Key,
    pub source: [u32; 4],
}

/// Bytes of a raster on the wire. Its sides may be up to 10,000 even though
/// a helper stores at most 8,192: a session must still accept what a helper
/// from before an upgrade holds, or refusing it freezes the terminal.
pub(super) fn raster_bytes(width: u32, height: u32) -> Option<usize> {
    let sides = 1..=10_000;
    (sides.contains(&width) && sides.contains(&height))
        .then(|| 4 * width as usize * height as usize)
        .filter(|&bytes| bytes <= MAX_TERMINAL_IMAGE_BYTES)
}

pub(super) fn write(mut w: Writer, images: &[Slice]) -> Writer {
    w = w.u32(count(images.len()));
    for image in images {
        w = w.u32(count(image.column)).u64(image.key.0);
        for n in image.source {
            w = w.u32(n);
        }
    }
    w
}

pub(super) fn read(r: &mut Reader<'_>, columns: usize) -> Result<Vec<Slice>, Error> {
    let mut images = Vec::new();
    let mut next = 0;
    for _ in 0..r.u32()? {
        let column = r.u32()? as usize;
        if column < next || column >= columns {
            return Err(Error::Truncated);
        }
        next = column + 1;
        images.push(Slice { column, key: Key(r.u64()?), source: [r.u32()?, r.u32()?, r.u32()?, r.u32()?] });
    }
    Ok(images)
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Pixels {
    pub uploads: Vec<Arc<TerminalRaster>>,
    pub retired: Vec<Key>,
}

impl Pixels {
    pub(super) fn header(&self, mut writer: Writer) -> Writer {
        writer = writer.u32(count(self.retired.len()));
        for key in &self.retired {
            writer = writer.u64(key.0);
        }
        writer = writer.u32(count(self.uploads.len()));
        for raster in &self.uploads {
            writer = writer.u64(raster.key.0).u32(raster.width).u32(raster.height);
        }
        writer
    }

    pub(super) fn send(&self, packet: usize, send: &mut impl FnMut(u16, &[u8]) -> bool) -> bool {
        self.uploads.iter().all(|raster| raster.rgba.chunks(packet).all(|chunk| send(kind::PIXELS, chunk)))
    }

    pub(super) fn into_images(self) -> Result<TerminalImages, ()> {
        let uploads = self.uploads.into_iter().map(Arc::try_unwrap).collect::<Result<_, _>>().map_err(drop)?;
        Ok(TerminalImages { uploads, retired: self.retired })
    }

    pub(super) fn start(&mut self, reader: &mut Reader<'_>, reset: bool) -> Result<(), Error> {
        let mut keys = HashSet::new();
        let retired = reader.u32()? as usize;
        if retired > MAX_IMAGES || (reset && retired != 0) {
            return Err(Error::Truncated);
        }
        for _ in 0..retired {
            self.retired.push(unique(reader, &mut keys)?);
        }
        let count = reader.u32()? as usize;
        if count > MAX_IMAGES {
            return Err(Error::Truncated);
        }
        let mut budget = MAX_TERMINAL_IMAGE_BYTES;
        for _ in 0..count {
            let key = unique(reader, &mut keys)?;
            let (width, height) = (reader.u32()?, reader.u32()?);
            let len = raster_bytes(width, height).ok_or(Error::Truncated)?;
            budget = budget.checked_sub(len).ok_or(Error::Truncated)?;
            self.uploads.push(Arc::new(TerminalRaster { key, width, height, rgba: Vec::new() }));
        }
        Ok(())
    }

    pub(super) fn push(&mut self, index: &mut usize, bytes: &[u8]) -> Result<(), Error> {
        let raster = self.uploads.get_mut(*index).and_then(Arc::get_mut).ok_or(Error::Truncated)?;
        let len = raster_bytes(raster.width, raster.height).ok_or(Error::Truncated)?;
        if bytes.is_empty() || bytes.len() > len - raster.rgba.len() {
            return Err(Error::Truncated);
        }
        if raster.rgba.is_empty() {
            raster.rgba.try_reserve_exact(len).map_err(|_| Error::Truncated)?;
        }
        raster.rgba.extend_from_slice(bytes);
        if raster.rgba.len() == len {
            *index += 1;
        }
        Ok(())
    }
}

fn unique(reader: &mut Reader<'_>, keys: &mut HashSet<Key>) -> Result<Key, Error> {
    let key = Key(reader.u64()?);
    (key.0 != 0 && keys.insert(key)).then_some(key).ok_or(Error::Truncated)
}
