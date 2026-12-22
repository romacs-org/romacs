use crate::thread_comm::Reply;
use super::image::Transfer;
use super::*;

struct BlockingClipboard {
    started: Sender<()>,
    release: Receiver<()>,
}

struct BlockingDropClipboard {
    drop_started: Sender<()>,
    release_drop: Receiver<()>,
}

struct ExpiringClipboard {
    read_started: Sender<()>,
    release_read: Receiver<()>,
    writes: Sender<Option<String>>,
}

impl ClipboardBackend for BlockingClipboard {
    fn set_text(
        &mut self,
        _selection: ClipboardSelection,
        _text: Option<&str>,
    ) -> Result<(), String> {
        Ok(())
    }

    fn text(&mut self, _selection: ClipboardSelection, _deadline: std::time::Instant) -> Result<text_policy::TextRead, String> {
        self.started.send(()).unwrap();
        self.release.recv().unwrap();
        Ok(text_policy::TextRead::Text("released".to_owned()))
    }
}

impl ClipboardBackend for BlockingDropClipboard {
    fn set_text(
        &mut self,
        _selection: ClipboardSelection,
        _text: Option<&str>,
    ) -> Result<(), String> {
        Ok(())
    }

    fn text(&mut self, _selection: ClipboardSelection, _deadline: std::time::Instant) -> Result<text_policy::TextRead, String> {
        Ok(text_policy::TextRead::NoSelection)
    }
}

impl Drop for BlockingDropClipboard {
    fn drop(&mut self) {
        self.drop_started.send(()).unwrap();
        self.release_drop.recv().unwrap();
    }
}

impl ClipboardBackend for ExpiringClipboard {
    fn set_text(
        &mut self,
        _selection: ClipboardSelection,
        text: Option<&str>,
    ) -> Result<(), String> {
        self.writes.send(text.map(str::to_owned)).unwrap();
        Ok(())
    }

    fn text(&mut self, _selection: ClipboardSelection, _deadline: std::time::Instant) -> Result<text_policy::TextRead, String> {
        self.read_started.send(()).unwrap();
        self.release_read.recv().unwrap();
        Ok(text_policy::TextRead::NoSelection)
    }
}

#[test]
fn submitting_a_slow_native_read_never_blocks_the_caller() {
    let (started, has_started) = crossbeam_channel::bounded(1);
    let (release, may_finish) = crossbeam_channel::bounded(1);
    let (answers, result) = crossbeam_channel::unbounded();
    let service = ClipboardService::with_backend(BlockingClipboard {
        started,
        release: may_finish,
    }, answers);

    service.submit(ClipboardCommand::GetText {
        selection: ClipboardSelection::Clipboard,
        expires_at: std::time::Instant::now() + Duration::from_secs(5),
        request: 1,
    });

    has_started.recv().unwrap();
    assert!(result.try_recv().is_err());
    release.send(()).unwrap();
    assert_eq!(reply(&result, 1), Reply::Text(Ok(Some("released".to_owned()))));
}

#[test]
fn service_shutdown_is_bounded_even_when_native_backend_drop_stalls() {
    let (drop_started, has_started) = crossbeam_channel::bounded(1);
    let (release_drop, may_finish) = crossbeam_channel::bounded(1);
    let service = ClipboardService::with_backend(BlockingDropClipboard {
        drop_started,
        release_drop: may_finish,
    }, crossbeam_channel::unbounded().0);

    let started = std::time::Instant::now();
    drop(service);

    assert!(
        started.elapsed() < Duration::from_secs(2),
        "clipboard shutdown must not hang the display event loop"
    );
    has_started.recv().unwrap();
    release_drop.send(()).unwrap();
}

#[test]
fn mutation_that_expires_behind_a_slow_read_is_never_executed() {
    let (read_started, has_started) = crossbeam_channel::bounded(1);
    let (release_read, may_finish) = crossbeam_channel::bounded(1);
    let (writes, recorded_writes) = crossbeam_channel::unbounded();
    let (answers, result) = crossbeam_channel::unbounded();
    let service = ClipboardService::with_backend(ExpiringClipboard {
        read_started,
        release_read: may_finish,
        writes,
    }, answers);
    service.submit(ClipboardCommand::GetText {
        selection: ClipboardSelection::Clipboard,
        expires_at: std::time::Instant::now() + Duration::from_secs(5),
        request: 1,
    });
    has_started.recv().unwrap();

    service.submit(ClipboardCommand::SetText {
        selection: ClipboardSelection::Clipboard,
        text: Some("must not be published".to_owned()),
        expires_at: std::time::Instant::now(),
        request: 2,
    });
    release_read.send(()).unwrap();

    assert_eq!(reply(&result, 1), Reply::Text(Ok(None)));
    assert_eq!(
        reply(&result, 2),
        Reply::Done(Err("clipboard request expired before execution".to_owned()))
    );
    assert_eq!(
        recorded_writes.try_recv(),
        Err(crossbeam_channel::TryRecvError::Empty)
    );
}

