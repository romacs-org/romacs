//! GPU residency for decoded images.
//!
//! Decoding happens off the render thread (`romacs_imaging`'s
//! `SemanticImageDecoder`); this cache only uploads a finished decode into a
//! texture, keeps it drawable while a presentation still references it, and
//! holds the textures under an LRU memory cap.

use romacs_display_protocol::image_diagnostic::ImageDiagnostic;
use romacs_display_protocol::{
    ImageCacheUsage, ImageId, ImageLayoutExtent, ImageLoadToken, ImageRasterExtent, RetainedImageSet,
};
use std::cell::Cell;
use std::collections::{HashMap, HashSet};

pub use romacs_imaging::decode::{
    ImageMetadata, SemanticImageDecoded, SemanticImageDecoder, SemanticImageRequest,
    SemanticImageSequenceReservation, SemanticImageSource,
};

/// Maximum total cache memory in bytes (64MB)
const MAX_CACHE_MEMORY: usize = 64 * 1024 * 1024;

/// Cached image with GPU texture
pub struct CachedImage {
    pub texture: wgpu::Texture,
    pub view: wgpu::TextureView,
    pub bind_group: wgpu::BindGroup,
    /// Uploaded texture dimensions in physical device pixels.
    pub raster: ImageRasterExtent,
    pub metadata: ImageMetadata,
    /// Memory size in bytes
    pub memory_size: usize,
    /// Monotonic access stamp for LRU eviction; refreshed by `get` (a `Cell`
    /// so draw-path lookups stay `&self`).
    last_access: Cell<u64>,
}

/// A renderer image-cache lifecycle event. Callers must handle eviction as
/// well as terminal decode results so external catalogs cannot retain stale
/// residency state.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ImageCacheEvent {
    Ready {
        load: ImageLoadToken,
        metadata: ImageMetadata,
    },
    Failed {
        load: ImageLoadToken,
        error: ImageDiagnostic,
    },
    Evicted {
        image: ImageId,
    },
}

/// Separates logical cache invalidation from presentation-safe GPU release.
#[derive(Default)]
struct ImageResidencyLifecycle {
    retiring: HashSet<ImageId>,
}

impl ImageResidencyLifecycle {
    fn request_retirement(&mut self, image: ImageId) {
        self.retiring.insert(image);
    }

    fn cancel_retirement(&mut self, image: ImageId) {
        self.retiring.remove(&image);
    }

    fn is_retiring(&self, image: ImageId) -> bool {
        self.retiring.contains(&image)
    }

    fn take_releasable(&mut self, retained: &RetainedImageSet) -> Vec<ImageId> {
        let mut releasable = self
            .retiring
            .iter()
            .copied()
            .filter(|image| !retained.contains(*image))
            .collect::<Vec<_>>();
        releasable.sort_unstable();
        for image in &releasable {
            self.retiring.remove(image);
        }
        releasable
    }

    fn clear(&mut self) {
        self.retiring.clear();
    }
}

/// GPU texture cache for decoded images.
pub struct ImageCache {
    /// Budget accounting events since the last drain (texture create/free).
    accounting: Vec<crate::media_budget::MediaAccounting>,
    /// Cached textures: id -> CachedImage
    textures: HashMap<ImageId, CachedImage>,
    residency: ImageResidencyLifecycle,
    /// Assets pinned by accepted or queued render presentations.
    retained_images: RetainedImageSet,
    /// Bind group layout for image textures
    bind_group_layout: wgpu::BindGroupLayout,
    /// Sampler for image textures
    sampler: wgpu::Sampler,
    /// Total cached memory
    total_memory: usize,
    /// Monotonic clock stamping `CachedImage::last_access` (LRU order).
    access_clock: Cell<u64>,
}

/// Pick the least-recently-used entry: the id with the smallest access stamp
/// (ties broken by smaller id for determinism).
fn lru_unpresented_victim(
    entries: impl Iterator<Item = (ImageId, u64)>,
    retained: &RetainedImageSet,
) -> Option<ImageId> {
    entries
        .filter(|(image, _)| !retained.contains(*image))
        .min_by_key(|&(id, stamp)| (stamp, id))
        .map(|(id, _)| id)
}

