use image::AnimationDecoder;
use romacs_display_protocol::{
    ImageEmbeddedMetadata, ImageFrameDelay, ImageFrameIndex, ImageSequenceId,
    ImageNativeExtent, ImageSequenceRetirement, ImageSizeLimit, OversizedImage,
};
use std::collections::{HashMap, HashSet};
use std::io::Cursor;
use std::sync::{Arc, Mutex};

const DEFAULT_SEQUENCE_CACHE_BYTES: usize = 64 * 1024 * 1024;

#[derive(Clone)]
pub struct DecodedImageSequence {
    frames: Vec<DecodedSequenceFrame>,
    first: usize,
    count: usize,
    // The full decoded cost determines eligibility even if only one frame remains.
    decoded_bytes: usize,
    extension_bytes: usize,
}

#[derive(Clone)]
struct DecodedSequenceFrame {
    width: u32,
    height: u32,
    rgba: Arc<[u8]>,
    delay: ImageFrameDelay,
    extensions: Box<[u8]>,
}

impl DecodedImageSequence {
    /// Assemble a uniform-delay sequence from already-decoded frames.
    #[cfg(test)]
    #[must_use]
    pub fn from_frames(
        frames: Vec<(u32, u32, Vec<u8>)>,
        delay: ImageFrameDelay,
    ) -> Arc<Self> {
        let mut memory_size = 0_usize;
        let frames: Vec<_> = frames
            .into_iter()
            .map(|(width, height, rgba)| {
                memory_size = memory_size.saturating_add(rgba.len());
                let rgba: Arc<[u8]> = rgba.into();
                DecodedSequenceFrame {
                    width,
                    height,
                    rgba,
                    delay,
                    extensions: Box::default(),
                }
            })
            .collect();
        Arc::new(Self { count: frames.len(), first: 0, frames, decoded_bytes: memory_size, extension_bytes: 0 })
    }

    fn resolve(&self, frame: ImageFrameIndex) -> ImageSequenceResolution {
        self.frame(frame)
            .map_or(ImageSequenceResolution::MissingFrame, ImageSequenceResolution::Frame)
    }

    fn frame(&self, index: ImageFrameIndex) -> Option<ImageSequenceFrame> {
        let index = usize::try_from(index.get()).ok()?;
        let frame = self.frames.get(index.checked_sub(self.first)?)?;
        let embedded = if self.count > 1 {
            ImageEmbeddedMetadata::animation(u32::try_from(self.count).ok()?, frame.delay)
        } else {
            ImageEmbeddedMetadata::EMPTY
        };
        Some(ImageSequenceFrame {
            width: frame.width,
            height: frame.height,
            rgba: frame.rgba.to_vec(),
            extensions: blocks(&frame.extensions),
            embedded,
        })
    }
}

pub struct ImageSequenceFrame {
    pub(crate) extensions: Vec<(u8, Vec<u8>)>,
    width: u32,
    height: u32,
    rgba: Vec<u8>,
    embedded: ImageEmbeddedMetadata,
}

impl ImageSequenceFrame {
    #[must_use]
    pub const fn dimensions(&self) -> (u32, u32) {
        (self.width, self.height)
    }

    #[must_use]
    pub fn into_parts(self) -> (Vec<u8>, ImageEmbeddedMetadata) {
        (self.rgba, self.embedded)
    }

    #[cfg(test)]
    fn rgba(&self) -> &[u8] {
        &self.rgba
    }
}

pub enum ImageSequenceResolution {
    NotAnimated,
    Frame(ImageSequenceFrame),
    MissingFrame,
}

impl ImageSequenceResolution {
    #[cfg(test)]
    fn expect_frame(self, message: &str) -> ImageSequenceFrame {
        match self {
            Self::Frame(frame) => frame,
            Self::NotAnimated | Self::MissingFrame => panic!("{message}"),
        }
    }
}

struct SequenceCacheEntry {
    sequence: Arc<DecodedImageSequence>,
    last_access: u64,
}

impl SequenceCacheEntry {
    fn memory_size(&self) -> usize {
        self.sequence.decoded_bytes
    }
}

#[derive(Default)]
struct ImageSequenceCacheState {
    entries: HashMap<ImageSequenceId, SequenceCacheEntry>,
    in_flight: HashMap<ImageSequenceId, usize>,
    retired: HashSet<ImageSequenceId>,
    total_bytes: usize,
    extension_bytes: usize,
    access_clock: u64,
    hits: u64,
    misses: u64,
}

impl ImageSequenceCacheState {
    fn next_access(&mut self) -> u64 {
        self.access_clock = self.access_clock.saturating_add(1);
        self.access_clock
    }

