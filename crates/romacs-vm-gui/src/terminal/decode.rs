//! Bytes a program sent become RGBA pixels, or an error. No bound is left to
//! the sender: every size is checked before memory is taken for it.

use std::io::Cursor;

use flate2::{Decompress, FlushDecompress, Status};
use png::Transformations;

use super::kitty::{INVALID, LIMIT, Result};

const MAX_SIDE: u32 = 16_384;
pub(super) const MAX_RGBA: u64 = 256_000_000;
const MAX_ENCODED: usize = 64_000_000;
/// What the PNG decoder may take for itself: a row, a palette, metadata.
const PNG_SCRATCH: usize = 8 << 20;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Encoding {
    Raw { width: u32, height: u32, rgb: bool, zlib: bool },
    Png,
}

#[derive(Debug)]
pub(super) struct Image {
    pub width: u32,
    pub height: u32,
    pub rgba: Vec<u8>,
    /// No pixel lets the background through.
    pub opaque: bool,
}

fn rgba_size(width: u32, height: u32, most: u64) -> Result<usize> {
    let sides = 1..=MAX_SIDE;
    if !sides.contains(&width) || !sides.contains(&height) {
        return Err(LIMIT);
    }
    let size = 4 * u64::from(width) * u64::from(height);
    if size <= most { usize::try_from(size).map_err(|_| LIMIT) } else { Err(LIMIT) }
}

impl Encoding {
    /// The most bytes an upload may bring. Raw pixels need exactly this many.
    pub(super) fn limit(&self) -> Result<usize> {
        match *self {
            Self::Raw { width, height, rgb, zlib } => {
                let size = rgba_size(width, height, MAX_RGBA)?;
                Ok(if zlib { MAX_ENCODED } else { raw_size(size, rgb) })
            }
            Self::Png => Ok(MAX_ENCODED),
        }
    }
}

fn raw_size(rgba: usize, rgb: bool) -> usize {
    if rgb { rgba / 4 * 3 } else { rgba }
}

/// The image, unless its pixels take more than MOST bytes.
pub(super) fn decode(encoding: &Encoding, bytes: Vec<u8>, most: u64) -> Result<Image> {
    let (width, height, rgba) = match *encoding {
        Encoding::Raw { width, height, rgb, zlib } => {
            let size = rgba_size(width, height, most)?;
            let raw = raw_size(size, rgb);
            let pixels = if zlib { inflate(&bytes, raw, size)? } else { bytes };
            (width, height, expand_raw(pixels, raw, size)?)
        }
        Encoding::Png => decode_png(&bytes, most)?,
    };
    let opaque = rgba.chunks_exact(4).fold(255, |all, pixel| all & pixel[3]) == 255;
    Ok(Image { width, height, rgba, opaque })
}

/// Exactly `size` bytes, in a buffer with room for `room`.
fn inflate(bytes: &[u8], size: usize, room: usize) -> Result<Vec<u8>> {
    let mut pixels = vec![0; room];
    let mut stream = Decompress::new(true);
    let status = stream.decompress(bytes, &mut pixels[..size], FlushDecompress::Finish).map_err(|_| INVALID)?;
    let whole = stream.total_out() == size as u64 && stream.total_in() == bytes.len() as u64;
    if status != Status::StreamEnd || !whole {
        return Err(INVALID);
    }
    pixels.truncate(size);
    Ok(pixels)
}

fn expand_raw(mut pixels: Vec<u8>, raw: usize, rgba: usize) -> Result<Vec<u8>> {
    if pixels.len() != raw {
        return Err(INVALID);
    }
    if raw < rgba {
        pixels.reserve_exact(rgba - raw);
        pixels.resize(rgba, 0);
        widen(&mut pixels, |[r, g, b]| [r, g, b, 255]);
    }
    Ok(pixels)
}

/// Turns the N-byte pixels at the front of `rgba` into RGBA, in place.
fn widen<const N: usize>(rgba: &mut [u8], pixel: impl Fn([u8; N]) -> [u8; 4]) {
    for at in (0..rgba.len() / 4).rev() {
        if let Some(&from) = rgba[N * at..].first_chunk() {
            rgba[4 * at..][..4].copy_from_slice(&pixel(from));
        }
    }
}

