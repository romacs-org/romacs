use super::*;
use romacs_display_protocol::{ImageFrameIndex, ImageSequenceId, ImageSequenceRetirement};

fn sequence(id: u64) -> ImageSequenceId {
    ImageSequenceId::new(id).expect("test sequence ids are non-zero")
}

#[test]
fn concurrent_duplicate_decode_returns_the_published_sequence() {
    let cache = ImageSequenceCache::new();
    let ready = std::sync::Barrier::new(2);
    let published = std::sync::Barrier::new(2);
    std::thread::scope(|scope| {
        let late = scope.spawn(|| {
            cache.resolve_with(
                sequence(1),
                ImageFrameIndex::new(0),
                || {
                    ready.wait();
                    published.wait();
                    Some(DecodedImageSequence::from_frames(
                        vec![(1, 1, vec![0, 0, 255, 255]); 3],
                        ImageFrameDelay::milliseconds(40, 1).unwrap(),
                    ))
                },
            )
        });
        ready.wait();
        let winner = cache
            .resolve_with(
                sequence(1),
                ImageFrameIndex::new(0),
                || {
                    Some(DecodedImageSequence::from_frames(
                        vec![(1, 1, vec![255, 0, 0, 255]); 2],
                        ImageFrameDelay::milliseconds(20, 1).unwrap(),
                    ))
                },
            )
            .expect_frame("winner");
        published.wait();
        let loser = late.join().unwrap().expect_frame("coalesced duplicate");
        assert_eq!(loser.rgba(), winner.rgba());
        let (_, metadata) = loser.into_parts();
        assert_eq!(metadata.frame_count(), Some(2));
        assert_eq!(metadata.frame_delay(), ImageFrameDelay::milliseconds(20, 1));
    });
}

#[test]
fn decoder_panic_does_not_leave_retirement_fenced_forever() {
    let cache = ImageSequenceCache::new();
    let id = sequence(1);
    let panic = std::panic::catch_unwind(|| {
        cache.resolve_with(
            id,
            ImageFrameIndex::new(0),
            || panic!("decoder failed"),
        );
    });
    assert!(panic.is_err());
    cache.retire(ImageSequenceRetirement::One(id));
    cache
        .resolve(id, &animated_gif_bytes(), ImageFrameIndex::new(0))
        .expect_frame("subsequent decode");
    assert!(
        cache.contains(id),
        "completed panic must release its decode lease"
    );
}

fn animated_gif_bytes() -> Vec<u8> {
    let mut bytes = Vec::new();
    {
        let mut encoder = image::codecs::gif::GifEncoder::new(&mut bytes);
        let frames = [
            image::Frame::from_parts(
                image::RgbaImage::from_pixel(2, 1, image::Rgba([0xff, 0, 0, 0xff])),
                0,
                0,
                image::Delay::from_numer_denom_ms(20, 1),
            ),
            image::Frame::from_parts(
                image::RgbaImage::from_pixel(2, 1, image::Rgba([0, 0xff, 0, 0xff])),
                0,
                0,
                image::Delay::from_numer_denom_ms(40, 1),
            ),
        ];
        encoder.encode_frames(frames).unwrap();
    }
    bytes
}

#[test]
fn sequence_cache_decodes_once_and_reuses_composited_frames() {
    let cache = ImageSequenceCache::with_max_bytes(1024 * 1024);
    let sequence = sequence(1);
    let bytes = animated_gif_bytes();

    let first = cache
        .resolve(sequence, &bytes, ImageFrameIndex::new(0))
        .expect_frame("first frame");
    let second = cache
        .resolve(sequence, &bytes, ImageFrameIndex::new(1))
        .expect_frame("second frame");

    assert_eq!(first.rgba(), [0xff, 0, 0, 0xff, 0xff, 0, 0, 0xff]);
    assert_eq!(second.rgba(), [0, 0xff, 0, 0xff, 0, 0xff, 0, 0xff]);
    assert_eq!(
        cache.stats(),
        ImageSequenceCacheStats { hits: 1, misses: 1 }
    );
}

#[test]
fn retirement_prevents_a_late_decode_from_repopulating_stale_identity() {
    let cache = ImageSequenceCache::with_max_bytes(1024 * 1024);
    let old = sequence(4);
    let future = sequence(5);
    let bytes = animated_gif_bytes();
    let ready = std::sync::Barrier::new(2);
    let retired = std::sync::Barrier::new(2);
    std::thread::scope(|scope| {
        let late = scope.spawn(|| {
            cache.resolve_with(
                old,
                ImageFrameIndex::new(0),
                || {
                    ready.wait();
                    retired.wait();
                    decode_for_frame(&bytes, ImageFrameIndex::new(0), DEFAULT_SEQUENCE_CACHE_BYTES)
                },
            )
        });
        ready.wait();
        cache.retire(ImageSequenceRetirement::One(old));
        cache
            .resolve(future, &bytes, ImageFrameIndex::new(0))
            .expect_frame("future sequence remains live");
        retired.wait();
        late.join()
            .unwrap()
            .expect_frame("retired decode may finish for its caller");
    });

    assert!(!cache.contains(old));
    assert!(cache.contains(future));
}

