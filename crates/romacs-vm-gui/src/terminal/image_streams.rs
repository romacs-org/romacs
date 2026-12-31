//! What icat, viu, chafa, timg, fastfetch and kitcat write, rebuilt from
//! recordings of the programs in an 80 by 24 terminal.

use base64::Engine;
use base64::engine::general_purpose::{STANDARD, STANDARD_NO_PAD};
use std::io::Write;

use super::seen::{Seen, cursor_of, paint, picture, plain, terminal};
use super::*;

fn zlib(bytes: &[u8]) -> Vec<u8> {
    let mut encoder = flate2::write::ZlibEncoder::new(Vec::new(), flate2::Compression::fast());
    encoder.write_all(bytes).unwrap();
    encoder.finish().unwrap()
}

fn png(width: usize, height: usize, color: png::ColorType, depth: png::BitDepth, bytes: &[u8]) -> Vec<u8> {
    let mut file = Vec::new();
    let mut encoder = png::Encoder::new(&mut file, u32::try_from(width).unwrap(), u32::try_from(height).unwrap());
    encoder.set_color(color);
    encoder.set_depth(depth);
    encoder.write_header().unwrap().write_image_data(bytes).unwrap();
    file
}

/// A file of several chunks: 16 bits a sample, the low ones noise.
fn deep_png(width: usize, height: usize) -> Vec<u8> {
    let mut noise = 1u32;
    let samples: Vec<u8> = picture(width, height, 3, paint)
        .into_iter()
        .flat_map(|high| {
            noise = noise.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
            [high, noise.to_be_bytes()[0]]
        })
        .collect();
    png(width, height, png::ColorType::Rgb, png::BitDepth::Sixteen, &samples)
}

fn rgb_png(width: usize, height: usize) -> Vec<u8> {
    png(width, height, png::ColorType::Rgb, png::BitDepth::Eight, &picture(width, height, 3, paint))
}

fn command(keys: &str, payload: &str) -> String {
    format!("\x1b_G{keys};{payload}\x1b\\")
}

/// kitten icat: unpadded, 131,072 bytes a chunk, each one a whole `a=T`, and
/// no `m` on the last.
fn icat(keys: &str, data: &[u8]) -> String {
    let data = STANDARD_NO_PAD.encode(data);
    let chunks: Vec<_> = data.as_bytes().chunks(131_072).map(|chunk| std::str::from_utf8(chunk).unwrap()).collect();
    let mut sent = String::new();
    for (i, chunk) in chunks.iter().enumerate() {
        let keys = if i == 0 { format!(",{keys}") } else { String::new() };
        let more = if i + 1 < chunks.len() { ",m=1" } else { "" };
        sent += &command(&format!("a=T,q=2{keys}{more}"), chunk);
    }
    sent
}

/// viu: 4,096 bytes a chunk. One that is alone says more will come.
fn viu(width: usize, height: usize, columns: usize, rows: usize, rgba: &[u8]) -> String {
    let data = STANDARD.encode(rgba);
    let mut sent = String::new();
    let mut rest = data.as_str();
    while !rest.is_empty() {
        let (chunk, after) = rest.split_at(rest.len().min(4096));
        let keys = if sent.is_empty() {
            format!("f=32,a=T,t=d,s={width},v={height},c={columns},r={rows},m=1")
        } else {
            format!("m={}", u8::from(!after.is_empty()))
        };
        sent += &command(&keys, chunk);
        rest = after;
    }
    sent
}

/// chafa: an empty first chunk, 680 bytes in each, an empty last one.
fn chafa(width: usize, height: usize, columns: usize, rows: usize, rgba: &[u8]) -> String {
    let mut sent = format!("\x1b_Ga=T,f=32,s={width},v={height},c={columns},r={rows},m=1,q=2;\x1b\\");
    for chunk in STANDARD.encode(rgba).as_bytes().chunks(680) {
        sent += &command("m=1", std::str::from_utf8(chunk).unwrap());
    }
    sent + "\x1b_Gm=0;\x1b\\"
}

/// timg: every image has an id, and `q=2` stands on each chunk.
fn timg(id: u32, file: &[u8]) -> String {
    let data = STANDARD.encode(file);
    let chunks: Vec<_> = data.as_bytes().chunks(4096).map(|chunk| std::str::from_utf8(chunk).unwrap()).collect();
    let mut sent = String::new();
    for (i, chunk) in chunks.iter().enumerate() {
        let keys = if i == 0 { format!("a=T,i={id},q=2,f=100") } else { "q=2".into() };
        sent += &command(&format!("{keys},m={}", u8::from(i + 1 < chunks.len())), chunk);
    }
    sent
}

