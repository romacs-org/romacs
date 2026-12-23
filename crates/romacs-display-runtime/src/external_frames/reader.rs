//! Records off a frame socket, each with the descriptors that ride beside
//! it: the browser's `browser-frames` class and the general
//! `surface-frames` one (`romacs_record::surface`).
//!
//! `surface-frames` is the class for any producer: whole pictures, in
//! shared memory or DMA-BUFs. `browser-frames` stays beside it for the
//! browser helper alone, because a page's popup widgets (a `<select>`'s
//! list, a date picker) come as paints of their own at a place in the
//! page's view, and hide again: `super::popup` composes them over the
//! page. That is CEF's model, not a general one, so it stays out of
//! `surface-frames`, whose v1 is kept to pictures and acks.

use std::collections::VecDeque;
use std::os::fd::OwnedFd;
use std::os::unix::net::UnixStream;

use romacs_browser_proto::frame::{self, Paint, PopupPaint};
use romacs_display_protocol::SurfaceStreamEnd;
use romacs_browser_proto::{FRAME_CLASS, frame_class};
use romacs_record::surface::{self, DmabufPaint, RegionMap, SURFACE_CLASS, ShmPaint, surface_class};
use romacs_record::{ClassRange, Decoder, Hello, Record};

/// What the peer sent.
#[cfg_attr(not(target_os = "linux"), expect(dead_code, reason = "a DMA-BUF paint's descriptors and a popup's hide are read only where DMA-BUFs are imported; elsewhere they close unread"))]
pub(super) enum Event {
    /// A paint of a page's view, and its planes' descriptors.
    Paint(Paint, Vec<OwnedFd>),
    /// A paint of a page's popup widget, and its planes' descriptors.
    Popup(PopupPaint, Vec<OwnedFd>),
    /// The page's popup widget closed.
    Hide(u64),
    /// A region to map, and its descriptor.
    Map(RegionMap, OwnedFd),
    /// A region to forget.
    Unmap(u64),
    /// A picture in a mapped region.
    Shm(ShmPaint),
    /// A picture in a DMA-BUF, and its planes' descriptors.
    Dmabuf(DmabufPaint, Vec<OwnedFd>),
    /// A record of a known kind that does not decode: its (producer, seq)
    /// when it is a paint that names them, so it is acked.
    Invalid(Option<(u64, u64)>, String),
}

/// The classes a frame socket's display speaks, in its hello: the
/// browser's only where its DMA-BUFs are imported.
pub(super) fn classes() -> Vec<ClassRange> {
    if cfg!(target_os = "linux") { vec![surface_class(), frame_class()] } else { vec![surface_class()] }
}

pub(super) struct Reader<'a> {
    stream: &'a UnixStream,
    decoder: Decoder,
    /// Descriptors received and not yet taken by a record, in order: each
    /// rides on the first byte of its record's send.
    fds: VecDeque<OwnedFd>,
    /// The peer closed its end: a read found end of file.
    closed: bool,
    /// The classes the peer's hello and this display agreed on: none before it.
    agreed: Vec<u16>,
}