#[test]
fn sequence_cache_has_an_exact_decoded_byte_budget_and_does_not_keep_stills() {
    let cache = ImageSequenceCache::with_max_bytes(16);
    let bytes = animated_gif_bytes();
    cache.resolve(sequence(1), &bytes, ImageFrameIndex::new(0));
    assert_eq!(cache.resident_bytes(), 16);

    cache.resolve(sequence(2), &bytes, ImageFrameIndex::new(0));
    assert!(!cache.contains(sequence(1)));
    assert!(cache.contains(sequence(2)));
    assert_eq!(cache.resident_bytes(), 16);

    let still = image::DynamicImage::ImageRgba8(image::RgbaImage::from_pixel(
        1,
        1,
        image::Rgba([0, 0, 0, 0xff]),
    ));
    let mut encoded = std::io::Cursor::new(Vec::new());
    still
        .write_to(&mut encoded, image::ImageFormat::Png)
        .unwrap();
    assert!(matches!(
        cache.resolve(sequence(3), encoded.get_ref(), ImageFrameIndex::new(0),),
        ImageSequenceResolution::NotAnimated
    ));
    assert!(!cache.contains(sequence(3)));
}

#[test]
fn over_budget_decode_keeps_just_the_requested_frame_and_full_metadata() {
    let bytes = animated_gif_bytes();
    for budget in [0, 8, 15] {
        let cache = ImageSequenceCache::with_max_bytes(budget);
        for (index, color, delay) in [(0, [255, 0, 0, 255], 20), (1, [0, 255, 0, 255], 40)] {
            let frame = ImageFrameIndex::new(index);
            let decoded = decode_for_frame(&bytes, frame, budget).expect("animated GIF");
            assert_eq!(decoded.frames.len(), 1);
            let (rgba, metadata) = cache.resolve(sequence(1), &bytes, frame)
                .expect_frame("selected frame").into_parts();
            assert_eq!(rgba, color.repeat(2));
            assert_eq!(metadata.frame_count(), Some(2));
            assert_eq!(metadata.frame_delay(), ImageFrameDelay::milliseconds(delay, 1));
            assert!(!cache.contains(sequence(1)));
        }
        assert!(matches!(
            cache.resolve(sequence(1), &bytes, ImageFrameIndex::new(u64::MAX)),
            ImageSequenceResolution::MissingFrame
        ));
    }
}

const ANIM: &[u8] = include_bytes!("../../../../romacs-vm-gui/harness/fixtures/images/anim.gif");

#[test]
fn gif_extension_data_is_the_frames_blocks_last_first() {
    // Pinned GNU: (extension-data (249 "\0\n\0\0" 0 "\1\0\0" 255 "NETSCAPE2.0")).
    let first = vec![(249, b"\0\n\0\0".to_vec()), (0, b"\x01\0\0".to_vec()), (255, b"NETSCAPE2.0".to_vec())];
    assert_eq!(extensions(ANIM, 0), first);
    assert_eq!(extensions(ANIM, 1), vec![(249, b"\0\x1e\0\0".to_vec())]);
    assert_eq!(extensions(ANIM, 9), vec![]);
    assert_eq!(extensions(&ANIM[..20], 0), vec![]);
}

#[test]
fn oversized_gif_comment_keeps_only_the_requested_frame_before_publication() {
    // Both canvases fit in 16 bytes. Only the second frame has a large comment.
    let mut bytes = animated_gif_bytes();
    let second = bytes.windows(3).rposition(|w| w == [0x21, 0xf9, 4]).unwrap();
    let mut comment = vec![0x21, 0xfe, 64];
    comment.extend([b'x'; 64]);
    comment.push(0);
    bytes.splice(second..second, comment);
    let decoder = crate::decode::SemanticImageDecoder {
        sequences: Arc::new(ImageSequenceCache::with_max_bytes(32)),
        ..Default::default()
    };
    let cache = &decoder.sequences;
    let index = ImageFrameIndex::new(0);
    let first = cache.resolve_with(sequence(1), index, || {
        let animation = decode_for_frame(&bytes, index, cache.max_bytes)?;
        let retained: usize = animation.frames.iter().map(|frame| frame.extensions.len()).sum();
        assert_eq!(retained, 8, "only the first graphic control extension");
        Some(animation)
    }).expect_frame("small first frame");
    assert_eq!(first.rgba(), [255, 0, 0, 255].repeat(2));
    assert_eq!(first.extensions, [(249, vec![8, 2, 0, 0])]);
    assert_eq!(first.embedded.frame_count(), Some(2));
    cache.publish_size_snapshot(&decoder.sequence_bytes);
    assert_eq!(decoder.cached_size_bytes(), 0);

    let last = cache.resolve(sequence(1), &bytes, ImageFrameIndex::new(1)).expect_frame("large comment");
    assert_eq!(last.extensions, [(249, vec![8, 4, 0, 0]), (254, vec![b'x'; 64])]);
    assert!(!cache.contains(sequence(1)));
}
