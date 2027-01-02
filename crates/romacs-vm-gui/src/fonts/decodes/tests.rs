use super::*;

use romacs_display_protocol::{ImageFrameIndex, ImageRealization, ImageRotation, call_count::of,
    ImageColorContext, ImageSizeSpec, ImageHeuristicMask, ImageMaskPolicy, ImageSizeLimit};
use romacs_vm::ImageSource;

const GIF: &[u8] = include_bytes!("../../../harness/fixtures/images/anim.gif");

fn frame(source: ImageSource, index: u64) -> ImageQuery {
    ImageQuery {
        kind: "gif".into(), gif_extensions: Some(Arc::default()), source,
        frame: ImageFrameIndex::new(index), limit: ImageSizeLimit::UNLIMITED,
        size: ImageSizeSpec::default(), rotation: ImageRotation::None, realization: ImageRealization::default(),
        colors: ImageColorContext::default(), mask: ImageMaskPolicy::default(),
    }
}

fn texture(facts: &ImageFacts) -> u32 { u32::try_from(facts.id).unwrap() }

#[test]
fn copied_data_shares_native_frames_until_the_final_texture_is_released() {
    let mut images = Decodes::default();
    let data = |bytes: &[u8]| ImageSource::Data { bytes: bytes.to_vec(), base_uri: None };
    let walks = of("image.animation.walk");
    let first = images.decode_image(frame(data(GIF), 0)).unwrap();
    let mut next = frame(data(GIF), 1);
    next.mask = ImageMaskPolicy::Heuristic(ImageHeuristicMask::FourCorners);
    next.rotation = ImageRotation::Quarter;
    next.realization = ImageRealization::new(2.0, 1.0, 1.0);
    let second = images.decode_image(next).unwrap();
    assert_ne!(first.id, second.id);
    // Three 16x12 canvases, one application extension and three control extensions.
    assert_eq!(images.decoder.cached_size_bytes(), 3 * 16 * 12 * 4 + 19 + 3 * 8);
    assert!(second.mask && !first.mask);
    assert_eq!((second.width, second.height), (24, 32));
    assert_eq!(second.metadata.frame_count(), Some(3));
    images.release_image(texture(&first));
    assert!(images.decode_image(frame(data(GIF), 3)).is_err());
    let third = images.decode_image(frame(data(GIF), 2)).unwrap();
    assert_eq!(of("image.animation.walk") - walks, 1);
    assert_ne!(first.background, third.background);
    let mut changed = GIF.to_vec();
    changed[42] = 50;
    let other = images.decode_image(frame(data(&changed), 0)).unwrap();
    assert_ne!(first.metadata, other.metadata);
    let context = ImageSource::Data { bytes: GIF.to_vec(), base_uri: Some("file:///other/".into()) };
    let distinct = images.decode_image(frame(context, 0)).unwrap();
    assert_eq!(of("image.animation.walk") - walks, 3);
    for facts in [second, third, other, distinct] { images.release_image(texture(&facts)); }
    assert_eq!(images.decoder.cached_size_bytes(), 0);
    assert!(images.owners.current.is_empty());
}

#[test]
fn a_corrupt_late_frame_keeps_only_the_first_still_and_its_extensions() {
    let mut bytes = GIF.to_vec();
    bytes.truncate(bytes.len() - 10);
    let data = ImageSource::Data { bytes, base_uri: None };
    let mut images = Decodes::default();
    let request = frame(data.clone(), 0);
    let extensions = request.gif_extensions.clone().unwrap();
    let first = images.decode_image(request).unwrap();
    assert!(first.metadata.is_empty());
    assert_eq!(extensions.get().unwrap()[0], (249, vec![0, 10, 0, 0]));
    assert!(images.decode_image(frame(data, 1)).is_err());
    assert_eq!(images.decoder.cached_size_bytes(), 0);
}

