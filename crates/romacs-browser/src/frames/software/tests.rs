//! A software helper against a display of `surface-frames` over a
//! socketpair, which maps the helper's regions and reads its pictures
//! back.

use std::collections::HashMap;
use std::io::Write;
use std::os::fd::{AsFd, OwnedFd};
use std::os::unix::net::UnixStream;
use std::time::Duration;

use romacs_record::surface::{self, PixelFormat, RegionMap, SURFACE_CLASS, ShmPaint, surface_class};
use romacs_record::{Decoder, Hello, Record, RegionReader};

use super::super::tests::fill;
use super::super::{Change, Counts, Frames, Outcome, Pixels};
use super::{Picture, compose};

/// A display: its socket, decoder, descriptors waiting for a record, and
/// the regions mapped.
struct Display {
    stream: UnixStream,
    decoder: Decoder,
    fds: Vec<OwnedFd>,
    regions: HashMap<u64, RegionReader>,
    /// How many region maps came.
    maps: usize,
}

impl Display {
    fn new(stream: UnixStream) -> Self {
        let mut bytes = Vec::new();
        Hello { epoch: 0, pid: 1, classes: vec![surface_class()] }.record().encode_into(&mut bytes);
        (&stream).write_all(&bytes).expect("hello");
        stream.set_read_timeout(Some(Duration::from_secs(5))).expect("timeout");
        Self { stream, decoder: Decoder::default(), fds: Vec::new(), regions: HashMap::new(), maps: 0 }
    }

    fn record(&mut self) -> Record {
        let mut buffer = [0u8; 4096];
        loop {
            if let Some(record) = self.decoder.pop().expect("decode") {
                return record;
            }
            let count = romacs_record::channel::receive(&self.stream, &mut buffer, &mut self.fds).expect("receive");
            assert_ne!(count, 0, "the helper closed");
            self.decoder.push(&buffer[..count]);
        }
    }

    /// The next picture: its paint and pixels, maps taken in on the way.
    fn picture(&mut self) -> (ShmPaint, Vec<u8>) {
        loop {
            let record = self.record();
            // The hello, or a test's filler.
            if record.class != SURFACE_CLASS {
                continue;
            }
            match record.kind {
                surface::REGION_MAP => {
                    let map = RegionMap::decode(&record.payload).expect("map");
                    let fd = self.fds.remove(0);
                    let reader = RegionReader::open_len(fd.as_fd(), usize::try_from(map.size).expect("size")).expect("sealed region");
                    self.regions.insert(map.region, reader);
                    self.maps += 1;
                }
                surface::SHM_PAINT => {
                    let paint = ShmPaint::decode(&record.payload).expect("paint");
                    let bytes = self.regions[&paint.region].copy(paint.span().expect("span")).expect("in region");
                    return (paint, bytes);
                }
                kind => panic!("kind {kind}"),
            }
        }
    }

    fn ack(&self, paint: &ShmPaint) {
        let mut bytes = Vec::new();
        romacs_record::record::encode(paint.seq, SURFACE_CLASS, surface::ACK, &surface::ack(paint.producer, paint.seq), &mut bytes);
        (&self.stream).write_all(&bytes).expect("ack");
    }

    /// The next picture, acked.
    fn take(&mut self) -> (ShmPaint, Vec<u8>) {
        let picture = self.picture();
        self.ack(&picture.0);
        picture
    }
}

/// A WIDTH × HEIGHT picture of one pixel, repeated.
fn solid(width: u32, height: u32, pixel: [u8; 4]) -> Vec<u8> { pixel.repeat((width * height) as usize) }

fn pixels(width: u32, height: u32, bytes: &[u8]) -> Pixels<'_> { Pixels::new(width, height, bytes).expect("pixels") }

/// The pixel at (X, Y) of a WIDTH-wide picture.
fn at(bytes: &[u8], width: u32, (x, y): (u32, u32)) -> [u8; 4] {
    let i = ((y * width + x) * 4) as usize;
    bytes[i..i + 4].try_into().expect("a pixel")
}

/// A helper and its display, the display on its own thread running SCRIPT.
fn pair<T: Send + 'static>(script: impl FnOnce(&mut Display) -> T + Send + 'static) -> (Frames, std::thread::JoinHandle<T>) {
    let (helper, theirs) = UnixStream::pair().expect("pair");
    let mut display = Display::new(theirs);
    let frames = Frames::software(helper).expect("frames");
    (frames, std::thread::spawn(move || script(&mut display)))
}

const PAGE: [u8; 4] = [0x30, 0x60, 0xc0, 0xff];
const POPUP: [u8; 4] = [1, 2, 3, 0xff];