/// The answer to REQUEST, as the worker sent it.
fn reply(answers: &crossbeam_channel::Receiver<crate::thread_comm::Fact>, request: u64) -> Reply {
    match answers.recv_timeout(Duration::from_secs(5)).unwrap() {
        crate::thread_comm::Fact::Reply { request: answered, reply } if answered == request => reply,
        other => panic!("expected the answer to {request}, got {other:?}"),
    }
}

/// A mixed offer: text, PNG and TIFF at once.
struct MixedOfferClipboard {
    png: Vec<u8>,
    deadlines: Sender<std::time::Instant>,
}

impl ClipboardBackend for MixedOfferClipboard {
    fn set_text(&mut self, _selection: ClipboardSelection, _text: Option<&str>) -> Result<(), String> {
        Ok(())
    }

    fn text(&mut self, _selection: ClipboardSelection, deadline: std::time::Instant) -> Result<text_policy::TextRead, String> {
        let _ = self.deadlines.send(deadline);
        Ok(text_policy::TextRead::Text("caption".to_owned()))
    }

    fn offer(&mut self, _selection: ClipboardSelection, deadline: std::time::Instant) -> Result<ClipboardOffer, String> {
        let _ = self.deadlines.send(deadline);
        Ok(ClipboardOffer {
            mimes: vec!["text/plain;charset=utf-8".to_owned(), "image/png".to_owned(), "image/tiff".to_owned()],
        })
    }

    fn read_image(
        &mut self,
        _selection: ClipboardSelection,
        request: &ImageRequest,
        deadline: std::time::Instant,
    ) -> Result<ImageRead, String> {
        let _ = self.deadlines.send(deadline);
        request.read_offered(vec!["image/png".to_owned()], |_| Ok(Transfer::Complete(self.png.clone())))
    }
}

fn mixed_service(png: Vec<u8>) -> (ClipboardService, crossbeam_channel::Receiver<crate::thread_comm::Fact>, crossbeam_channel::Receiver<std::time::Instant>) {
    let (answers, result) = crossbeam_channel::unbounded();
    let (deadlines, seen) = crossbeam_channel::unbounded();
    (ClipboardService::with_backend(MixedOfferClipboard { png, deadlines }, answers), result, seen)
}

fn read_image(mime: &str, max_bytes: usize, request: u64) -> ClipboardCommand {
    ClipboardCommand::ReadImage {
        selection: ClipboardSelection::Clipboard,
        mime: mime.to_owned(),
        max_bytes,
        expires_at: std::time::Instant::now() + Duration::from_secs(5),
        request,
    }
}

#[test]
fn a_mixed_offer_keeps_text_for_text_reads_and_reports_every_type() {
    let (service, result, _) = mixed_service(vec![0x89, b'P', b'N', b'G']);
    service.submit(ClipboardCommand::GetText {
        selection: ClipboardSelection::Clipboard,
        expires_at: std::time::Instant::now() + Duration::from_secs(5),
        request: 1,
    });
    service.submit(ClipboardCommand::Offers {
        selection: ClipboardSelection::Clipboard,
        expires_at: std::time::Instant::now() + Duration::from_secs(5),
        request: 2,
    });
    assert_eq!(reply(&result, 1), Reply::Text(Ok(Some("caption".to_owned()))));
    assert_eq!(
        reply(&result, 2),
        Reply::Offers(Ok(vec![
            "text/plain;charset=utf-8".to_owned(),
            "image/png".to_owned(),
            "image/tiff".to_owned()
        ]))
    );
}

#[test]
fn an_image_read_returns_the_owners_bytes_unchanged() {
    let png = vec![0x89, b'P', b'N', b'G', 0, 0xff];
    let (service, result, seen) = mixed_service(png.clone());
    let command = read_image("image/png", 1024, 3);
    let ClipboardCommand::ReadImage { expires_at, .. } = &command else { unreachable!() };
    let expires_at = *expires_at;
    service.submit(command);
    assert_eq!(reply(&result, 3), Reply::Image(Ok(Some(png))));
    assert_eq!(seen.recv().unwrap(), expires_at, "the native read is bounded by the request's own deadline");
}

#[test]
fn arboard_outcomes_classify_alike_on_every_platform() {
    let read = ArboardClipboard::text_result;
    assert_eq!(read(Ok(String::new())), Ok(text_policy::TextRead::Text(String::new())));
    // arboard reports empty and unreadable-format with one error, so the
    // policy must not claim to know which one it was.
    assert_eq!(
        read(Err(arboard::Error::ContentNotAvailable)),
        Ok(text_policy::TextRead::Indeterminate)
    );
    for failure in [
        arboard::Error::ClipboardNotSupported,
        arboard::Error::ClipboardOccupied,
        arboard::Error::ConversionFailure,
    ] {
        let message = failure.to_string();
        assert_eq!(read(Err(failure)), Err(message));
    }
}