#[test]
fn rewritten_and_replaced_animations_start_new_sequences() {
    use std::fs;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("anim.gif");
    fs::write(&path, GIF).unwrap();
    let mtime = fs::metadata(&path).unwrap().modified().unwrap();
    let query = |index| frame(ImageSource::File(path.clone()), index);
    let mut images = Decodes::default();
    let reads = of("image.source.read");
    let scans = of("image.gif.scan");
    let first = images.decode_image(query(0)).unwrap();
    let sibling = images.decode_image(query(1)).unwrap();
    images.release_image(texture(&first));
    let (queued, job) = images.prepare(query(2)).unwrap();
    assert_eq!(of("image.source.read") - reads, 1);
    assert_eq!(of("image.gif.scan") - scans, 1);

    let mut bytes = GIF.to_vec();
    bytes[42] = 50;
    bytes[114] = 50;
    fs::write(&path, bytes).unwrap();
    File::options().write(true).open(&path).unwrap().set_modified(mtime).unwrap();
    let new = images.decode_image(query(0)).unwrap();
    let late = images.decode_now(queued, job).unwrap();
    assert_ne!(new.metadata, first.metadata);
    assert_eq!(new.metadata, late.metadata);
    images.release_image(texture(&sibling));
    images.release_image(texture(&late));
    let request = query(2);
    let extensions = request.gif_extensions.clone().unwrap();
    assert_eq!(images.decode_image(request).unwrap().metadata, new.metadata);
    assert_eq!(extensions.get().unwrap()[0], (249, vec![0, 50, 0, 0]));
    assert_eq!(of("image.source.read") - reads, 3);
    let replacement = dir.path().join("replacement");
    fs::write(&replacement, GIF).unwrap();
    fs::rename(replacement, &path).unwrap();
    assert_eq!(images.decode_image(query(0)).unwrap().metadata, first.metadata);
}

#[test]
fn releasing_one_queued_texture_preserves_its_sibling_until_flush() {
    let mut images = Decodes::default();
    let (jobs, inbox) = std::sync::mpsc::channel();
    let (results, receiver) = std::sync::mpsc::channel();
    images.worker = Some(Worker { jobs, results: receiver });
    let query = |i| frame(ImageSource::Data { bytes: GIF.to_vec(), base_uri: None }, i);
    let first = images.begin_decode(query(0)).unwrap();
    let second = images.begin_decode(query(1)).unwrap();
    images.release_image(texture(&first));
    let (id, job, lease) = inbox.recv().unwrap();
    results.send((id, job.decode(&images.decoder))).unwrap();
    drop(lease);
    assert!(images.decoder.cached_size_bytes() > 0);
    images.release_image(texture(&second));
    let (id, job, lease) = inbox.recv().unwrap();
    results.send((id, job.decode(&images.decoder))).unwrap();
    drop(lease);
    images.take_sent();
    assert!(images.finished_decodes().is_empty());
    assert!(images.pending.is_empty());
    assert_eq!(images.decoder.cached_size_bytes(), 0);
}

fn plain_png() -> ImageQuery {
    let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("harness/fixtures/images/plain.png");
    ImageQuery {
        kind: "png".into(), gif_extensions: None, source: ImageSource::File(path),
        size: ImageSizeSpec::default(), rotation: ImageRotation::None,
        realization: ImageRealization::default(), colors: ImageColorContext::default(),
        mask: ImageMaskPolicy::Preserve, frame: ImageFrameIndex::new(0), limit: ImageSizeLimit::UNLIMITED,
    }
}

fn check_worker_restart(decodes: &mut Decodes, by_wait: bool) {
    // The next image may also find the thread already gone
    // before the GUI gets its final wake.
    if by_wait {
        let (jobs, inbox) = std::sync::mpsc::channel();
        let (_, results) = std::sync::mpsc::channel();
        decodes.worker = Some(Worker { jobs, results });
        drop(inbox);
    }
    // A fresh worker decodes the next image.
    let next = decodes.begin_decode(plain_png()).unwrap();
    assert!(next.pending);
    assert_eq!(decodes.finish_decode(texture(&next), &|| false).map(|facts| (facts.width, facts.height)), Ok((40, 24)));
}

