//! The `AppKit` reader against real pasteboards of its own, never the user's
//! general one.  They need a window server session, as the pasteboard server
//! does.

use super::*;
use crate::clipboard::contract_tests::assert_image_contract;

/// A 4x4 PNG, encoded without `AppKit`.
fn png() -> Vec<u8> {
    let mut encoded = std::io::Cursor::new(Vec::new());
    ::image::RgbaImage::from_pixel(4, 4, ::image::Rgba([0x20, 0x40, 0x80, 0xff]))
        .write_to(&mut encoded, ::image::ImageFormat::Png)
        .unwrap();
    encoded.into_inner()
}

/// The same image as `AppKit` writes TIFF.
fn tiff() -> Vec<u8> {
    NSBitmapImageRep::imageRepWithData(&NSData::with_bytes(&png()))
        .and_then(|image| image.TIFFRepresentation())
        .expect("AppKit re-encodes the fixture as TIFF")
        .to_vec()
}

/// Run TEST on a private pasteboard holding CONTENTS, (type, bytes) pairs.
fn with_pasteboard(contents: &[(&str, Vec<u8>)], test: impl FnOnce(&NSPasteboard)) {
    let pasteboard = NSPasteboard::pasteboardWithUniqueName();
    pasteboard.clearContents();
    for (uti, bytes) in contents {
        assert!(
            pasteboard.setData_forType(Some(&NSData::with_bytes(bytes)), &NSString::from_str(uti)),
            "the pasteboard takes {uti}"
        );
    }
    test(&pasteboard);
    pasteboard.clearContents();
}

fn request(mime: &str, limit: usize) -> ImageRequest {
    ImageRequest::new(mime, limit).unwrap()
}

#[test]
fn a_png_owner_satisfies_the_image_contract() {
    autoreleasepool(|_| {
        with_pasteboard(&[("public.png", png())], |pasteboard| {
            assert_image_contract(
                &png(),
                || offer_in_pool(pasteboard),
                |request| read_image_in_pool(pasteboard, request),
            );
        });
    });
}

#[test]
fn a_tiff_only_pasteboard_offers_and_answers_png() {
    autoreleasepool(|_| {
        let tiff = tiff();
        with_pasteboard(&[("public.tiff", tiff.clone())], |pasteboard| {
            let mimes = offer_in_pool(pasteboard).into_mimes();
            assert!(mimes.iter().any(|mime| mime == PNG), "{mimes:?}");
            assert_eq!(
                read_image_in_pool(pasteboard, &request(TIFF, 1 << 20)).into_bytes(),
                Ok(Some(tiff)),
                "a TIFF read is the owner's own bytes"
            );
            let converted = read_image_in_pool(pasteboard, &request(PNG, 1 << 20))
                .into_bytes()
                .unwrap()
                .expect("an offered PNG reads back");
            assert_eq!(
                ::image::load_from_memory_with_format(&converted, ::image::ImageFormat::Png)
                    .unwrap()
                    .to_rgba8()
                    .dimensions(),
                (4, 4)
            );
            assert_eq!(
                read_image_in_pool(pasteboard, &request(PNG, 8)),
                ImageRead::TooLarge { limit: 8 },
                "the limit holds for converted bytes"
            );
        });
    });
}

#[test]
fn a_pasteboard_without_images_offers_none() {
    autoreleasepool(|_| {
        with_pasteboard(&[], |pasteboard| {
            assert_eq!(offer_in_pool(pasteboard), ClipboardOffer::default());
            assert_eq!(read_image_in_pool(pasteboard, &request(PNG, 1024)), ImageRead::NotOffered);
        });
        with_pasteboard(&[("public.utf8-plain-text", b"caption".to_vec())], |pasteboard| {
            assert_eq!(offer_in_pool(pasteboard).into_mimes(), ["text/plain;charset=utf-8"]);
            assert_eq!(read_image_in_pool(pasteboard, &request(PNG, 1024)), ImageRead::NotOffered);
        });
    });
}