#[test]
fn pixels_must_be_their_size() {
    assert!(Pixels::new(2, 2, &[0; 16]).is_some());
    assert!(Pixels::new(2, 2, &[0; 15]).is_none());
    assert!(Pixels::new(0, 2, &[]).is_none());
    assert!(Pixels::new(u32::MAX, u32::MAX, &[]).is_none());
}

#[test]
fn a_view_paint_crosses_whole_as_a_picture_of_its_page() {
    let view = solid(4, 2, PAGE);
    let (mut frames, display) = pair(Display::take);
    assert!(frames.is_software());
    assert_eq!(frames.present(7, Change::View(pixels(4, 2, &view))), Some(Outcome::Acked));
    let (paint, bytes) = display.join().expect("display");
    assert_eq!((paint.producer, paint.width, paint.height, paint.stride, paint.format), (7, 4, 2, 16, PixelFormat::Bgra8Srgb));
    assert_eq!(bytes, view);
    assert_eq!(frames.counts, Counts { sent: 1, acked: 1, dropped: 0 });
}

#[test]
fn a_popup_shows_moves_and_hides_with_no_new_paint_of_the_view() {
    let (view, popup) = (solid(8, 6, PAGE), solid(3, 2, POPUP));
    let (mut frames, display) = pair(|display| (0..4).map(|_| display.take().1).collect::<Vec<_>>());
    assert_eq!(frames.present(1, Change::View(pixels(8, 6, &view))), Some(Outcome::Acked));
    assert_eq!(frames.present(1, Change::Popup { origin: (2, 1), pixels: pixels(3, 2, &popup) }), Some(Outcome::Acked));
    assert_eq!(frames.present(1, Change::Moved((2, 1))), None, "a move to where it is shows nothing new");
    assert_eq!(frames.present(1, Change::Moved((-1, 5))), Some(Outcome::Acked));
    assert_eq!(frames.hide_popup(1), Some(Outcome::Acked));
    assert_eq!(frames.present(1, Change::Hidden), None, "hidden already");
    let pictures = display.join().expect("display");
    assert_eq!(pictures[0], view);
    assert_eq!((at(&pictures[1], 8, (2, 1)), at(&pictures[1], 8, (4, 2)), at(&pictures[1], 8, (5, 1))), (POPUP, POPUP, PAGE));
    // Moved half out of the view: only what lies in it is drawn, and
    // where it was is the view again.
    assert_eq!((at(&pictures[2], 8, (0, 5)), at(&pictures[2], 8, (1, 5)), at(&pictures[2], 8, (2, 5))), (POPUP, POPUP, PAGE));
    assert_eq!(at(&pictures[2], 8, (2, 1)), PAGE);
    assert_eq!(pictures[3], view);
    assert_eq!(frames.counts, Counts { sent: 4, acked: 4, dropped: 0 });
}

#[test]
fn a_popup_before_any_view_waits_for_the_view() {
    let (view, popup) = (solid(4, 4, PAGE), solid(1, 1, POPUP));
    let (mut frames, display) = pair(|display: &mut Display| display.take().1);
    assert_eq!(frames.present(2, Change::Popup { origin: (3, 3), pixels: pixels(1, 1, &popup) }), None);
    assert_eq!(frames.present(2, Change::View(pixels(4, 4, &view))), Some(Outcome::Acked));
    let picture = display.join().expect("display");
    assert_eq!((at(&picture, 4, (3, 3)), at(&picture, 4, (2, 3))), (POPUP, PAGE));
}

/// The next picture of DISPLAY, acked, while FRAMES sends BYTES, 2 × 2.
fn crosses(frames: &mut Frames, display: &mut Display, bytes: &[u8]) -> Vec<u8> {
    std::thread::scope(|scope| {
        let next = scope.spawn(|| display.take().1);
        assert_eq!(frames.present(1, Change::View(pixels(2, 2, bytes))), Some(Outcome::Acked));
        next.join().expect("display")
    })
}

/// Leave space for the map alone, or fill the socket entirely.
/// Darwin charges for the descriptor as well as the bytes. Probe a
/// real map on spare pairs, since a filler need not cost one map.
fn nearly_full(map_fits: bool) -> (Frames, Display) {
    let pair = || {
        let (helper, theirs) = UnixStream::pair().expect("pair");
        let frames = Frames::software(helper).expect("frames");
        let mut display = Display::new(theirs);
        Hello::read(&display.record()).expect("hello");
        (frames, display)
    };
    let (probe, _display) = pair();
    let holds = fill(&probe, usize::MAX);
    if !map_fits {
        let (frames, display) = pair();
        assert_eq!(fill(&frames, holds), holds);
        return (frames, display);
    }
    let region = romacs_record::RegionWriter::create(16).expect("region");
    let mut map = Vec::new();
    let payload = RegionMap { region: 1, size: 16 }.encode();
    romacs_record::record::encode(1, SURFACE_CLASS, surface::REGION_MAP, &payload, &mut map);
    let limit = (0..holds).rev().find(|&n| {
        let (probe, _display) = pair();
        assert_eq!(fill(&probe, n), n);
        romacs_record::channel::send(&probe.link.stream, &map, &[region.fd()]).ok() == Some(map.len())
    }).expect("room for a map");
    let (frames, display) = pair();
    assert_eq!(fill(&frames, limit), limit);
    (frames, display)
}

