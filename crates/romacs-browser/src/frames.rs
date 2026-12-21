//! The frame socket: each accelerated paint goes to the display runtime,
//! its DMA-BUF planes' descriptors beside the record, and the helper waits
//! for the paint's ack, [`ACK_BOUND`] at most, before it gives CEF its
//! buffer back. A popup widget's paint goes the same way, at its place in
//! the view; its close goes unanswered.
//!
//! A software helper ([`Frames::software`]) speaks `surface-frames`
//! instead: CEF paints in memory, and [`software`] copies each picture
//! into a shared region, the page's popup widget composed over its view,
//! and sends it as a paint of the page; a region is reused once its paint
//! is acked.
//!
//! The helper sends its hello when the socket is adopted and reads the
//! display's whenever it arrives, so a display that attaches late delays
//! no start. A paint not acked in time is dropped and counted, and CEF goes
//! on: an ack that comes later is passed over. A socket that fails, or
//! takes longer than the bound to send on, is closed for good, since a
//! record cut short leaves the stream unreadable; every later paint is
//! dropped.

mod software;

use std::io::{self, Read};
use std::os::fd::BorrowedFd;
use std::os::unix::net::UnixStream;
use std::time::{Duration, Instant};

use romacs_browser_proto::{FRAME_CLASS, frame, frame_class};
use romacs_record::surface::{self, SURFACE_CLASS, surface_class};
use romacs_record::{ClassRange, Decoder, Hello, Record};

pub use software::{Change, Pixels};

/// How long a paint waits for its ack.
pub const ACK_BOUND: Duration = Duration::from_millis(50);

/// What became of the paints so far.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Counts {
    pub sent: u64,
    pub acked: u64,
    pub dropped: u64,
}

/// What became of one paint.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Outcome {
    Acked,
    Dropped,
    /// Dropped, and the socket closed with it, for this reason; every later
    /// paint is [`Outcome::Dropped`].
    Closed(String),
}

/// How the helper's pictures cross.
enum Mode {
    /// DMA-BUFs CEF lends, in `browser-frames`.
    Accelerated,
    /// Pixels CEF paints in memory, copied to regions, in `surface-frames`.
    Software(Box<software::Software>),
}

impl Mode {
    fn class(&self) -> ClassRange {
        match self {
            Mode::Accelerated => frame_class(),
            Mode::Software(_) => surface_class(),
        }
    }
}

/// The helper's end of the frame socket.
pub struct Frames {
    link: Link,
    mode: Mode,
    pub counts: Counts,
}

impl Frames {
    /// Adopt STREAM for accelerated paints, sending the helper's hello on it.
    ///
    /// # Errors
    /// The hello cannot be sent.
    pub fn new(stream: UnixStream) -> io::Result<Self> { Self::adopt(stream, Mode::Accelerated) }

    /// Adopt STREAM for software paints ([`Frames::present`]), sending the
    /// helper's `surface-frames` hello on it.
    ///
    /// # Errors
    /// The hello cannot be sent.
    pub fn software(stream: UnixStream) -> io::Result<Self> { Self::adopt(stream, Mode::Software(Box::default())) }

    fn adopt(stream: UnixStream, mode: Mode) -> io::Result<Self> {
        let mut bytes = Vec::new();
        Hello { epoch: 0, pid: std::process::id(), classes: vec![mode.class()] }.record().encode_into(&mut bytes);
        romacs_record::channel::send_all(&stream, &bytes, &[])?;
        Ok(Self { link: Link { stream, decoder: Decoder::default(), seq: 0, closed: false }, mode, counts: Counts::default() })
    }

    /// Whether pages paint in memory for [`Frames::present`], not in
    /// shared textures.
    #[must_use]
    pub fn is_software(&self) -> bool { matches!(self.mode, Mode::Software(_)) }

