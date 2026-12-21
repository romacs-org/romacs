//! One import thread's work: each paint copied into its producer's texture
//! on the renderer's device and delivered to its surface binding.

use std::sync::Arc;
use std::time::Duration;

use romacs_record::surface::{PixelFormat, ShmPaint};
use romacs_renderer_wgpu::renderer::external_surfaces;

use super::reader::Event;
use super::regions::Regions;
use super::shared::PageTexture;
use super::{Ack, Binding, Gpu, Key, Shared, StreamId, ack_of, count};

/// DMA-BUF paints, the browser's among them, copied on the renderer's
/// device: Linux's alone.
#[cfg(target_os = "linux")]
mod dmabuf;

/// Why a DMA-BUF paint is dropped where no DMA-BUF is imported.
#[cfg(not(target_os = "linux"))]
const NO_DMABUF: &str = "DMA-BUF paints are imported on Linux only";

/// Longest the import thread waits for the GPU to finish one paint.
const COPY_WAIT: Duration = Duration::from_secs(1);

/// Why a paint was not delivered.
enum Refusal {
    /// Given up before the GPU was handed its pixels: acked, and the
    /// stream goes on.
    Dropped(String),
    /// The GPU did not finish with what it was handed in time and may
    /// still be reading the peer's buffer: no ack, and the stream ends,
    /// so the peer never writes over memory in use.
    Unfinished(String),
}

impl From<String> for Refusal {
    fn from(error: String) -> Self { Refusal::Dropped(error) }
}

impl Refusal {
    fn text(self) -> String {
        match self {
            Refusal::Dropped(error) | Refusal::Unfinished(error) => error,
        }
    }
}

/// The texture format of a shared-memory picture's pixels.
fn shm_format(format: PixelFormat) -> wgpu::TextureFormat {
    match format {
        PixelFormat::Rgba8Srgb => wgpu::TextureFormat::Rgba8UnormSrgb,
        PixelFormat::Bgra8Srgb => wgpu::TextureFormat::Bgra8UnormSrgb,
        PixelFormat::Rgba8Unorm => wgpu::TextureFormat::Rgba8Unorm,
        PixelFormat::Bgra8Unorm => wgpu::TextureFormat::Bgra8Unorm,
    }
}

/// Whether TEXTURE is SIZE (width, height) in FORMAT.
fn fits(texture: &wgpu::Texture, (width, height): (u32, u32), format: wgpu::TextureFormat) -> bool {
    (texture.width(), texture.height(), texture.format()) == (width, height, format)
}

/// The import thread's own state: its stream, and the regions its peer
/// mapped.
pub(super) struct Importer<W> {
    stream: StreamId,
    shared: Arc<Shared>,
    wake: W,
    regions: Regions,
}

impl<W: Fn()> Importer<W> {
    pub fn new(stream: StreamId, shared: Arc<Shared>, wake: W) -> Self { Self { stream, shared, wake, regions: Regions::default() } }

    fn key(&self, producer: u64) -> Key { Key { stream: self.stream, producer } }

    /// Do what EVENT asks; the ack it gets, when it is a paint.
    ///
    /// # Errors
    /// The GPU did not finish with a `surface-frames` paint's buffer in
    /// time ([`Refusal::Unfinished`]): the paint is not acked, and the
    /// stream must end.
    pub fn handle(&mut self, event: Event) -> Result<Option<Ack>, String> {
        let result = match &event {
            Event::Shm(paint) => self.shm(paint),
            #[cfg(target_os = "linux")]
            Event::Paint(..) | Event::Popup(..) | Event::Dmabuf(..) => self.import_dmabuf(&event),
            // Its descriptors close with the event, before the ack.
            #[cfg(not(target_os = "linux"))]
            Event::Paint(..) | Event::Popup(..) | Event::Dmabuf(..) => Err(Refusal::Dropped(NO_DMABUF.to_owned())),
            Event::Invalid(_, error) => Err(Refusal::Dropped(error.clone())),
            Event::Hide(_) | Event::Map(..) | Event::Unmap(_) => {
                self.note(event);
                return Ok(None);
            }
        };
        // A browser paint the GPU did not finish is dropped and acked, as
        // ever: the helper paints no more once its one frame socket closes.
        let browser = matches!(event, Event::Paint(..) | Event::Popup(..));
        let result = match result {
            Err(Refusal::Unfinished(error)) if !browser => return Err(error),
            Err(refusal) => Err(refusal.text()),
            Ok(delivered) => Ok(delivered),
        };
        let ack = ack_of(&event);
        match ack {
            Some(Ack::Browser(producer, seq) | Ack::Surface(producer, seq)) => count(producer, seq, result),
            None => tracing::warn!(error = ?result.err(), "external frame record refused"),
        }
        Ok(ack)
    }

