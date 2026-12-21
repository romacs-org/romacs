//! DMA-BUF paints, whichever class carries them, copied into their
//! producer's texture on the renderer's device; and the browser's popup
//! widgets drawn over its pages (`super::super::popup`).

use std::os::fd::{AsFd, OwnedFd};

use romacs_browser_proto::frame::{Paint, PopupPaint};
use romacs_record::surface::DmabufPaint;
use romacs_renderer_wgpu::renderer::external_surfaces;

use super::super::popup::{self, Popup, ViewIn};
use super::super::reader::Event;
use super::super::shared::PageTexture;
#[cfg(test)]
use super::super::shared::lock;
use super::{Gpu, Importer, Key, Refusal, fits, wait};

/// A DMA-BUF a paint names, whichever class carried it: SIZE pixels of
/// FOURCC with MODIFIER, each plane's (offset, stride) beside its
/// descriptor in FDS.
struct Buffer<'a> {
    size: (u32, u32),
    fourcc: u32,
    modifier: u64,
    planes: Vec<(u64, u32)>,
    fds: &'a [OwnedFd],
}

impl<'a> Buffer<'a> {
    fn browser(paint: &Paint, fds: &'a [OwnedFd]) -> Self {
        let planes = paint.planes.iter().map(|plane| (plane.offset, plane.stride)).collect();
        Self { size: (paint.width, paint.height), fourcc: paint.format, modifier: paint.modifier, planes, fds }
    }

    fn surface(paint: &DmabufPaint, fds: &'a [OwnedFd]) -> Self {
        let planes = paint.planes.iter().map(|plane| (plane.offset, plane.stride)).collect();
        Self { size: (paint.width, paint.height), fourcc: paint.fourcc, modifier: paint.modifier, planes, fds }
    }

    fn format(&self) -> Result<wgpu::TextureFormat, String> {
        romacs_dmabuf::texture_format(self.fourcc).ok_or_else(|| format!("DRM format {:#010x}", self.fourcc))
    }
}

impl<W: Fn()> Importer<W> {
    /// Import EVENT, a DMA-BUF paint of a page, its popup or a producer,
    /// as [`Importer::paint`] says.
    pub(super) fn import_dmabuf(&mut self, event: &Event) -> Result<bool, Refusal> {
        match event {
            Event::Paint(paint, fds) => self.paint(self.key(paint.page), &Buffer::browser(paint, fds)),
            Event::Popup(popup, fds) => self.popup(popup, fds),
            Event::Dmabuf(paint, fds) => self.paint(self.key(paint.producer), &Buffer::surface(paint, fds)),
            _ => Ok(false),
        }
    }

    /// Copy BUFFER into KEY's texture, or into the base under its popup
    /// and draw the popup over it again; and deliver it to KEY's current
    /// surface binding. `Ok(true)` when delivered, `Ok(false)` when KEY
    /// has no surface binding, there is no device, or the binding changed
    /// before delivery; `Err` when the import failed.
    fn paint(&mut self, key: Key, buffer: &Buffer<'_>) -> Result<bool, Refusal> {
        let Some((binding, gpu)) = self.target(key, buffer.size)? else { return Ok(false) };
        let format = buffer.format()?;
        let (texture, fresh, mut popup) = match self.shared.kept(key, binding, gpu.generation) {
            Some(kept) if fits(&kept.texture, buffer.size, format) => (kept.texture, false, kept.popup),
            // A new size keeps the popup over it, on a base of that size.
            kept => (external_surfaces::texture(&gpu.device, buffer.size, format), true, kept.and_then(|kept| kept.popup)),
        };
        #[cfg(test)]
        let start = std::time::Instant::now();
        match popup.as_mut() {
            None => copy(&gpu, buffer, &texture)?,
            Some(popup) => {
                if !fits(&popup.base, buffer.size, format) {
                    popup.base = popup::base_for(&gpu, &texture);
                }
                copy(&gpu, buffer, &popup.base)?;
                popup::compose(&gpu, &texture, popup, ViewIn::Base)?;
            }
        }
        #[cfg(test)]
        lock(&self.shared.copies).push(start.elapsed());
        Ok(self.deliver(key, PageTexture { binding, texture, generation: gpu.generation, popup }, fresh))
    }

    /// Copy POPUP, a paint of its page's popup widget with its planes in
    /// FDS, and draw it over the page's view; as [`Importer::paint`] says.
    /// A page whose view was never copied draws no popup.
    fn popup(&mut self, popup: &PopupPaint, fds: &[OwnedFd]) -> Result<bool, Refusal> {
        let (key, buffer) = (self.key(popup.paint.page), Buffer::browser(&popup.paint, fds));
        let Some((binding, gpu)) = self.target(key, buffer.size)? else { return Ok(false) };
        let format = buffer.format()?;
        let Some(mut kept) = self.shared.kept(key, binding, gpu.generation) else { return Ok(false) };
        let shown = kept.popup.take();
        let texture = match shown.as_ref().map(|shown| &shown.texture) {
            Some(texture) if fits(texture, buffer.size, format) => texture.clone(),
            _ => external_surfaces::texture(&gpu.device, buffer.size, format),
        };
        copy(&gpu, &buffer, &texture)?;
        let origin = (popup.x, popup.y);
        let (layer, view) = match shown {
            Some(shown) => (Popup { texture, origin, base: shown.base }, ViewIn::Base),
            None => (Popup { texture, origin, base: popup::base_for(&gpu, &kept.texture) }, ViewIn::Page),
        };
        popup::compose(&gpu, &kept.texture, &layer, view)?;
        kept.popup = Some(layer);
        Ok(self.deliver(key, kept, false))
    }

    /// PAGE's popup closed: copy the view under it back. Whether a page
    /// with a popup shown was delivered.
    pub(super) fn hide(&mut self, page: u64) -> Result<bool, Refusal> {
        let key = self.key(page);
        let (Some(binding), Some(gpu)) = (self.shared.binding(key), self.shared.gpu()) else { return Ok(false) };
        let Some(mut kept) = self.shared.kept(key, binding, gpu.generation) else { return Ok(false) };
        let Some(shown) = kept.popup.take() else { return Ok(false) };
        popup::restore(&gpu, &kept.texture, &shown.base)?;
        Ok(self.deliver(key, kept, false))
    }
}

/// Copy BUFFER into TEXTURE on GPU and wait until it is done.
fn copy(gpu: &Gpu, buffer: &Buffer<'_>, texture: &wgpu::Texture) -> Result<(), Refusal> {
    let planes: Vec<_> = buffer.planes.iter().zip(buffer.fds).map(|(&(offset, stride), fd)| romacs_dmabuf::Plane { fd: fd.as_fd(), offset, stride }).collect();
    let (width, height) = buffer.size;
    let dmabuf = romacs_dmabuf::Dmabuf { width, height, fourcc: buffer.fourcc, modifier: buffer.modifier, planes: &planes };
    let scope = gpu.device.push_error_scope(wgpu::ErrorFilter::Validation);
    let copied = romacs_dmabuf::copy_into(&gpu.device, &gpu.queue, &dmabuf, texture);
    if let Some(error) = pollster::block_on(scope.pop()) {
        return Err(Refusal::Dropped(format!("the copy was refused: {error}")));
    }
    wait(gpu, copied?)
}