/// A decode worker that stops (a panicking decode) settles each image
/// it left pending once, as an error, whether `finished_decodes` or a
/// wait finds it gone; results it sent stay, released images stay
/// dropped, and the next decode starts a fresh worker.
#[test]
fn a_stopped_decode_worker_fails_its_pending_images_once() {
    for by_wait in [false, true] {
        let woken = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let seen = woken.clone();
        let mut decodes = Decodes {
            wake: Some(std::sync::Arc::new(move || {
                seen.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            })),
            ..Decodes::default()
        };
        // The worker's ends, held here: its jobs come to INBOX.
        let (jobs, inbox) = std::sync::mpsc::channel();
        let (results, receiver) = std::sync::mpsc::channel();
        decodes.worker = Some(Worker { jobs, results: receiver });
        let outbox = Outbox { results: Some(results), landed: decodes.landed.clone(), wake: decodes.wake.clone() };
        let [ok, failed, sent_released, released, waited]: [u32; 5] = std::array::from_fn(|_| {
            let facts = decodes.begin_decode(plain_png()).unwrap();
            assert!(facts.pending);
            texture(&facts)
        });
        // Sent before it stopped: a decode, a loader error, and one
        // released after.
        let (_, request, _) = inbox.recv().unwrap();
        assert!(outbox.send(ok, Ok(request.decode(&decodes.decoder).unwrap())));
        assert!(outbox.send(failed, Err("bad".into())));
        assert!(outbox.send(sent_released, Err("unseen".into())));
        decodes.release_image(sent_released);
        decodes.release_image(released);
        drop(inbox);
        let before = woken.load(std::sync::atomic::Ordering::SeqCst);
        drop(outbox);
        assert_eq!(woken.load(std::sync::atomic::Ordering::SeqCst), before + 1, "one wake for the stop");
        if by_wait {
            assert_eq!(decodes.finish_decode(waited, &|| false).map(|_| ()), Err(WORKER_STOPPED.into()));
        }
        let mut out: Vec<_> = decodes.finished_decodes().into_iter()
            .map(|(id, result)| (id, result.map(|facts| (facts.width, facts.height, facts.pending)))).collect();
        out.sort_by_key(|(id, _)| *id);
        let mut expected = vec![(u64::from(ok), Ok((40, 24, false))), (u64::from(failed), Err("bad".to_owned()))];
        if !by_wait { expected.push((u64::from(waited), Err(WORKER_STOPPED.into()))); }
        assert_eq!(out, expected, "by_wait {by_wait}");
        assert!(decodes.worker.is_none() && decodes.pending.is_empty() && decodes.finished.is_empty());
        assert!(decodes.finished_decodes().is_empty(), "settled once");
        assert!(locked(&decodes.owners.watches).files.is_empty());
        check_worker_restart(&mut decodes, by_wait);
    }
}

#[test]
fn resized_frames_share_one_walk_and_recheck_the_native_limit() {
    use romacs_display_protocol::image_diagnostic::ImageDiagnostic;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("resize.gif");
    std::fs::write(&path, GIF).unwrap();
    let query = |index, pixels| {
        let mut request = frame(ImageSource::File(path.clone()), index);
        request.limit = ImageSizeLimit::from_axis_pixels(pixels);
        request
    };
    let mut images = Decodes::default();
    let walks = of("image.animation.walk");
    let first = images.decode_image(query(0, 32)).unwrap();
    let second = images.decode_image(query(1, 16)).unwrap();
    assert_eq!(of("image.animation.walk") - walks, 1);
    assert_ne!(first.id, second.id);
    let refused = ImageDiagnostic::InvalidSize.message();
    assert_eq!(images.decode_image(query(2, 15)).unwrap_err(), refused);
    assert_eq!(images.begin_decode(query(2, 15)).unwrap_err(), refused);
    images.release_image(texture(&first));
    images.decode_image(query(2, 64)).unwrap();
    assert_eq!(of("image.animation.walk") - walks, 1);
}