/// Feed STREAM whole, byte by byte and in two at every byte of its ends, and
/// CHECK what each leaves.
fn at_every_split(stream: &str, check: impl Fn(&mut Harness)) {
    let bytes = stream.as_bytes();
    let near = |at: &usize| *at < 200 || at + 200 > bytes.len();
    for split in (0..bytes.len()).filter(near) {
        let mut h = terminal();
        for part in [&bytes[..split], &bytes[split..]] {
            h.tap.parse(&mut h.parser, &mut h.term, part);
        }
        check(&mut h);
    }
    let mut h = terminal();
    for byte in bytes.chunks(1) {
        h.tap.parse(&mut h.parser, &mut h.term, byte);
    }
    check(&mut h);
}

/// The picture is at LEFT, TOP pixels of the screen as `paint` made it.
fn assert_painted(seen: &Seen, left: usize, top: usize, width: usize, height: usize) {
    for (x, y) in [(0, 0), (width - 1, 0), (0, height - 1), (width - 1, height - 1), (width / 2, height / 3), (17, 23)] {
        assert_eq!(seen.pixel(left + x, top + y), Some(paint(x, y)), "at {x}, {y}");
    }
}

#[test]
fn icat_sends_a_large_png_in_chunks_that_each_look_like_a_new_image() {
    let sent = icat("f=100,s=300,v=200", &deep_png(300, 200));
    assert!(sent.matches("a=T").count() > 2);
    let mut h = terminal();
    h.send(&format!("\r\x1b[25C{sent}\r\n$ "));
    let seen = Seen::of(&mut h);
    assert_eq!(seen.extent(), Some([25, 0, 30, 10]));
    assert_painted(&seen, 250, 0, 300, 200);
    assert_eq!((seen.text(10).as_str(), cursor_of(&h)), ("$", (10, 2)));
    assert!(h.replies.try_recv().is_err());
}

#[test]
fn icat_centres_an_odd_image_by_an_offset_inside_its_first_cell() {
    let file = rgb_png(303, 201);
    at_every_split(&format!("\r\x1b[24C{}\r\n$ ", icat("f=100,s=303,v=201,X=3", &file)), |h| {
        let seen = Seen::of(h);
        assert_eq!(seen.extent(), Some([24, 0, 31, 11]));
        assert_painted(&seen, 243, 0, 303, 201);
        // Beside it and under it the background shows.
        for (x, y) in [(242, 0), (546, 0), (243, 201)] {
            assert_eq!(seen.pixel(x, y).map(|pixel| pixel[3]), Some(0), "{x}, {y}");
        }
        assert_eq!(cursor_of(h), (11, 2));
    });
}

#[test]
fn icat_places_an_image_without_moving_the_cursor() {
    let data = zlib(&picture(200, 133, 3, paint));
    let place = icat("f=24,o=z,C=1,s=200,v=133,z=-1", &data);
    at_every_split(&format!("text\r\x1b[3;3H{place}here"), |h| {
        let seen = Seen::of(h);
        assert_eq!(seen.extent(), Some([2, 2, 20, 7]));
        assert_painted(&seen, 20, 40, 200, 133);
        assert_eq!((seen.text(0).as_str(), cursor_of(h)), ("text", (2, 6)));
    });
}

#[test]
fn icat_shows_the_first_frame_of_an_animation() {
    let first = zlib(&picture(120, 80, 3, paint));
    let mut sent = format!("\r\x1b[34C{}", icat("f=24,o=z,s=120,v=80,I=462418998", &first));
    let other = STANDARD_NO_PAD.encode(zlib(&vec![9; 120 * 80 * 3]));
    for frame in 1..3 {
        sent += &command(&format!("a=a,s={frame},v=1,r=1,I=462418998,z=200"), "");
        sent += &command(&format!("a=f,q=2,f=24,o=z,s=120,v=80,c={frame},I=462418998,z=200"), &other);
    }
    let mut h = terminal();
    h.send(&(sent + "\r\n$ "));
    let seen = Seen::of(&mut h);
    assert_eq!(seen.extent(), Some([34, 0, 12, 4]));
    assert_painted(&seen, 340, 0, 120, 80);
    assert_eq!(cursor_of(&h), (4, 2));
    assert!(h.replies.try_recv().is_err());
}