/// Whether FRAMES' region is known to its display, as FRAMES has it.
fn mapped(frames: &Frames) -> bool {
    let Frames { mode: super::super::Mode::Software(software), .. } = frames else { panic!("software") };
    software.region.as_ref().expect("a region").mapped
}

#[test]
fn an_unacked_region_is_never_overwritten() {
    let (red, green) = (solid(2, 2, [0, 0, 0xff, 0xff]), solid(2, 2, [0, 0xff, 0, 0xff]));
    let (helper, theirs) = UnixStream::pair().expect("pair");
    let mut display = Display::new(theirs);
    let mut frames = Frames::software(helper).expect("frames");
    assert_eq!(frames.present(1, Change::View(pixels(2, 2, &red))), Some(Outcome::Late));
    assert_eq!(frames.present(1, Change::View(pixels(2, 2, &green))), Some(Outcome::Skipped));
    let first = display.picture();
    assert_eq!(first.1, red);
    display.ack(&first.0);
    assert_eq!(crosses(&mut frames, &mut display, &green), green);
    assert_eq!(display.maps, 1, "a region acked is used again");
    assert_eq!(frames.counts, Counts { sent: 2, acked: 1, dropped: 2 });
}

#[test]
fn a_map_that_went_without_its_paint_is_not_sent_again() {
    let (mut frames, mut display) = nearly_full(true);
    let (red, blue) = (solid(2, 2, [0, 0, 0xff, 0xff]), solid(2, 2, [0xff, 0, 0, 0xff]));
    assert_eq!(frames.present(1, Change::View(pixels(2, 2, &red))), Some(Outcome::Skipped));
    assert_eq!(frames.counts.sent, 0);
    assert!(mapped(&frames), "the map took the last room");
    frames.link.stream.set_nonblocking(false).expect("blocking");
    // The region holds one picture exactly: the unsent one's place is free.
    assert_eq!(crosses(&mut frames, &mut display, &blue), blue);
    assert_eq!(display.maps, 1);
    let Frames { mode: super::super::Mode::Software(software), .. } = &frames else { panic!("software") };
    assert_eq!(software.region.as_ref().map(|region| region.writer.live()), Some(1), "only the last picture has a place");
}

#[test]
fn a_map_that_did_not_go_is_sent_with_the_next_paint() {
    let (mut frames, mut display) = nearly_full(false);
    let red = solid(2, 2, [0, 0, 0xff, 0xff]);
    assert_eq!(frames.present(1, Change::View(pixels(2, 2, &red))), Some(Outcome::Skipped));
    assert!(!mapped(&frames));
    // The next send follows the display making room, even on a stream
    // that refuses descriptors immediately when completely full.
    assert_eq!(display.record().class, 99);
    frames.link.stream.set_nonblocking(false).expect("blocking");
    assert_eq!(crosses(&mut frames, &mut display, &red), red);
    assert_eq!(display.maps, 1);
}

#[test]
fn a_skipped_popups_hide_shows_in_the_next_picture() {
    let (view, popup) = (solid(2, 2, PAGE), solid(1, 1, POPUP));
    let (helper, theirs) = UnixStream::pair().expect("pair");
    let mut display = Display::new(theirs);
    let mut frames = Frames::software(helper).expect("frames");
    assert_eq!(frames.present(1, Change::Popup { origin: (0, 0), pixels: pixels(1, 1, &popup) }), None);
    assert_eq!(frames.present(1, Change::View(pixels(2, 2, &view))), Some(Outcome::Late));
    assert_eq!(frames.hide_popup(1), Some(Outcome::Skipped));
    let shown = display.take().1;
    assert_eq!(at(&shown, 2, (0, 0)), POPUP);
    assert_eq!(crosses(&mut frames, &mut display, &view), view);
}

#[test]
fn a_larger_picture_maps_a_larger_region() {
    let (small, large) = (solid(2, 2, PAGE), solid(64, 64, POPUP));
    let (mut frames, display) = pair(|display| (display.take(), display.take()));
    assert_eq!(frames.present(1, Change::View(pixels(2, 2, &small))), Some(Outcome::Acked));
    assert_eq!(frames.present(1, Change::View(pixels(64, 64, &large))), Some(Outcome::Acked));
    let ((_, first), (paint, second)) = display.join().expect("display");
    assert_eq!((first, second, paint.width), (small, large, 64));
}