fn image_bind_group_layout(device: &wgpu::Device) -> wgpu::BindGroupLayout {
    device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
        label: Some("Image Bind Group Layout"),
        entries: &[
            wgpu::BindGroupLayoutEntry {
                binding: 0,
                visibility: wgpu::ShaderStages::FRAGMENT,
                ty: wgpu::BindingType::Texture {
                    sample_type: wgpu::TextureSampleType::Float { filterable: true },
                    view_dimension: wgpu::TextureViewDimension::D2,
                    multisampled: false,
                },
                count: None,
            },
            wgpu::BindGroupLayoutEntry {
                binding: 1,
                visibility: wgpu::ShaderStages::FRAGMENT,
                ty: wgpu::BindingType::Sampler(wgpu::SamplerBindingType::Filtering),
                count: None,
            },
        ],
    })
}

fn image_sampler(device: &wgpu::Device) -> wgpu::Sampler {
    device.create_sampler(&wgpu::SamplerDescriptor {
        label: Some("Image Sampler"),
        address_mode_u: wgpu::AddressMode::ClampToEdge,
        address_mode_v: wgpu::AddressMode::ClampToEdge,
        address_mode_w: wgpu::AddressMode::ClampToEdge,
        mag_filter: wgpu::FilterMode::Linear,
        min_filter: wgpu::FilterMode::Linear,
        mipmap_filter: wgpu::MipmapFilterMode::Linear,
        ..Default::default()
    })
}

/// Write a whole RGBA raster into its texture.
fn write_raster(queue: &wgpu::Queue, texture: &wgpu::Texture, raster: ImageRasterExtent, rgba: &[u8]) {
    let (width, height) = raster.dimensions();
    queue.write_texture(
        wgpu::TexelCopyTextureInfo {
            texture,
            mip_level: 0,
            origin: wgpu::Origin3d::ZERO,
            aspect: wgpu::TextureAspect::All,
        },
        rgba,
        wgpu::TexelCopyBufferLayout {
            offset: 0,
            bytes_per_row: Some(width * 4),
            rows_per_image: Some(height),
        },
        wgpu::Extent3d {
            width,
            height,
            depth_or_array_layers: 1,
        },
    );
}

impl ImageCache {
    /// Create a new image cache
    pub fn new(device: &wgpu::Device) -> Self {
        Self {
            textures: HashMap::new(),
            residency: ImageResidencyLifecycle::default(),
            retained_images: RetainedImageSet::default(),
            bind_group_layout: image_bind_group_layout(device),
            accounting: Vec::new(),
            sampler: image_sampler(device),
            total_memory: 0,
            access_clock: Cell::new(0),
        }
    }

    /// Advance the access clock and return a fresh stamp.
    fn next_access_stamp(&self) -> u64 {
        let stamp = self.access_clock.get() + 1;
        self.access_clock.set(stamp);
        stamp
    }

    /// Get bind group layout
    pub fn bind_group_layout(&self) -> &wgpu::BindGroupLayout {
        &self.bind_group_layout
    }

    /// Get sampler (shared with shader surfaces)
    pub fn sampler(&self) -> &wgpu::Sampler {
        &self.sampler
    }

    /// Texture bytes resident in this cache.  Decoded animation sequences
    /// live with the off-thread decoder, not here, so their domain is empty.
    pub(crate) fn memory_usage(&self) -> ImageCacheUsage {
        ImageCacheUsage::new(u64::try_from(self.total_memory).unwrap_or(u64::MAX), 0)
    }