#[test]
fn an_image_taller_than_the_screen_scrolls_its_first_rows_into_history() {
    let mut h = terminal();
    let sent = icat("f=24,o=z,s=800,v=533", &zlib(&picture(800, 533, 3, paint)));
    h.send(&format!("\r{sent}\r\n$ "));
    let seen = Seen::of(&mut h);
    // 27 rows, one more line because the image is as wide as the screen, and
    // icat's own.
    assert_eq!(seen.history().len(), 5);
    assert_eq!(seen.extent(), Some([0, 0, 80, 22]));
    assert!((-5..0).all(|line| seen.line(line).len() == 80));
    assert_eq!(seen.pixel(0, 0), Some(paint(0, 100)));
    assert_eq!(seen.pixel(799, 432), Some(paint(799, 532)));
    assert_eq!((seen.text(23).as_str(), cursor_of(&h)), ("$", (23, 2)));
}

#[test]
fn viu_never_closes_a_small_image() {
    let small = viu(30, 10, 30, 5, &plain(30, 10, 77));
    assert_eq!(small.matches("m=").count(), 1);
    at_every_split(&format!("{small}\r\n$ "), |h| {
        let seen = Seen::of(h);
        assert_eq!(seen.extent(), Some([0, 0, 30, 5]));
        assert_eq!(seen.pixel(150, 50), Some([77, 77, 77, 255]));
        assert_eq!(cursor_of(h), (5, 2));
        assert!(h.tap.deadline().is_none());
    });
}

#[test]
fn an_image_as_wide_as_the_screen_takes_one_more_line() {
    let mut h = terminal();
    h.send(&format!("{}\r\n$ ", viu(30, 20, 80, 10, &plain(30, 20, 77))));
    let seen = Seen::of(&mut h);
    assert_eq!(seen.extent(), Some([0, 0, 80, 10]));
    assert_eq!(cursor_of(&h), (11, 2));
}

#[test]
fn chafa_opens_and_closes_an_image_with_empty_chunks() {
    let sent = chafa(400, 280, 40, 14, &picture(400, 280, 4, paint));
    assert!(sent.contains("=\x1b\\\x1b_Gm=0;\x1b\\"), "the last data is padded and says more will come");
    let mut h = terminal();
    h.send(&format!("\x1b[?25l{sent}\r\n\x1b[?25h$ "));
    let mut seen = Seen::of(&mut h);
    assert_eq!(seen.extent(), Some([0, 0, 40, 14]));
    assert_painted(&seen, 0, 0, 400, 280);
    assert_eq!(cursor_of(&h), (14, 2));
    // Its animations put the cursor back with DECRC between frames.
    h.send("\x1b[H\x1b[s");
    for frame in 0..4 {
        h.send(&format!("{}\x1b[u", chafa(400, 280, 40, 14, &plain(400, 280, frame))));
        seen.update(&mut h);
        assert_eq!((seen.rasters.len(), cursor_of(&h)), (1, (0, 0)));
        assert_eq!(seen.pixel(200, 140), Some([frame, frame, frame, 255]));
    }
}

#[test]
fn timg_names_each_image_and_reuses_two_names_for_an_animation() {
    let mut h = terminal();
    let tiny = |value| png(30, 10, png::ColorType::Rgba, png::BitDepth::Eight, &plain(30, 10, value));
    h.send(&format!("{}\r\n{}\r\n$ ", timg(2_594_034_817, &deep_png(300, 200)), timg(2_594_034_818, &tiny(5))));
    let mut seen = Seen::of(&mut h);
    assert_painted(&seen, 0, 0, 300, 200);
    // One row for ten pixels of height, drawn as they are.
    assert_eq!(seen.line(10).len(), 3);
    assert_eq!(seen.pixel(29, 209), Some([5, 5, 5, 255]));
    assert_eq!(seen.pixel(29, 210).map(|pixel| pixel[3]), Some(0));
    assert_eq!(cursor_of(&h), (11, 2));

    h.send("\x1b[2J\x1b[H");
    for frame in 0..6u8 {
        let file = png(120, 80, png::ColorType::Rgba, png::BitDepth::Eight, &plain(120, 80, frame));
        h.send(&format!("{}\r\n\x1b[4A", timg(2_594_034_945 + u32::from(frame % 2), &file)));
        seen.update(&mut h);
        assert_eq!((seen.extent(), cursor_of(&h)), (Some([0, 0, 12, 4]), (0, 0)));
        assert_eq!(seen.pixel(60, 40), Some([frame, frame, frame, 255]));
        assert_eq!(seen.rasters.len(), 1);
    }
    assert!(h.replies.try_recv().is_err());
}