#[test]
fn a_text_read_is_bounded_by_the_requests_own_deadline() {
    let (service, result, seen) = mixed_service(vec![1]);
    let expires_at = std::time::Instant::now() + Duration::from_secs(5);
    service.submit(ClipboardCommand::GetText {
        selection: ClipboardSelection::Clipboard,
        expires_at,
        request: 12,
    });
    assert_eq!(reply(&result, 12), Reply::Text(Ok(Some("caption".to_owned()))));
    assert_eq!(seen.recv().unwrap(), expires_at);
}

#[test]
fn an_absence_found_at_the_deadline_is_a_timeout() {
    struct EmptyClipboard;
    impl ClipboardBackend for EmptyClipboard {
        fn set_text(&mut self, _selection: ClipboardSelection, _text: Option<&str>) -> Result<(), String> {
            Ok(())
        }
        fn text(&mut self, _selection: ClipboardSelection, _deadline: std::time::Instant) -> Result<text_policy::TextRead, String> {
            Ok(text_policy::TextRead::NoSelection)
        }
    }
    let read = |expires_at| {
        execute_command(&mut EmptyClipboard, ClipboardCommand::GetText {
            selection: ClipboardSelection::Clipboard,
            expires_at,
            request: 13,
        })
    };
    let now = std::time::Instant::now();
    assert_eq!(read(now + Duration::from_secs(5)), (13, Reply::Text(Ok(None))));
    assert_eq!(read(now), (13, Reply::Text(Err("clipboard text read timed out".to_owned()))));
}

#[test]
fn an_unoffered_image_type_is_absence_not_failure() {
    let (service, result, _) = mixed_service(vec![1]);
    service.submit(read_image("image/jpeg", 1024, 4));
    assert_eq!(reply(&result, 4), Reply::Image(Ok(None)));
}

#[test]
fn an_oversized_image_is_refused_whole() {
    let (service, result, _) = mixed_service(vec![0; 9]);
    service.submit(read_image("image/png", 8, 5));
    assert_eq!(reply(&result, 5), Reply::Image(Err("clipboard image exceeds 8 bytes".to_owned())));
}

#[test]
fn an_image_read_never_reads_text_types() {
    let (service, result, seen) = mixed_service(vec![1]);
    service.submit(read_image("text/plain;charset=utf-8", 1024, 6));
    assert!(matches!(reply(&result, 6), Reply::Image(Err(err)) if err.contains("not an image MIME type")));
    assert!(seen.try_recv().is_err(), "a refused request never reaches the backend");
}

#[test]
fn a_backend_without_images_says_so_instead_of_reporting_absence() {
    struct TextOnlyClipboard;
    impl ClipboardBackend for TextOnlyClipboard {
        fn set_text(&mut self, _selection: ClipboardSelection, _text: Option<&str>) -> Result<(), String> {
            Ok(())
        }
        fn text(&mut self, _selection: ClipboardSelection, _deadline: std::time::Instant) -> Result<text_policy::TextRead, String> {
            Ok(text_policy::TextRead::NoSelection)
        }
    }
    let (answers, result) = crossbeam_channel::unbounded();
    let service = ClipboardService::with_backend(TextOnlyClipboard, answers);
    service.submit(ClipboardCommand::Offers {
        selection: ClipboardSelection::Clipboard,
        expires_at: std::time::Instant::now() + Duration::from_secs(5),
        request: 7,
    });
    service.submit(read_image("image/png", 1024, 8));
    assert_eq!(reply(&result, 7), Reply::Offers(Err(IMAGES_UNSUPPORTED.to_owned())));
    assert_eq!(reply(&result, 8), Reply::Image(Err(IMAGES_UNSUPPORTED.to_owned())));
}

#[test]
fn image_requests_are_rejected_in_their_own_reply_shape() {
    let offers = ClipboardCommand::Offers {
        selection: ClipboardSelection::Clipboard,
        expires_at: std::time::Instant::now(),
        request: 9,
    };
    assert_eq!(reject_command(&offers, "gone".to_owned()), (9, Reply::Offers(Err("gone".to_owned()))));
    assert_eq!(
        reject_command(&read_image("image/png", 1, 10), "gone".to_owned()),
        (10, Reply::Image(Err("gone".to_owned())))
    );
}

#[test]
fn an_expired_image_read_never_reaches_the_backend() {
    let (service, result, seen) = mixed_service(vec![1]);
    service.submit(ClipboardCommand::ReadImage {
        selection: ClipboardSelection::Clipboard,
        mime: "image/png".to_owned(),
        max_bytes: 1024,
        expires_at: std::time::Instant::now(),
        request: 11,
    });
    assert_eq!(reply(&result, 11), Reply::Image(Err("clipboard request expired before execution".to_owned())));
    assert!(seen.try_recv().is_err());
}
