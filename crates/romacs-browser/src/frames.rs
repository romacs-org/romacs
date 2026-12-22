//! The frame socket: each accelerated paint goes to the display runtime,
//! its DMA-BUF planes' descriptors beside the record, and the helper waits
//! for the paint's ack, [`ACK_BOUND`] at most, before it gives CEF its
//! buffer back. A popup widget's paint goes the same way, at its place in
//! the view; its close goes unanswered.
//!
//! A software helper ([`Frames::software`]) speaks `surface-frames`
//! instead: CEF paints in memory, and [`software`] copies each picture
//! into a shared region, the page's popup widget composed over its view,
//! and sends it as a paint of the page.
//!
//! One paint at most is outstanding, whatever its page. While it is
//! unacked, every other paint is skipped at once: the caller runs on CEF's
//! UI thread, and a display that stalls must not stall the pages' input.
//! A skipped paint may be the last a page makes, so the caller has CEF
//! paint the page again later. A paint unacked for [`GIVE_UP`] is given up
//! on, so a lost ack freezes no page.
//!
//! A record goes whole or not at all, or breaks the stream ([`Link::send`]).
//! One that did not go is a skipped paint. A popup's hide that did not go
//! stays pending: it goes before the page's next record, unless that is a
//! paint of a newer popup, or when the caller retries it.
//!
//! The helper sends its hello when the socket is adopted and reads the
//! display's whenever it arrives, so a display that attaches late delays
//! no start. Only a broken stream (a record cut short, a socket error, the
//! display's end) closes the socket, for good: every later paint is dropped.

mod link;
mod software;

use std::collections::HashSet;
use std::io;
use std::os::fd::BorrowedFd;
use std::os::unix::net::UnixStream;
use std::time::{Duration, Instant};

use romacs_browser_proto::{FRAME_CLASS, frame, frame_class};
use romacs_record::surface::{self, SURFACE_CLASS, surface_class};
use romacs_record::{ClassRange, Hello, Record};

use link::{Link, Sent};
pub use software::{Change, Pixels};

/// How long a paint waits for its ack.
pub const ACK_BOUND: Duration = Duration::from_millis(50);

/// How long a paint stays outstanding: as long as the display waits for
/// its GPU to copy one (`COPY_WAIT` in its importer).
const GIVE_UP: Duration = Duration::from_secs(1);

/// What became of the paints so far. A dropped one was late, skipped or
/// had no open socket.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Counts {
    pub sent: u64,
    pub acked: u64,
    pub dropped: u64,
}

/// What became of one paint, or of a popup's hide.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Outcome {
    Acked,
    /// Sent, and not acked within the bound.
    Late,
    /// Not sent, for now: the display is behind.
    Skipped,
    /// Not sent, nor would it be again: the socket is closed, or the paint
    /// is one this helper cannot carry.
    Dropped,
    /// The socket broke, for this reason, and is closed; every later paint
    /// is [`Outcome::Dropped`].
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

/// The paint the display has and did not ack.
struct Outstanding {
    /// Its page and sequence number, as its ack names it.
    paint: (u64, u64),
    since: Instant,
}