    /// Do what EVENT, which is no paint, asks.
    fn note(&mut self, event: Event) {
        let result = match event {
            #[cfg(target_os = "linux")]
            Event::Hide(page) => self.hide(page).map(drop).map_err(Refusal::text),
            Event::Map(map, fd) => self.regions.map(map, &fd),
            Event::Unmap(region) => self.regions.unmap(region).then_some(()).ok_or_else(|| format!("region {region} is not mapped")),
            _ => Ok(()),
        };
        if let Err(error) = result {
            tracing::warn!(stream = self.stream.0, %error, "external frame record not applied");
        }
    }

    /// Where KEY's paint of SIZE goes: its binding and the device; `None`
    /// for a producer with no surface binding, or no device.
    ///
    /// # Errors
    /// The size cannot be a texture.
    fn target(&self, key: Key, (width, height): (u32, u32)) -> Result<Option<(Binding, Gpu)>, String> {
        let (Some(binding), Some(gpu)) = (self.shared.binding(key), self.shared.gpu()) else {
            return Ok(None);
        };
        let edge = gpu.device.limits().max_texture_dimension_2d;
        if width == 0 || height == 0 || width > edge || height > edge {
            return Err(format!("a {width}x{height} paint"));
        }
        Ok(Some((binding, gpu)))
    }

    /// Upload PAINT's pixels, copied out of its region, into its
    /// producer's texture, as [`Importer::paint`] says, and wait until
    /// the upload is done: a surface no window shows submits nothing else
    /// that would, and its uploads' staging would pile up unbounded.
    fn shm(&mut self, paint: &ShmPaint) -> Result<bool, Refusal> {
        let (key, size, format) = (self.key(paint.producer), (paint.width, paint.height), shm_format(paint.format));
        let Some((binding, gpu)) = self.target(key, size)? else { return Ok(false) };
        let span = paint.span().map_err(|error| error.to_string())?;
        let region = self.regions.get(paint.region).ok_or_else(|| format!("region {} is not mapped", paint.region))?;
        let pixels = region.copy(span).map_err(|error| error.to_string())?;
        let (texture, fresh) = match self.shared.kept(key, binding, gpu.generation) {
            Some(kept) if fits(&kept.texture, size, format) => (kept.texture, false),
            _ => (external_surfaces::texture(&gpu.device, size, format), true),
        };
        let layout = wgpu::TexelCopyBufferLayout { offset: 0, bytes_per_row: Some(paint.stride), rows_per_image: Some(paint.height) };
        let extent = wgpu::Extent3d { width: paint.width, height: paint.height, depth_or_array_layers: 1 };
        gpu.queue.write_texture(texture.as_image_copy(), &pixels, layout, extent);
        wait(&gpu, gpu.queue.submit([]))?;
        Ok(self.deliver(key, PageTexture { binding, texture, generation: gpu.generation, popup: None }, fresh))
    }

    /// Deliver KEPT as KEY's texture and wake the render thread, when KEY
    /// is still bound as it was copied for.
    fn deliver(&self, key: Key, kept: PageTexture, fresh: bool) -> bool {
        let delivered = self.shared.deliver(key, kept, fresh);
        if delivered {
            (self.wake)();
        }
        delivered
    }
}

/// Wait until SUBMISSION on GPU is done.
///
/// # Errors
/// [`Refusal::Unfinished`] when it is not done within [`COPY_WAIT`].
fn wait(gpu: &Gpu, submission: wgpu::SubmissionIndex) -> Result<(), Refusal> {
    let wait = wgpu::PollType::Wait { submission_index: Some(submission), timeout: Some(COPY_WAIT) };
    gpu.device.poll(wait).map(drop).map_err(|error| Refusal::Unfinished(format!("waiting for the GPU: {error}")))
}