    fn is_retired(&self, sequence: ImageSequenceId) -> bool {
        self.retired.contains(&sequence)
    }

    /// The resident entry for `sequence`, if any.
    fn entry_for(&mut self, sequence: ImageSequenceId) -> Option<&mut SequenceCacheEntry> {
        let stamp = self.next_access();
        let Some(entry) = self.entries.get_mut(&sequence) else {
            self.misses = self.misses.saturating_add(1);
            return None;
        };
        self.hits = self.hits.saturating_add(1);
        entry.last_access = stamp;
        Some(entry)
    }

    fn remove(&mut self, sequence: ImageSequenceId) {
        if let Some(entry) = self.entries.remove(&sequence) {
            self.total_bytes = self.total_bytes.saturating_sub(entry.memory_size());
            self.extension_bytes -= entry.sequence.extension_bytes;
        }
    }

    fn begin_decode(&mut self, sequence: ImageSequenceId) {
        *self.in_flight.entry(sequence).or_default() += 1;
    }

    fn finish_decode(&mut self, sequence: ImageSequenceId) {
        let Some(count) = self.in_flight.get_mut(&sequence) else {
            return;
        };
        *count -= 1;
        if *count == 0 {
            self.in_flight.remove(&sequence);
            self.retired.remove(&sequence);
        }
    }
}

/// Decoder/compositor cache shared by the semantic image decode jobs.
///
/// It owns CPU-side composited animation frames only. GPU textures remain in
/// `ImageCache`, keyed by `ImageId`; this separation matches GNU's independent
/// animation and image caches and avoids re-decoding an entire sequence for
/// every `:index` mutation. Concurrent misses may decode redundantly rather
/// than holding the mutex across decoder work; publication coalesces them into
/// one resident entry and retirement fences every late result.
pub struct ImageSequenceCache {
    max_bytes: usize,
    state: Mutex<ImageSequenceCacheState>,
}

/// Holds sequence retirement validity across queueing and source I/O, before
/// the decoder's own lease exists. A queued retired job may finish its private
/// pixels, but can never repopulate the sequence cache.
pub struct ImageSequenceReservation {
    cache: Arc<ImageSequenceCache>,
    sequence: ImageSequenceId,
}

impl Drop for ImageSequenceReservation {
    fn drop(&mut self) {
        self.cache
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .finish_decode(self.sequence);
    }
}

impl Default for ImageSequenceCache {
    fn default() -> Self {
        Self::new()
    }
}

impl ImageSequenceCache {
    pub fn reserve(self: &Arc<Self>, sequence: ImageSequenceId) -> ImageSequenceReservation {
        self.state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .begin_decode(sequence);
        ImageSequenceReservation {
            cache: Arc::clone(self),
            sequence,
        }
    }

    #[must_use]
    pub fn new() -> Self {
        Self::with_max_bytes(DEFAULT_SEQUENCE_CACHE_BYTES)
    }

    fn with_max_bytes(max_bytes: usize) -> Self {
        Self {
            max_bytes,
            state: Mutex::new(ImageSequenceCacheState::default()),
        }
    }

    /// Reuse an admitted animation's native extent for the next header probe.
    #[must_use]
    pub fn extent(&self, sequence: ImageSequenceId) -> Option<ImageNativeExtent> {
        let state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let frame = state.entries.get(&sequence)?.sequence.frames.first()?;
        Some(ImageNativeExtent::new(frame.width, frame.height))
    }

    /// A file watch can go once the last queued job and resident frames are gone.
    #[must_use]
    pub fn in_use(&self, sequence: ImageSequenceId) -> bool {
        let state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        state.entries.contains_key(&sequence) || state.in_flight.contains_key(&sequence)
    }

    pub(crate) fn cached(
        &self, sequence: ImageSequenceId, frame: ImageFrameIndex, limit: ImageSizeLimit,
    ) -> Result<Option<ImageSequenceFrame>, OversizedImage> {
        let mut state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let Some(entry) = state.entry_for(sequence) else { return Ok(None) };
        let decoded = Arc::clone(&entry.sequence);
        drop(state);
        if let Some(first) = decoded.frames.first() {
            let extent = ImageNativeExtent::new(first.width, first.height);
            if !limit.permits(extent) { return Err(OversizedImage::new(extent, limit)); }
        }
        Ok(decoded.frame(frame))
    }

    pub fn resolve(
        &self,
        sequence: ImageSequenceId,
        data: &[u8],
        frame: ImageFrameIndex,
    ) -> ImageSequenceResolution {
        self.resolve_with(sequence, frame, || decode_for_frame(data, frame, self.max_bytes))
    }