/// The helper's end of the frame socket.
///
/// The `_at` methods take the time they start at, for the tests to choose.
pub struct Frames {
    link: Link,
    mode: Mode,
    outstanding: Option<Outstanding>,
    /// The pages whose popup's hide has not gone (accelerated only: a
    /// software picture is composed without the popup).
    hides: HashSet<u64>,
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
        Ok(Self { link: Link::new(stream), mode, outstanding: None, hides: HashSet::new(), counts: Counts::default() })
    }

    /// Whether pages paint in memory for [`Frames::present`], not in
    /// shared textures.
    #[must_use]
    pub fn is_software(&self) -> bool { matches!(self.mode, Mode::Software(_)) }

    /// Send PAINT, numbered here, with FDS, its planes' descriptors, which
    /// stay the caller's; and wait for its ack. A software helper drops it.
    pub fn paint(&mut self, paint: frame::Paint, fds: &[BorrowedFd<'_>]) -> Outcome { self.paint_at(Instant::now(), paint, fds) }

    fn paint_at(&mut self, now: Instant, mut paint: frame::Paint, fds: &[BorrowedFd<'_>]) -> Outcome {
        self.exchange(now, paint.page, frame::PAINT, fds, |seq| {
            paint.seq = seq;
            paint.encode()
        })
    }

    /// Send POPUP, a paint of its page's popup widget, as [`Frames::paint`]
    /// sends a page's.
    pub fn popup(&mut self, popup: frame::PopupPaint, fds: &[BorrowedFd<'_>]) -> Outcome { self.popup_at(Instant::now(), popup, fds) }

    fn popup_at(&mut self, now: Instant, mut popup: frame::PopupPaint, fds: &[BorrowedFd<'_>]) -> Outcome {
        self.exchange(now, popup.paint.page, frame::POPUP_PAINT, fds, |seq| {
            popup.paint.seq = seq;
            popup.encode()
        })
    }

    /// Say PAGE's popup widget closed. Nothing answers it, and it is no
    /// paint: the counts stay, and `None` says it went. One that did not
    /// is [`Outcome::Skipped`] and stays pending. A software helper paints
    /// the page again without the popup instead, and that paint's end is
    /// the outcome.
    pub fn hide_popup(&mut self, page: u64) -> Option<Outcome> { self.hide_popup_at(Instant::now(), page) }

    fn hide_popup_at(&mut self, now: Instant, page: u64) -> Option<Outcome> {
        if self.is_software() {
            return self.present_at(now, page, Change::Hidden);
        }
        if self.link.closed {
            return None;
        }
        self.hides.insert(page);
        let sent = self.send_hide(now, page);
        self.settle_hide(sent)
    }

    /// Send PAGE's hide if one is pending and the display keeps up, as
    /// [`Frames::hide_popup`] says.
    pub fn retry_hide(&mut self, page: u64) -> Option<Outcome> { self.retry_hide_at(Instant::now(), page) }

    fn retry_hide_at(&mut self, now: Instant, page: u64) -> Option<Outcome> {
        if self.link.closed || !self.hides.contains(&page) {
            return None;
        }
        let sent = self.ready(now).and_then(|ready| if ready { self.send_hide(now, page) } else { Ok(Sent::Nothing) });
        self.settle_hide(sent)
    }

    /// Apply CHANGE to PAGE's software picture and send the picture as it
    /// now looks, waiting for its ack; `None` when nothing was sent: the
    /// change shows nothing yet (a popup over no view), or the helper is
    /// accelerated. A picture skipped is kept as changed.
    pub fn present(&mut self, page: u64, change: Change<'_>) -> Option<Outcome> { self.present_at(Instant::now(), page, change) }

    fn present_at(&mut self, now: Instant, page: u64, change: Change<'_>) -> Option<Outcome> {
        let Mode::Software(pictures) = &mut self.mode else { return None };
        if !pictures.apply(page, change) {
            return None;
        }
        let result = if self.link.closed { Ok(Outcome::Dropped) } else { self.send_picture(now, page) };
        Some(self.settle(result))
    }

    /// Forget PAGE, which closed: its software picture and pending hide.
    pub fn forget(&mut self, page: u64) {
        self.hides.remove(&page);
        self.forget_picture(page);
    }

    /// Forget PAGE's software picture: no surface shows it for now. A
    /// pending hide stays: the page may show on a new surface already, with
    /// the popup it is to close.
    pub fn forget_picture(&mut self, page: u64) {
        if let Mode::Software(pictures) = &mut self.mode {
            pictures.forget(page);
        }
    }

    /// Send PAGE's composed picture as an SHM paint and wait for its ack.
    fn send_picture(&mut self, now: Instant, page: u64) -> Result<Outcome, String> {
        if !self.ready(now)? {
            return Ok(Outcome::Skipped);
        }
        let Mode::Software(pictures) = &mut self.mode else { return Ok(Outcome::Dropped) };
        if self.outstanding.is_some() {
            pictures.abandon();
        }
        let (copying, seq) = (Instant::now(), self.link.number());
        let (map, paint) = match pictures.prepare(page, seq) {
            Ok(Some(prepared)) => (prepared.map, prepared.paint),
            Ok(None) => return Ok(Outcome::Dropped),
            // No memory for a region now is no fault of the stream.
            Err(_) => return Ok(Outcome::Skipped),
        };
        // The bound starts once the pixels are in the region.
        let deadline = now + copying.elapsed() + ACK_BOUND;
        if let Some((map, fd)) = map {
            if self.link.send(seq, SURFACE_CLASS, surface::REGION_MAP, &map.encode(), &[fd], deadline)? == Sent::Nothing {
                return Ok(self.refused(now));
            }
            pictures.mapped();
        }
        match self.link.send(seq, SURFACE_CLASS, surface::SHM_PAINT, &paint.encode(), &[], deadline)? {
            Sent::Whole => self.await_ack((page, seq), now, deadline),
            Sent::Nothing => Ok(self.refused(now)),
        }
    }

    /// Send PAGE's paint of KIND, its payload made by ENCODE from its
    /// sequence number, with FDS, and wait for its ack.
    fn exchange(&mut self, now: Instant, page: u64, kind: u16, fds: &[BorrowedFd<'_>], encode: impl FnOnce(u64) -> Vec<u8>) -> Outcome {
        let result = if self.link.closed || self.is_software() { Ok(Outcome::Dropped) } else { self.try_exchange(now, page, kind, fds, encode) };
        self.settle(result)
    }

    fn try_exchange(&mut self, now: Instant, page: u64, kind: u16, fds: &[BorrowedFd<'_>], encode: impl FnOnce(u64) -> Vec<u8>) -> Result<Outcome, String> {
        if !self.ready(now)? {
            return Ok(Outcome::Skipped);
        }
        // A popup's paint replaces the popup a pending hide would close.
        if kind != frame::POPUP_PAINT && self.hides.contains(&page) && self.send_hide(now, page)? == Sent::Nothing {
            return Ok(Outcome::Skipped);
        }
        let (seq, deadline) = (self.link.number(), now + ACK_BOUND);
        if self.link.send(seq, FRAME_CLASS, kind, &encode(seq), fds, deadline)? == Sent::Nothing {
            return Ok(self.refused(now));
        }
        self.hides.remove(&page);
        self.await_ack((page, seq), now, deadline)
    }

    /// Send PAGE's hide, pending until it went.
    fn send_hide(&mut self, now: Instant, page: u64) -> Result<Sent, String> {
        let seq = self.link.number();
        let sent = self.link.send(seq, FRAME_CLASS, frame::POPUP_HIDE, &frame::hide(page), &[], now + ACK_BOUND)?;
        match sent {
            Sent::Whole => { self.hides.remove(&page); }
            Sent::Nothing => { self.refused(now); }
        }
        Ok(sent)
    }

    /// The socket took nothing at NOW. A paint given up on is waited for
    /// anew, so a socket that stays full is not tried, and waited on, at
    /// every paint.
    fn refused(&mut self, now: Instant) -> Outcome {
        if let Some(outstanding) = &mut self.outstanding {
            outstanding.since = outstanding.since.max(now);
        }
        Outcome::Skipped
    }

    /// Whether a paint may go at NOW: none is outstanding, by the acks that
    /// already came, or the one that is was given up on.
    fn ready(&mut self, now: Instant) -> Result<bool, String> {
        while let Some(record) = self.link.next(None)? {
            self.take(&record)?;
        }
        Ok(self.outstanding.as_ref().is_none_or(|paint| now.saturating_duration_since(paint.since) >= GIVE_UP))
    }

    /// PAINT, a (page, seq), went at NOW: wait for its ack until DEADLINE.
    fn await_ack(&mut self, paint: (u64, u64), now: Instant, deadline: Instant) -> Result<Outcome, String> {
        self.counts.sent += 1;
        self.outstanding = Some(Outstanding { paint, since: now });
        while let Some(record) = self.link.next(Some(deadline))? {
            self.take(&record)?;
            if self.outstanding.is_none() {
                return Ok(Outcome::Acked);
            }
        }
        Ok(Outcome::Late)
    }

    /// Take in RECORD from the display. Its hello must agree on the class,
    /// and the outstanding paint's ack ends it; anything else, the ack of
    /// a paint given up on among them, is passed over.
    fn take(&mut self, record: &Record) -> Result<(), String> {
        if let Ok(hello) = Hello::read(record) {
            return romacs_record::hello::agree(&self.mode.class(), &hello.classes).version().map(drop);
        }
        let ack = match (&self.mode, record.class, record.kind) {
            (Mode::Accelerated, FRAME_CLASS, frame::ACK) => frame::read_ack(&record.payload).ok(),
            (Mode::Software(_), SURFACE_CLASS, surface::ACK) => surface::read_ack(&record.payload).ok(),
            _ => None,
        };
        self.outstanding.take_if(|outstanding| Some(outstanding.paint) == ack);
        Ok(())
    }

    /// Count a paint that ended as RESULT; an error closes the socket.
    fn settle(&mut self, result: Result<Outcome, String>) -> Outcome {
        let outcome = result.unwrap_or_else(|reason| self.broke(reason));
        match outcome {
            Outcome::Acked => self.counts.acked += 1,
            _ => self.counts.dropped += 1,
        }
        outcome
    }

    /// What RESULT, a hide's sending, is to the caller.
    fn settle_hide(&mut self, result: Result<Sent, String>) -> Option<Outcome> {
        match result {
            Ok(Sent::Whole) => None,
            Ok(Sent::Nothing) => Some(Outcome::Skipped),
            Err(reason) => Some(self.broke(reason)),
        }
    }

    /// The stream broke for REASON: close the socket.
    fn broke(&mut self, reason: String) -> Outcome {
        self.link.close();
        Outcome::Closed(reason)
    }
}

#[cfg(test)]
mod tests;