fn decode_png(bytes: &[u8], most: u64) -> Result<(u32, u32, Vec<u8>)> {
    let mut decoder = png::Decoder::new_with_limits(Cursor::new(bytes), png::Limits { bytes: PNG_SCRATCH });
    decoder.set_transformations(Transformations::EXPAND | Transformations::STRIP_16 | Transformations::ALPHA);
    decoder.set_ignore_text_chunk(true);
    decoder.set_ignore_iccp_chunk(true);
    let header = decoder.read_header_info().map_err(|_| INVALID)?;
    let (width, height) = (header.width, header.height);
    let size = rgba_size(width, height, most)?;
    let mut reader = decoder.read_info().map_err(|_| INVALID)?;
    let mut rgba = vec![0; size];
    let frame = reader.next_frame(&mut rgba).map_err(|_| INVALID)?;
    reader.finish().map_err(|_| INVALID)?;
    match frame.color_type {
        png::ColorType::Rgba => {}
        png::ColorType::GrayscaleAlpha => widen(&mut rgba, |[grey, alpha]| [grey, grey, grey, alpha]),
        _ => return Err(INVALID),
    }
    Ok((width, height, rgba))
}

#[cfg(test)]
mod tests {
    use std::io::Write;

    use super::*;

    const RGB: Encoding = Encoding::Raw { width: 2, height: 1, rgb: true, zlib: false };
    const ZLIB: Encoding = Encoding::Raw { width: 2, height: 1, rgb: true, zlib: true };
    const PIXELS: [u8; 6] = [1, 2, 3, 4, 5, 6];

    fn deflate(bytes: &[u8]) -> Vec<u8> {
        let mut encoder = flate2::write::ZlibEncoder::new(Vec::new(), flate2::Compression::default());
        encoder.write_all(bytes).unwrap();
        encoder.finish().unwrap()
    }

    /// A PNG two pixels wide and one high, one image per frame.
    fn png(color: png::ColorType, depth: png::BitDepth, extra: [&[u8]; 2], frames: &[&[u8]]) -> Vec<u8> {
        let mut bytes = Vec::new();
        let mut encoder = png::Encoder::new(&mut bytes, 2, 1);
        encoder.set_color(color);
        encoder.set_depth(depth);
        let [palette, transparent] = extra;
        if !palette.is_empty() {
            encoder.set_palette(palette);
        }
        if !transparent.is_empty() {
            encoder.set_trns(transparent);
        }
        if frames.len() > 1 {
            encoder.set_animated(u32::try_from(frames.len()).unwrap(), 0).unwrap();
        }
        let mut writer = encoder.write_header().unwrap();
        for frame in frames {
            writer.write_image_data(frame).unwrap();
        }
        writer.finish().unwrap();
        bytes
    }

    fn rgb_png() -> Vec<u8> {
        png(png::ColorType::Rgb, png::BitDepth::Eight, [&[]; 2], &[&PIXELS])
    }

    fn chunk(kind: [u8; 4], data: &[u8]) -> Vec<u8> {
        let named = [&kind[..], data].concat();
        let mut checksum = flate2::Crc::new();
        checksum.update(&named);
        let length = u32::try_from(data.len()).unwrap();
        [&length.to_be_bytes()[..], &named, &checksum.sum().to_be_bytes()].concat()
    }

    /// The same file saying it is `size` large, with a valid checksum.
    fn claiming(mut bytes: Vec<u8>, size: [u32; 2]) -> Vec<u8> {
        bytes[16..20].copy_from_slice(&size[0].to_be_bytes());
        bytes[20..24].copy_from_slice(&size[1].to_be_bytes());
        let header = chunk(*b"IHDR", &bytes[16..29]);
        bytes[8..33].copy_from_slice(&header);
        bytes
    }

    /// The same file with `size` bytes of metadata after its header.
    fn describing(mut bytes: Vec<u8>, kind: [u8; 4], size: usize) -> Vec<u8> {
        bytes.splice(33..33, chunk(kind, &vec![b'a'; size]));
        bytes
    }

    /// Grey 9, then grey 200 made transparent. Of the seven passes of an
    /// interlaced image this small only the first and the sixth have a pixel.
    fn interlaced() -> Vec<u8> {
        [
            b"\x89PNG\r\n\x1a\n".to_vec(),
            chunk(*b"IHDR", &[0, 0, 0, 2, 0, 0, 0, 1, 8, 0, 0, 0, 1]),
            chunk(*b"tRNS", &[0, 200]),
            chunk(*b"IDAT", &deflate(&[0, 9, 0, 200])),
            chunk(*b"IEND", &[]),
        ]
        .concat()
    }