    /// The texture, view and bind group every image in this cache is drawn
    /// through.
    fn create_image_texture(
        &self,
        device: &wgpu::Device,
        raster: ImageRasterExtent,
    ) -> (wgpu::Texture, wgpu::TextureView, wgpu::BindGroup) {
        let (width, height) = raster.dimensions();
        let texture = device.create_texture(&wgpu::TextureDescriptor {
            label: Some("Image Texture"),
            size: wgpu::Extent3d {
                width,
                height,
                depth_or_array_layers: 1,
            },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format: wgpu::TextureFormat::Rgba8UnormSrgb,
            usage: wgpu::TextureUsages::TEXTURE_BINDING | wgpu::TextureUsages::COPY_DST,
            view_formats: &[],
        });
        let view = texture.create_view(&wgpu::TextureViewDescriptor::default());
        let bind_group = device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("Image Bind Group"),
            layout: &self.bind_group_layout,
            entries: &[
                wgpu::BindGroupEntry {
                    binding: 0,
                    resource: wgpu::BindingResource::TextureView(&view),
                },
                wgpu::BindGroupEntry {
                    binding: 1,
                    resource: wgpu::BindingResource::Sampler(&self.sampler),
                },
            ],
        });
        (texture, view, bind_group)
    }

    /// Establish GPU residency from a complete CPU decode, replacing any
    /// texture the image held before.
    pub fn upload_semantic_image(
        &mut self,
        device: &wgpu::Device,
        queue: &wgpu::Queue,
        load: ImageLoadToken,
        decoded: &SemanticImageDecoded,
    ) -> ImageCacheEvent {
        let image = load.image();
        self.residency.cancel_retirement(image);
        self.release(image);
        let raster = decoded.geometry.raster();
        let (texture, view, bind_group) = self.create_image_texture(device, raster);
        write_raster(queue, &texture, raster, &decoded.data);
        let memory_size = raster.width() as usize * raster.height() as usize * 4;
        self.total_memory += memory_size;
        self.accounting.push(crate::media_budget::MediaAccounting::Registered {
            media_type: crate::media_budget::MediaType::Image,
            id: image.get(),
            size_bytes: memory_size,
        });
        let cached = CachedImage {
            texture,
            view,
            bind_group,
            raster,
            metadata: decoded.metadata.clone(),
            memory_size,
            last_access: Cell::new(self.next_access_stamp()),
        };
        self.textures.insert(image, cached);
        tracing::debug!(
            "Uploaded image {} (raster {}x{}, {}KB)",
            image,
            raster.width(),
            raster.height(),
            memory_size / 1024
        );
        ImageCacheEvent::Ready {
            load,
            metadata: decoded.metadata.clone(),
        }
    }

    /// Evict least-recently-used textures no presentation retains until the
    /// cache is under its memory limit.
    pub(crate) fn evict_over_budget(&mut self) -> Vec<ImageCacheEvent> {
        let mut events = Vec::new();
        while self.total_memory > MAX_CACHE_MEMORY {
            let victim = lru_unpresented_victim(
                self.textures.iter().map(|(&id, cached)| (id, cached.last_access.get())),
                &self.retained_images,
            );
            // The cache may temporarily exceed its budget while every
            // candidate is owned by a retained presentation.
            let Some(id) = victim else { break };
            self.residency.cancel_retirement(id);
            self.release(id);
            events.push(ImageCacheEvent::Evicted { image: id });
            tracing::debug!("Evicted image {} over the image cache budget", id);
        }
        events
    }

    /// Get cached image if ready. Refreshes the entry's LRU access stamp.
    pub fn get(&self, image: ImageId) -> Option<&CachedImage> {
        let cached = self.textures.get(&image)?;
        cached.last_access.set(self.next_access_stamp());
        Some(cached)
    }

    /// Layout dimensions of a resident image.
    pub(crate) fn get_dimensions(&self, image: ImageId) -> Option<ImageLayoutExtent> {
        self.textures.get(&image).map(|cached| cached.metadata.layout)
    }

    /// Whether the image is resident and not retiring.
    pub(crate) fn is_ready(&self, image: ImageId) -> bool {
        self.textures.contains_key(&image) && !self.residency.is_retiring(image)
    }

    /// Logically retire an image. Its texture remains drawable until no
    /// accepted or queued presentation references the identity.
    pub fn retire(&mut self, image: ImageId) {
        if self.textures.contains_key(&image) {
            self.residency.request_retirement(image);
        }
    }

    /// Publish the complete presentation lifetime fence and release every
    /// retirement which has crossed it.
    pub fn synchronize_retained_images(&mut self, retained: RetainedImageSet) {
        self.retained_images = retained;
        for image in self.residency.take_releasable(&self.retained_images) {
            self.release(image);
        }
    }

    fn release(&mut self, image: ImageId) {
        if let Some(cached) = self.textures.remove(&image) {
            self.total_memory -= cached.memory_size;
            self.accounting.push(crate::media_budget::MediaAccounting::Freed {
                media_type: crate::media_budget::MediaType::Image,
                id: image.get(),
            });
        }
    }

    /// Drain budget accounting events accumulated since the last call.
    pub(crate) fn drain_accounting(&mut self) -> Vec<crate::media_budget::MediaAccounting> {
        std::mem::take(&mut self.accounting)
    }

    /// Clear entire cache
    pub fn clear(&mut self) {
        self.residency.clear();
        self.retained_images = RetainedImageSet::default();
        self.textures.clear();
        self.total_memory = 0;
    }
}

#[cfg(test)]
#[path = "image_cache/tests/image_cache_test.rs"]
mod tests;