#[test]
fn a_forgotten_page_shows_nothing_until_it_paints_again() {
    let (view, popup) = (solid(2, 2, PAGE), solid(1, 1, POPUP));
    let (mut frames, display) = pair(Display::take);
    assert_eq!(frames.present(3, Change::View(pixels(2, 2, &view))), Some(Outcome::Acked));
    frames.forget(3);
    assert_eq!(frames.present(3, Change::Popup { origin: (0, 0), pixels: pixels(1, 1, &popup) }), None);
    let Frames { mode: super::super::Mode::Software(software), .. } = &frames else { panic!("software") };
    assert!(software.pages.get(&3).is_none_or(|page| page.view.is_none()));
    frames.forget(3);
    let Frames { mode: super::super::Mode::Software(software), .. } = &frames else { panic!("software") };
    assert!(software.pages.is_empty());
    display.join().expect("display");
}

#[test]
fn an_accelerated_helper_takes_no_software_change_and_a_software_one_no_dmabuf() {
    let (helper, _theirs) = UnixStream::pair().expect("pair");
    let mut accelerated = Frames::new(helper).expect("frames");
    assert!(!accelerated.is_software());
    assert_eq!(accelerated.present(1, Change::View(pixels(1, 1, &PAGE))), None);
    let (helper, _theirs) = UnixStream::pair().expect("pair");
    let mut software = Frames::software(helper).expect("frames");
    let paint = romacs_browser_proto::frame::Paint { page: 1, seq: 0, width: 1, height: 1, format: 0, modifier: 0, planes: vec![] };
    assert_eq!(software.paint(paint, &[]), Outcome::Dropped);
    assert_eq!(software.counts, Counts { sent: 0, acked: 0, dropped: 1 });
}

#[test]
fn a_display_without_surface_frames_closes_the_socket() {
    let (helper, theirs) = UnixStream::pair().expect("pair");
    let mut bytes = Vec::new();
    Hello { epoch: 0, pid: 1, classes: vec![romacs_browser_proto::frame_class()] }.record().encode_into(&mut bytes);
    (&theirs).write_all(&bytes).expect("hello");
    let mut frames = Frames::software(helper).expect("frames");
    let view = solid(1, 1, PAGE);
    let Some(Outcome::Closed(reason)) = frames.present(1, Change::View(pixels(1, 1, &view))) else { panic!("not closed") };
    assert!(reason.contains("surface-frames"), "{reason}");
    assert_eq!(frames.present(1, Change::View(pixels(1, 1, &view))), Some(Outcome::Dropped));
}

#[test]
fn composition_clips_a_popup_to_the_view() {
    let view = Picture { width: 3, height: 2, bytes: solid(3, 2, PAGE) };
    let popup = Picture { width: 2, height: 2, bytes: solid(2, 2, POPUP) };
    let mut out = Vec::new();
    compose(&view, &popup, (2, -1), &mut out);
    assert_eq!((at(&out, 3, (2, 0)), at(&out, 3, (1, 0)), at(&out, 3, (2, 1))), (POPUP, PAGE, PAGE));
    compose(&view, &popup, (5, 5), &mut out);
    assert_eq!(out, view.bytes);
}

#[test]
fn the_region_limit_fits_but_one_row_more_is_never_retained_or_retried() {
    use crate::pace::{Element, Upkeep};
    let (helper, _display) = UnixStream::pair().expect("pair");
    let mut frames = Frames::software(helper).expect("frames");
    let bytes = vec![0; 4096 * 4097 * 4];
    let limit = usize::try_from(surface::MAX_REGION).expect("limit");
    let exact = pixels(4096, 4096, &bytes[..limit]);
    assert_eq!(frames.present(1, Change::View(exact)), Some(Outcome::Late));
    assert_eq!(frames.counts.sent, 1);
    let larger = pixels(4096, 4097, &bytes);
    let outcome = frames.present(1, Change::View(larger)).expect("a rejected paint");
    let super::super::Mode::Software(pictures) = &frames.mode else { unreachable!() };
    assert!(pictures.pages.get(&1).is_none_or(|page| page.view.is_none()));
    let (owed, _) = Upkeep::default().watching(true).after(Element::View, &Outcome::Late);
    let (done, due) = owed.after(Element::View, &outcome);
    assert!(!due.paced);
    assert_eq!(done.repainting(false).1, None);
    assert_eq!(frames.counts, Counts { sent: 1, acked: 0, dropped: 2 });
}