impl<'a> Reader<'a> {
    pub fn new(stream: &'a UnixStream) -> Self { Self { stream, decoder: Decoder::default(), fds: VecDeque::new(), closed: false, agreed: Vec::new() } }

    /// Whether the stream ended because the peer closed it, not because it
    /// broke or carried what this side does not read.
    pub fn closed(&self) -> bool { self.closed }

    /// The next event; `None` once the stream ends or breaks, a hello
    /// shares neither class, a record is of a class not agreed on, a frame is
    /// malformed, or a record is short of descriptors, after which the stream
    /// is not read again.
    pub fn next(&mut self) -> Option<Event> {
        loop {
            while let Some(record) = self.decoder.pop().ok()? {
                if let Ok(hello) = Hello::read(&record) {
                    self.agreed = agreed(&hello);
                    if self.agreed.is_empty() { return None; }
                    continue;
                }
                if !self.agreed.contains(&record.class) { return None; }
                match record.class {
                    FRAME_CLASS if matches!(record.kind, frame::PAINT | frame::POPUP_PAINT | frame::POPUP_HIDE) => return self.browser(&record),
                    SURFACE_CLASS if matches!(record.kind, surface::REGION_MAP | surface::REGION_UNMAP | surface::SHM_PAINT | surface::DMABUF_PAINT) => {
                        return self.surface(&record);
                    }
                    _ => {}
                }
            }
            self.receive()?;
        }
    }

    /// RECORD, a browser frame of a kind [`Event`] has, as its event;
    /// `None` for one that ends the stream.
    fn browser(&mut self, record: &Record) -> Option<Event> {
        Some(match record.kind {
            frame::PAINT => {
                let paint = Paint::decode(&record.payload).ok()?;
                let fds = self.take(paint.planes.len())?;
                Event::Paint(paint, fds)
            }
            frame::POPUP_PAINT => {
                let popup = PopupPaint::decode(&record.payload).ok()?;
                let fds = self.take(popup.paint.planes.len())?;
                Event::Popup(popup, fds)
            }
            _ => Event::Hide(frame::read_hide(&record.payload).ok()?),
        })
    }

    /// RECORD, a surface frame of a kind [`Event`] has, as its event;
    /// `None` for one that ends the stream. A payload that does not decode
    /// is an [`Event::Invalid`], its descriptors closed, except a DMA-BUF
    /// paint's: how many ride beside it is unknown, so it ends the stream.
    fn surface(&mut self, record: &Record) -> Option<Event> {
        let payload = &record.payload;
        let invalid = |error: surface::SurfaceError| Event::Invalid(paint_id(record), error.to_string());
        Some(match record.kind {
            surface::REGION_MAP => {
                let fd = self.take(1)?.pop()?;
                RegionMap::decode(payload).map_or_else(invalid, |map| Event::Map(map, fd))
            }
            surface::REGION_UNMAP => surface::read_region_unmap(payload).map_or_else(invalid, Event::Unmap),
            surface::SHM_PAINT => ShmPaint::decode(payload).map_or_else(invalid, Event::Shm),
            _ => {
                let paint = DmabufPaint::decode(payload).ok()?;
                let fds = self.take(paint.planes.len())?;
                Event::Dmabuf(paint, fds)
            }
        })
    }

    fn take(&mut self, count: usize) -> Option<Vec<OwnedFd>> {
        (self.fds.len() >= count).then(|| self.fds.drain(..count).collect())
    }

    fn receive(&mut self) -> Option<()> {
        let mut buffer = [0u8; 4096];
        let mut fds = Vec::new();
        let count = romacs_record::channel::receive(self.stream, &mut buffer, &mut fds)
            .inspect_err(|error| self.closed = end_of(error) == SurfaceStreamEnd::Closed)
            .ok()?;
        self.closed = count == 0;
        if self.closed {
            return None;
        }
        self.decoder.push(&buffer[..count]);
        self.fds.extend(fds);
        Some(())
    }
}

/// How ERROR, a read or write of the socket failing, ends its stream:
/// closed when the peer hung up.
pub(super) fn end_of(error: &std::io::Error) -> SurfaceStreamEnd {
    match error.kind() {
        std::io::ErrorKind::BrokenPipe | std::io::ErrorKind::ConnectionReset => SurfaceStreamEnd::Closed,
        _ => SurfaceStreamEnd::Error,
    }
}

/// The classes this display speaks that a peer's HELLO shares.
fn agreed(hello: &Hello) -> Vec<u16> {
    classes().into_iter().filter(|ours| romacs_record::hello::agree(ours, &hello.classes).version().is_ok()).map(|ours| ours.id).collect()
}

/// The (producer, seq) a shared-memory paint's payload starts with.
fn paint_id(record: &Record) -> Option<(u64, u64)> {
    if record.kind != surface::SHM_PAINT {
        return None;
    }
    let mut reader = romacs_record::Reader(&record.payload);
    Some((reader.u64().ok()?, reader.u64().ok()?))
}