    /// Send PAINT, numbered here, with FDS, its planes' descriptors, which
    /// stay the caller's; and wait for its ack. A software helper drops it.
    pub fn paint(&mut self, mut paint: frame::Paint, fds: &[BorrowedFd<'_>]) -> Outcome {
        self.exchange(paint.page, fds, |seq| {
            paint.seq = seq;
            (frame::PAINT, paint.encode())
        })
    }

    /// Send POPUP, a paint of its page's popup widget, as [`Frames::paint`]
    /// sends a page's.
    pub fn popup(&mut self, mut popup: frame::PopupPaint, fds: &[BorrowedFd<'_>]) -> Outcome {
        self.exchange(popup.paint.page, fds, |seq| {
            popup.paint.seq = seq;
            (frame::POPUP_PAINT, popup.encode())
        })
    }

    /// Say PAGE's popup widget closed. Nothing answers it, and it is no
    /// paint: the counts stay. A software helper paints the page again
    /// without it instead. The reason when this closed the socket.
    pub fn hide_popup(&mut self, page: u64) -> Option<String> {
        if self.is_software() {
            return match self.present(page, Change::Hidden) {
                Some(Outcome::Closed(reason)) => Some(reason),
                _ => None,
            };
        }
        if self.link.closed {
            return None;
        }
        self.link.seq += 1;
        let deadline = Instant::now() + ACK_BOUND;
        let reason = self.link.send(self.link.seq, FRAME_CLASS, frame::POPUP_HIDE, &frame::hide(page), &[], deadline).err()?;
        self.link.close();
        Some(reason)
    }

    /// Apply CHANGE to PAGE's software picture and send the picture as it
    /// now looks, waiting for its ack; `None` when nothing was sent: the
    /// change shows nothing yet (a popup over no view), or the helper is
    /// accelerated.
    pub fn present(&mut self, page: u64, change: Change<'_>) -> Option<Outcome> {
        let Mode::Software(pictures) = &mut self.mode else { return None };
        if !pictures.apply(page, change) {
            return None;
        }
        Some(self.send_picture(page))
    }

    /// Forget PAGE's software picture: it closed.
    pub fn forget(&mut self, page: u64) {
        if let Mode::Software(pictures) = &mut self.mode {
            pictures.forget(page);
        }
    }

    /// Send PAGE's composed picture as an SHM paint in a free region,
    /// waiting first, the bound at most, for a late ack to free one.
    fn send_picture(&mut self, page: u64) -> Outcome {
        let result = self.try_send_picture(page);
        self.settle(result)
    }

    fn try_send_picture(&mut self, page: u64) -> Result<bool, String> {
        if self.link.closed {
            return Ok(false);
        }
        let deadline = Instant::now() + ACK_BOUND;
        let class = self.mode.class();
        let slot = loop {
            let Mode::Software(pictures) = &mut self.mode else { return Ok(false) };
            if let Some(slot) = pictures.free_slot() {
                break slot;
            }
            let Some(record) = self.link.next(deadline)? else { return Ok(false) };
            note(&class, &mut self.mode, &record, None)?;
        };
        let Mode::Software(pictures) = &mut self.mode else { return Ok(false) };
        self.link.seq += 1;
        let seq = self.link.seq;
        let Some(prepared) = pictures.prepare(slot, page, seq).map_err(|error| format!("preparing a region: {error}"))? else {
            return Ok(false);
        };
        // The bound starts once the pixels are in the region.
        let deadline = Instant::now() + ACK_BOUND;
        if let Some(map) = prepared.map {
            self.link.send(seq, SURFACE_CLASS, surface::REGION_MAP, &map.encode(), &[pictures.region_fd(slot)], deadline)?;
        }
        self.link.send(seq, SURFACE_CLASS, surface::SHM_PAINT, &prepared.paint.encode(), &[], deadline)?;
        pictures.sent(slot, page, seq);
        self.counts.sent += 1;
        self.await_ack((page, seq), deadline)
    }

    /// Number a record of PAGE's paint, made by RECORD from its sequence
    /// number as (kind, payload); send it with FDS and wait for its ack.
    fn exchange(&mut self, page: u64, fds: &[BorrowedFd<'_>], record: impl FnOnce(u64) -> (u16, Vec<u8>)) -> Outcome {
        if self.link.closed || self.is_software() {
            self.counts.dropped += 1;
            return Outcome::Dropped;
        }
        let deadline = Instant::now() + ACK_BOUND;
        self.link.seq += 1;
        let (seq, (kind, payload)) = (self.link.seq, record(self.link.seq));
        let result = self.link.send(seq, FRAME_CLASS, kind, &payload, fds, deadline).and_then(|()| {
            self.counts.sent += 1;
            self.await_ack((page, seq), deadline)
        });
        self.settle(result)
    }

    /// Count RESULT, whether a paint was acked, as its outcome; an error
    /// closes the socket.
    fn settle(&mut self, result: Result<bool, String>) -> Outcome {
        match result {
            Ok(true) => {
                self.counts.acked += 1;
                Outcome::Acked
            }
            Ok(false) => {
                self.counts.dropped += 1;
                Outcome::Dropped
            }
            Err(reason) => {
                self.counts.dropped += 1;
                self.link.close();
                Outcome::Closed(reason)
            }
        }
    }

    /// Whether the paint (page, seq) TARGET was acked before DEADLINE.
    fn await_ack(&mut self, target: (u64, u64), deadline: Instant) -> Result<bool, String> {
        let class = self.mode.class();
        while let Some(record) = self.link.next(deadline)? {
            if note(&class, &mut self.mode, &record, Some(target))? {
                return Ok(true);
            }
        }
        Ok(false)
    }
}

/// Take in RECORD from the display; whether it acks TARGET. The display's
/// hello must agree on CLASS. A software helper's region whose paint it
/// acks is free again, a late ack among them; anything else is passed over.
fn note(class: &ClassRange, mode: &mut Mode, record: &Record, target: Option<(u64, u64)>) -> Result<bool, String> {
    if let Ok(hello) = Hello::read(record) {
        romacs_record::hello::agree(class, &hello.classes).version()?;
        return Ok(false);
    }
    let ack = match mode {
        Mode::Accelerated if (record.class, record.kind) == (FRAME_CLASS, frame::ACK) => frame::read_ack(&record.payload).ok(),
        Mode::Software(pictures) if (record.class, record.kind) == (SURFACE_CLASS, surface::ACK) => {
            surface::read_ack(&record.payload).ok().inspect(|&ack| pictures.acked(ack))
        }
        _ => None,
    };
    Ok(ack.is_some() && ack == target)
}

/// The socket and its framing.
struct Link {
    stream: UnixStream,
    decoder: Decoder,
    seq: u64,
    closed: bool,
}

impl Link {
    /// Close the socket for good; the display sees its end now, not when
    /// the helper exits.
    fn close(&mut self) {
        self.closed = true;
        let _ = self.stream.shutdown(std::net::Shutdown::Both);
    }

    fn send(&self, seq: u64, class: u16, kind: u16, payload: &[u8], fds: &[BorrowedFd<'_>], deadline: Instant) -> Result<(), String> {
        let mut bytes = Vec::new();
        romacs_record::record::encode(seq, class, kind, payload, &mut bytes);
        let left = remaining(deadline).ok_or("no time left to send a record")?;
        self.stream.set_write_timeout(Some(left)).map_err(|error| error.to_string())?;
        romacs_record::channel::send_all(&self.stream, &bytes, fds).map_err(|error| format!("sending a record: {error}"))
    }

    /// The display's next record, `None` once DEADLINE passes first.
    fn next(&mut self, deadline: Instant) -> Result<Option<Record>, String> {
        let mut buffer = [0u8; 4096];
        loop {
            if let Some(record) = self.decoder.pop().map_err(|error| format!("the display's records: {error}"))? {
                return Ok(Some(record));
            }
            let Some(left) = remaining(deadline) else { return Ok(None) };
            self.stream.set_read_timeout(Some(left)).map_err(|error| error.to_string())?;
            match self.stream.read(&mut buffer) {
                Ok(0) => return Err("the display closed the frame socket".into()),
                Ok(count) => self.decoder.push(&buffer[..count]),
                Err(error) if matches!(error.kind(), io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut) => return Ok(None),
                Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
                Err(error) => return Err(format!("reading the frame socket: {error}")),
            }
        }
    }
}

fn remaining(deadline: Instant) -> Option<Duration> {
    Some(deadline.saturating_duration_since(Instant::now())).filter(|left| !left.is_zero())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use std::os::fd::{AsFd, OwnedFd};

    fn paint(page: u64) -> frame::Paint {
        frame::Paint { page, seq: 0, width: 4, height: 2, format: 0x3432_5241, modifier: 7, planes: vec![frame::Plane { stride: 16, offset: 0, size: 32 }] }
    }

    /// The display's end: greeted, and its decoder.
    fn display(stream: &UnixStream) -> Decoder {
        let mut bytes = Vec::new();
        Hello { epoch: 0, pid: 1, classes: vec![frame_class()] }.record().encode_into(&mut bytes);
        (&*stream).write_all(&bytes).expect("hello");
        Decoder::default()
    }

    /// The display's next record, and the descriptors that came with it.
    fn next(stream: &UnixStream, decoder: &mut Decoder) -> (Record, Vec<OwnedFd>) {
        let (mut buffer, mut fds) = ([0u8; 4096], Vec::new());
        loop {
            if let Some(record) = decoder.pop().expect("decode") {
                return (record, fds);
            }
            let count = romacs_record::channel::receive(stream, &mut buffer, &mut fds).expect("receive");
            assert_ne!(count, 0, "the helper closed");
            decoder.push(&buffer[..count]);
        }
    }

    fn ack(stream: &UnixStream, page: u64, seq: u64) {
        let mut bytes = Vec::new();
        romacs_record::record::encode(seq, FRAME_CLASS, frame::ACK, &frame::ack(page, seq), &mut bytes);
        (&*stream).write_all(&bytes).expect("ack");
    }

    #[test]
    fn an_acked_paint_crosses_with_its_descriptors() {
        let (helper, theirs) = UnixStream::pair().expect("pair");
        let mut decoder = display(&theirs);
        let mut frames = Frames::new(helper).expect("frames");
        let display = std::thread::spawn(move || {
            // The hello and the paint may come in one receive.
            let (hello, early) = next(&theirs, &mut decoder);
            assert!(Hello::read(&hello).is_ok());
            let (record, fds) = next(&theirs, &mut decoder);
            let got = frame::Paint::decode(&record.payload).expect("paint");
            ack(&theirs, got.page, got.seq + 10);
            ack(&theirs, got.page, got.seq);
            (got, early.len() + fds.len())
        });
        let plane = std::fs::File::open("/dev/null").expect("a descriptor");
        assert_eq!(frames.paint(paint(3), &[plane.as_fd()]), Outcome::Acked);
        let (got, fds) = display.join().expect("display");
        assert_eq!((got.page, got.seq, got.modifier, fds), (3, 1, 7, 1));
        assert_eq!(frames.counts, Counts { sent: 1, acked: 1, dropped: 0 });
    }

    #[test]
    fn a_popup_paint_is_acked_as_a_paint_and_a_hide_goes_unanswered() {
        let (helper, theirs) = UnixStream::pair().expect("pair");
        let mut decoder = display(&theirs);
        let mut frames = Frames::new(helper).expect("frames");
        let display = std::thread::spawn(move || {
            let mut fds = next(&theirs, &mut decoder).1.len();
            let (record, more) = next(&theirs, &mut decoder);
            assert_eq!(record.kind, frame::POPUP_PAINT);
            let got = frame::PopupPaint::decode(&record.payload).expect("popup");
            ack(&theirs, got.paint.page, got.paint.seq);
            let (hide, _) = next(&theirs, &mut decoder);
            assert_eq!((hide.kind, frame::read_hide(&hide.payload)), (frame::POPUP_HIDE, Ok(5)));
            fds += more.len();
            (got, fds)
        });
        let plane = std::fs::File::open("/dev/null").expect("a descriptor");
        let popup = frame::PopupPaint { x: -4, y: 30, paint: paint(5) };
        assert_eq!(frames.popup(popup, &[plane.as_fd()]), Outcome::Acked);
        assert_eq!(frames.hide_popup(5), None);
        let (got, fds) = display.join().expect("display");
        assert_eq!((got.x, got.y, got.paint.page, got.paint.seq, fds), (-4, 30, 5, 1, 1));
        assert_eq!(frames.counts, Counts { sent: 1, acked: 1, dropped: 0 }, "a hide is no paint");
    }

    #[test]
    fn a_hide_on_a_broken_socket_closes_it_once() {
        let (helper, theirs) = UnixStream::pair().expect("pair");
        let mut frames = Frames::new(helper).expect("frames");
        drop(theirs);
        assert!(frames.hide_popup(1).is_some());
        assert_eq!(frames.hide_popup(1), None);
        assert_eq!(frames.paint(paint(1), &[]), Outcome::Dropped);
    }

    #[test]
    fn an_unacked_paint_is_dropped_within_the_bound_and_a_late_ack_passed_over() {
        let (helper, theirs) = UnixStream::pair().expect("pair");
        let _decoder = display(&theirs);
        let mut frames = Frames::new(helper).expect("frames");
        let start = Instant::now();
        assert_eq!(frames.paint(paint(1), &[]), Outcome::Dropped);
        assert!(start.elapsed() < ACK_BOUND * 4, "{:?}", start.elapsed());
        ack(&theirs, 1, 1);
        ack(&theirs, 1, 2);
        assert_eq!(frames.paint(paint(1), &[]), Outcome::Acked);
        assert_eq!(frames.counts, Counts { sent: 2, acked: 1, dropped: 1 });
    }

    #[test]
    fn a_closed_display_closes_the_socket_for_good() {
        let (helper, theirs) = UnixStream::pair().expect("pair");
        let mut frames = Frames::new(helper).expect("frames");
        drop(theirs);
        assert!(matches!(frames.paint(paint(1), &[]), Outcome::Closed(_)));
        assert_eq!(frames.paint(paint(1), &[]), Outcome::Dropped);
        assert_eq!(frames.counts.dropped, 2);
    }

    #[test]
    fn a_display_without_the_frame_class_closes_the_socket() {
        let (helper, theirs) = UnixStream::pair().expect("pair");
        let mut bytes = Vec::new();
        Hello { epoch: 0, pid: 1, classes: vec![] }.record().encode_into(&mut bytes);
        (&theirs).write_all(&bytes).expect("hello");
        let mut frames = Frames::new(helper).expect("frames");
        let Outcome::Closed(reason) = frames.paint(paint(1), &[]) else { panic!("not closed") };
        assert!(reason.contains("browser-frames"), "{reason}");
        theirs.set_read_timeout(Some(Duration::from_secs(5))).expect("timeout");
        let mut rest = Vec::new();
        (&theirs).read_to_end(&mut rest).expect("the display reads its end at once");
    }
}