    #[test]
    fn terminal_images_of_every_encoding_become_rgba() {
        use png::{BitDepth, ColorType};
        let solid = [1, 2, 3, 255, 4, 5, 6, 255];
        let cases = [
            ("rgb", RGB, PIXELS.to_vec(), solid),
            ("zlib", ZLIB, deflate(&PIXELS), solid),
            (
                "rgba",
                Encoding::Raw { width: 2, height: 1, rgb: false, zlib: false },
                vec![1, 2, 3, 255, 4, 5, 6, 254],
                [1, 2, 3, 255, 4, 5, 6, 254],
            ),
            ("rgb png", Encoding::Png, rgb_png(), solid),
            (
                "palette with a transparent entry",
                Encoding::Png,
                png(ColorType::Indexed, BitDepth::One, [&PIXELS, &[255, 7]], &[&[0b0100_0000]]),
                [1, 2, 3, 255, 4, 5, 6, 7],
            ),
            (
                "grey, 16 bit",
                Encoding::Png,
                png(ColorType::Grayscale, BitDepth::Sixteen, [&[]; 2], &[&[9, 0, 200, 0]]),
                [9, 9, 9, 255, 200, 200, 200, 255],
            ),
            ("interlaced grey with a transparent one", Encoding::Png, interlaced(), [9, 9, 9, 255, 200, 200, 200, 0]),
            ("9 MB of text", Encoding::Png, describing(rgb_png(), *b"tEXt", 9_000_000), solid),
            ("9 MB of colour profile", Encoding::Png, describing(rgb_png(), *b"iCCP", 9_000_000), solid),
            (
                "animated: its first picture",
                Encoding::Png,
                png(ColorType::Rgb, BitDepth::Eight, [&[]; 2], &[&PIXELS, &[0; 6]]),
                solid,
            ),
        ];
        for (name, encoding, bytes, rgba) in cases {
            let image = decode(&encoding, bytes, MAX_RGBA).expect(name);
            assert_eq!((image.width, image.height, &image.rgba[..]), (2, 1, &rgba[..]), "{name}");
            assert_eq!(image.opaque, rgba[7] == 255, "{name}");
        }
    }

    #[test]
    fn terminal_images_cut_off_or_lying_about_their_size_are_refused() {
        let cut = |bytes: &[u8], less: usize| bytes[..bytes.len() - less].to_vec();
        let zlib = deflate(&PIXELS);
        let large = |width, height| Encoding::Raw { width, height, rgb: false, zlib: true };
        let cases = [
            ("raw, short", RGB, cut(&PIXELS, 1), INVALID),
            ("raw, long", RGB, vec![0; 7], INVALID),
            ("zlib, all pixels but no end", ZLIB, cut(&zlib, 1), INVALID),
            ("zlib, something after it", ZLIB, [&zlib[..], &[0]].concat(), INVALID),
            ("zlib, one byte more", ZLIB, deflate(&[0; 7]), INVALID),
            ("zlib, one byte less", ZLIB, deflate(&[0; 5]), INVALID),
            ("png, all pixels but no end", Encoding::Png, cut(&rgb_png(), 1), INVALID),
            ("png, larger than its pixels", Encoding::Png, claiming(rgb_png(), [2, 2]), INVALID),
            ("png, 9 MB to keep", Encoding::Png, describing(rgb_png(), *b"eXIf", 9_000_000), INVALID),
            ("png, too wide", Encoding::Png, claiming(rgb_png(), [16_385, 1]), LIMIT),
            ("png, too many bytes", Encoding::Png, claiming(rgb_png(), [16_000, 16_001]), LIMIT),
            ("raw, too high", large(1, 16_385), zlib.clone(), LIMIT),
            ("raw, too many bytes", large(16_000, 16_001), zlib, LIMIT),
        ];
        for (name, encoding, bytes, error) in cases {
            assert_eq!(decode(&encoding, bytes, MAX_RGBA).err(), Some(error), "{name}");
        }
    }

    /// The store stops an upload here, and knows a complete raw image by it.
    #[test]
    fn terminal_image_uploads_have_a_byte_limit() {
        assert_eq!(RGB.limit(), Ok(6));
        assert_eq!(ZLIB.limit(), Ok(64_000_000));
        assert_eq!(Encoding::Png.limit(), Ok(64_000_000));
        assert_eq!(Encoding::Raw { width: 0, height: 1, rgb: true, zlib: true }.limit(), Err(LIMIT));
    }
}