    fn resolve_with(
        &self,
        sequence: ImageSequenceId,
        frame: ImageFrameIndex,
        decode: impl FnOnce() -> Option<Arc<DecodedImageSequence>>,
    ) -> ImageSequenceResolution {
        let decode_lease = {
            let mut state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            if let Some(entry) = state.entry_for(sequence) {
                let decoded = Arc::clone(&entry.sequence);
                drop(state);
                return decoded.resolve(frame);
            }
            state.begin_decode(sequence);
            DecodeLease {
                cache: self,
                sequence,
            }
        };

        let Some(decoded) = decode() else {
            return if frame.is_first() {
                ImageSequenceResolution::NotAnimated
            } else {
                ImageSequenceResolution::MissingFrame
            };
        };
        decode_lease.publish(decoded).resolve(frame)
    }

    fn publish_decoded(
        &self,
        sequence: ImageSequenceId,
        decoded: Arc<DecodedImageSequence>,
    ) -> Arc<DecodedImageSequence> {
        let mut state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if state.is_retired(sequence) {
            return decoded;
        }
        if let Some(entry) = state.entries.get(&sequence) {
            // A duplicate decode must return the same sequence every subsequent
            // hit will serve, including its frame count and delay metadata.
            return Arc::clone(&entry.sequence);
        }
        let memory_size = decoded.decoded_bytes;
        if memory_size > self.max_bytes || decoded.extension_bytes > self.max_bytes {
            return decoded;
        }
        // Bound extension storage separately so the decoded byte limit stays exact.
        while state.total_bytes.saturating_add(memory_size) > self.max_bytes
            || state.extension_bytes.saturating_add(decoded.extension_bytes) > self.max_bytes {
            let Some(victim) = state
                .entries
                .iter()
                .filter(|(_, entry)| entry.memory_size() > 0)
                .min_by_key(|(id, entry)| (entry.last_access, **id))
                .map(|(id, _)| *id)
            else {
                break;
            };
            state.remove(victim);
        }
        let stamp = state.next_access();
        state.total_bytes = state.total_bytes.saturating_add(memory_size);
        state.extension_bytes += decoded.extension_bytes;
        state.entries.insert(
            sequence,
            SequenceCacheEntry {
                sequence: Arc::clone(&decoded),
                last_access: stamp,
            },
        );
        decoded
    }

    pub fn retire(&self, retirement: ImageSequenceRetirement) {
        let ImageSequenceRetirement::One(sequence) = retirement;
        let mut state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        state.remove(sequence);
        if state.in_flight.contains_key(&sequence) {
            state.retired.insert(sequence);
        }
    }

    #[cfg(test)]
    fn contains(&self, sequence: ImageSequenceId) -> bool {
        self.state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .entries
            .contains_key(&sequence)
    }

    #[cfg(test)]
    fn stats(&self) -> ImageSequenceCacheStats {
        let state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        ImageSequenceCacheStats {
            hits: state.hits,
            misses: state.misses,
        }
    }

    pub fn publish_size_snapshot(&self, snapshot: &std::sync::atomic::AtomicU64) {
        let state = self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        snapshot.store(
            (state.total_bytes + state.extension_bytes) as u64,
            std::sync::atomic::Ordering::Release,
        );
    }

    #[cfg(test)]
    pub fn resident_bytes(&self) -> usize {
        self.state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .total_bytes
    }
}

/// Balances a cache miss independently of decoder success or panic unwinding.
struct DecodeLease<'a> {
    cache: &'a ImageSequenceCache,
    sequence: ImageSequenceId,
}

impl DecodeLease<'_> {
    fn publish(self, decoded: Arc<DecodedImageSequence>) -> Arc<DecodedImageSequence> {
        self.cache.publish_decoded(self.sequence, decoded)
    }
}

impl Drop for DecodeLease<'_> {
    fn drop(&mut self) {
        let mut state = self
            .cache
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        state.finish_decode(self.sequence);
    }
}

#[cfg(test)]
#[derive(Debug, Eq, PartialEq)]
struct ImageSequenceCacheStats {
    hits: u64,
    misses: u64,
}

fn animation_frames(data: &[u8]) -> Option<image::Frames<'_>> {
    Some(match image::guess_format(data).ok()? {
        image::ImageFormat::Gif => {
            let decoder = image::codecs::gif::GifDecoder::new(Cursor::new(data)).ok()?;
            decoder.into_frames()
        }
        image::ImageFormat::WebP => {
            let decoder = image::codecs::webp::WebPDecoder::new(Cursor::new(data)).ok()?;
            if !decoder.has_animation() {
                return None;
            }
            decoder.into_frames()
        }
        image::ImageFormat::Png => {
            let decoder = image::codecs::png::PngDecoder::new(Cursor::new(data)).ok()?;
            if !decoder.is_apng().ok()? {
                return None;
            }
            decoder.apng().ok()?.into_frames()
        }
        _ => return None,
    })
}