#[test]
fn kitcat_puts_the_chunk_flag_before_the_action() {
    let data = STANDARD.encode(deep_png(300, 200));
    let (first, mut rest) = data.split_at(4096);
    let mut sent = format!("\x1b_Gm=1,a=T,f=100;{first}\x1b\\");
    while !rest.is_empty() {
        let (chunk, after) = rest.split_at(rest.len().min(4096));
        sent += &command(&format!("m={}", u8::from(!after.is_empty())), chunk);
        rest = after;
    }
    let mut h = terminal();
    h.send(&(sent + "\r\n$ "));
    let seen = Seen::of(&mut h);
    assert_eq!(seen.extent(), Some([0, 0, 30, 10]));
    assert_painted(&seen, 0, 0, 300, 200);
    assert_eq!(cursor_of(&h), (10, 2));
}

#[test]
fn icat_goes_on_after_the_device_attributes() {
    // detect.go waits for an answer of more than three bytes.
    let mut h = terminal();
    h.send("\x1b_Ga=q,f=24,s=1,v=1,S=3,i=1;MTIz\x1b\\\x1b[c");
    let replies: Vec<_> = h.replies.try_iter().collect();
    assert_eq!(replies, ["\x1b_Gi=1;OK\x1b\\", "\x1b[?62;22c"]);
}

/// FILE in chunks of 4,096 bytes that all have the same KEYS.
fn repeated(keys: &str, file: &[u8]) -> Vec<String> {
    let data = STANDARD.encode(file);
    let chunks = data.as_bytes().chunks(4096).map(|chunk| std::str::from_utf8(chunk).unwrap());
    let last = data.len().div_ceil(4096) - 1;
    chunks.enumerate().map(|(i, chunk)| command(&format!("{keys},m={}", u8::from(i < last)), chunk)).collect()
}

#[test]
fn euporie_and_textual_image_repeat_their_keys_with_every_chunk() {
    let file = deep_png(100, 40);
    let euporie = "\x1b_Ga=p,i=1,p=1,m=0,q=2,c=10,r=2,C=1,x=0,y=0,w=100,h=40\x1b\\";
    let textual = format!("\x1b_Gq=2,a=p,U=1,i=1,c=10,r=2\x1b\\{}", super::text::text(1, 10, 2));
    for (keys, shown) in [("a=t,t=d,i=1,p=1,q=2,f=100,C=1", euporie), ("i=1,f=100,q=2", textual.as_str())] {
        let chunks = repeated(keys, &file);
        // An upload is cut off anywhere and the program started again.
        for cut in 0..chunks.len() {
            let mut h = terminal();
            h.send(&chunks[..cut].concat());
            h.send(&(chunks.concat() + shown));
            let seen = Seen::of(&mut h);
            assert_eq!(seen.extent(), Some([0, 0, 10, 2]), "{keys} after {cut} chunks");
            assert_eq!(seen.pixel(70, 30), Some(paint(70, 30)), "{keys} after {cut} chunks");
        }
    }
}

#[test]
fn raw_pixels_cut_off_after_any_chunk_start_over() {
    let keys = "a=T,q=2,f=32,s=100,v=40,m=1";
    let data = STANDARD.encode(picture(100, 40, 4, paint));
    let chunks = data.as_bytes().chunks(4096).map(|chunk| std::str::from_utf8(chunk).unwrap());
    let chunks: Vec<_> = chunks.enumerate().map(|(i, chunk)| command(if i == 0 { keys } else { "m=1" }, chunk)).collect();
    for cut in 1..chunks.len() {
        let mut h = terminal();
        h.send(&format!("{}{}{}", chunks[..cut].concat(), chunks.concat(), command("m=0", "")));
        let seen = Seen::of(&mut h);
        assert_eq!((seen.extent(), seen.pixel(70, 30)), (Some([0, 0, 10, 2]), Some(paint(70, 30))), "after {cut} chunks");
    }
}
