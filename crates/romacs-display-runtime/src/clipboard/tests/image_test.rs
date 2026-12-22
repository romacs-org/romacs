use super::*;

#[test]
fn an_image_request_refuses_text_and_empty_types() {
    for mime in ["text/plain", "text/plain;charset=utf-8", "image/", "image", "", "UTF8_STRING"] {
        assert!(ImageRequest::new(mime, 1024).is_err(), "{mime:?} must be refused");
    }
    assert!(ImageRequest::new("image/png", 0).is_err());
}

#[test]
fn an_image_request_keeps_the_offered_spelling_and_parameters() {
    let request = ImageRequest::new(" Image/PNG; profile=Display ", 1024).unwrap();
    assert_eq!(request.mime(), "Image/PNG; profile=Display");
}

fn offered(names: &[&str]) -> Vec<String> {
    names.iter().map(|name| (*name).to_owned()).collect()
}

#[test]
fn an_owner_is_asked_in_its_own_spelling() {
    let request = ImageRequest::new("image/png; profile=Display", 1024).unwrap();
    let read = request.read_offered(offered(&["image/png", "Image/PNG; profile=display"]), |mime| {
        Ok(Transfer::Complete(mime.as_bytes().to_vec()))
    });
    assert_eq!(
        read,
        Ok(ImageRead::Image {
            mime: "Image/PNG; profile=display".to_owned(),
            bytes: b"Image/PNG; profile=display".to_vec()
        })
    );
}

#[test]
fn an_unoffered_type_is_never_transferred() {
    let request = ImageRequest::new("image/png", 1024).unwrap();
    let read = request.read_offered(offered(&["image/png; profile=display", "image/tiff"]), |mime| {
        panic!("{mime} must not be transferred")
    });
    assert_eq!(read, Ok(ImageRead::NotOffered));
}

#[test]
fn how_a_transfer_ends_decides_the_answer() {
    let request = ImageRequest::new("image/png", 4).unwrap();
    let read = |transfer| request.read_offered(offered(&["image/png"]), |_| transfer);
    assert_eq!(read(Ok(Transfer::TooLarge)), Ok(ImageRead::TooLarge { limit: 4 }));
    assert_eq!(read(Ok(Transfer::Refused)), Ok(ImageRead::NotOffered));
    assert_eq!(read(Err("owner stalled".to_owned())), Err("owner stalled".to_owned()));
}

#[test]
fn an_image_request_limit_is_clamped_to_the_ceiling() {
    assert_eq!(ImageRequest::new("image/png", usize::MAX).unwrap().limit(), MAX_IMAGE_BYTES);
    assert_eq!(ImageRequest::new("image/png", 10).unwrap().limit(), 10);
}

#[test]
fn an_answer_at_the_limit_is_kept_and_one_byte_over_is_refused_whole() {
    let request = ImageRequest::new("image/png", 4).unwrap();
    assert_eq!(
        request.answer("image/png", Transfer::Complete(vec![1, 2, 3, 4])),
        ImageRead::Image { mime: "image/png".to_owned(), bytes: vec![1, 2, 3, 4] }
    );
    assert_eq!(request.answer("image/png", Transfer::Complete(vec![0; 5])), ImageRead::TooLarge { limit: 4 });
}

#[test]
fn the_bridge_shape_keeps_bytes_absence_and_oversize_distinct() {
    let image = ImageRead::Image { mime: "image/tiff".to_owned(), bytes: vec![0x49, 0x49] };
    assert_eq!(image.into_bytes(), Ok(Some(vec![0x49, 0x49])));
    assert_eq!(ImageRead::NotOffered.into_bytes(), Ok(None));
    assert_eq!(
        ImageRead::TooLarge { limit: 7 }.into_bytes(),
        Err("clipboard image exceeds 7 bytes".to_owned())
    );
}

#[test]
fn x11_targets_keep_mime_names_and_drop_protocol_atoms() {
    let offer = ClipboardOffer::from_targets(&offered(&[
        "TARGETS", "TIMESTAMP", "image/png", "UTF8_STRING", "STRING", "TEXT", "text/plain;charset=utf-8", "image/png",
    ]));
    assert_eq!(offer.into_mimes(), ["image/png", "text/plain;charset=utf-8", "text/plain"]);
}

#[test]
fn appkit_types_map_to_mime_both_ways() {
    let offer = ClipboardOffer::from_names(
        ["public.tiff", "com.apple.flat-rtfd", "public.png", "public.utf8-plain-text"],
        appkit_type_mime,
    );
    assert_eq!(offer.into_mimes(), ["image/tiff", "image/png", "text/plain;charset=utf-8"]);
    assert_eq!(appkit_type_for_mime("IMAGE/PNG"), Some("public.png"));
    assert_eq!(appkit_type_for_mime("image/x-unknown"), None);
}