// Once a sequence cannot be cached, release its other frames immediately.
// Still walk to the end for the exact frame count and late decoder errors.
fn decode_for_frame(
    data: &[u8],
    frame: ImageFrameIndex,
    max_bytes: usize,
) -> Option<Arc<DecodedImageSequence>> {
    let wanted = usize::try_from(frame.get()).unwrap_or(usize::MAX);
    let mut frames = Vec::new();
    let mut count = 0;
    let mut decoded_bytes = 0_usize;
    let animation = animation_frames(data)?;
    let mut extensions = gif_extensions(data).fuse();
    let mut extension_bytes = 0;
    let mut keep_all = true;
    romacs_display_protocol::call_count::count("image.animation.walk");
    for result in animation {
        romacs_display_protocol::call_count::count("image.animation.frame");
        let next = result.ok()?;
        decoded_bytes = decoded_bytes.checked_add(next.buffer().len())?;
        // Inspect borrowed, disjoint slices before copying any payload. Once
        // admission fails, only scan far enough to reach the requested frame.
        let bytes = if keep_all || count <= wanted {
            extensions.next().unwrap_or_default()
        } else {
            &[]
        };
        extension_bytes += bytes.len();
        if keep_all && (decoded_bytes > max_bytes || extension_bytes > max_bytes) {
            keep_all = false;
            frames = frames.into_iter().nth(wanted).into_iter().collect();
        }
        if keep_all || count == wanted {
            let (numerator, denominator) = next.delay().numer_denom_ms();
            let rgba = next.into_buffer();
            let (width, height) = rgba.dimensions();
            frames.push(DecodedSequenceFrame {
                width,
                height,
                rgba: rgba.into_raw().into(),
                delay: ImageFrameDelay::milliseconds(numerator, denominator)?,
                extensions: bytes.into(),
            });
        }
        count += 1;
    }
    let first = if keep_all { 0 } else { wanted };
    (count > 0).then(|| Arc::new(DecodedImageSequence { frames, first, count, decoded_bytes, extension_bytes }))
}

/// Each frame's leading extension bytes. Skip compressed pixels by length,
/// without copying them. The GIF header includes an optional global palette.
fn gif_extensions(data: &[u8]) -> impl Iterator<Item = &[u8]> {
    let mut remaining = data.get(13..).filter(|_| data.starts_with(b"GIF")).and_then(|bytes| {
        romacs_display_protocol::call_count::count("image.gif.scan");
        bytes.get(palette(data[10])..)
    }).unwrap_or_default();
    std::iter::from_fn(move || {
        let start = remaining;
        while remaining.first() == Some(&0x21) {
            remaining = skip_blocks(remaining.get(2..)?)?;
        }
        let extensions = &start[..start.len() - remaining.len()];
        if remaining.first() != Some(&0x2c) { return None; }
        // Image descriptor, local palette and LZW code size.
        remaining = remaining.get(9).and_then(|&flags| remaining.get(11 + palette(flags)..))
            .and_then(skip_blocks).unwrap_or_default();
        Some(extensions)
    })
}

fn palette(flags: u8) -> usize {
    if flags & 0x80 == 0 { 0 } else { 6 << (flags & 7) }
}

fn skip_blocks(mut bytes: &[u8]) -> Option<&[u8]> {
    loop {
        let (&len, rest) = bytes.split_first()?;
        if len == 0 { return Some(rest); }
        bytes = rest.get(usize::from(len)..)?;
    }
}

/// GNU lists the blocks last first, with label zero on continuations.
fn blocks(mut bytes: &[u8]) -> Vec<(u8, Vec<u8>)> {
    let mut result = Vec::new();
    while let [0x21, label, rest @ ..] = bytes {
        let mut code = *label;
        bytes = rest;
        while let Some((&len, rest)) = bytes.split_first() {
            bytes = rest;
            if len == 0 { break; }
            let Some((block, rest)) = bytes.split_at_checked(usize::from(len)) else { break };
            result.push((code, block.to_vec()));
            code = 0;
            bytes = rest;
        }
    }
    result.reverse();
    result
}

pub(crate) fn extensions(data: &[u8], index: usize) -> Vec<(u8, Vec<u8>)> {
    gif_extensions(data).nth(index).map_or_else(Vec::new, blocks)
}

#[cfg(test)]
#[path = "image_sequence/tests/image_sequence_test.rs"]
mod tests;
