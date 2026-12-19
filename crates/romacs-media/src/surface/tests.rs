use std::os::fd::{AsFd, OwnedFd};

use romacs_record::{RegionReader, Span};

use super::*;

struct Peer {
    socket: UnixStream,
    decoder: Decoder,
    fds: Vec<OwnedFd>,
}

impl Peer {
    fn next(&mut self) -> Record {
        let mut buf = [0; 1024];
        loop {
            if let Some(record) = self.decoder.pop().unwrap() {
                return record;
            }
            let n = channel::receive(&self.socket, &mut buf, &mut self.fds).unwrap();
            assert!(n > 0);
            self.decoder.push(&buf[..n]);
        }
    }

    fn ack(&self, paint: ShmPaint) {
        let mut bytes = Vec::new();
        record::encode(1, SURFACE_CLASS, surface::ACK, &surface::ack(PRODUCER, paint.seq), &mut bytes);
        channel::send_all(&self.socket, &bytes, &[]).unwrap();
    }

    fn mapped(&mut self) -> (RegionReader, ShmPaint) {
        let record = self.next();
        assert_eq!(record.kind, surface::REGION_MAP);
        let map = RegionMap::decode(&record.payload).unwrap();
        let reader = RegionReader::open(self.fds.remove(0).as_fd()).unwrap();
        let paint = self.paint();
        assert_eq!(map.region, paint.region);
        (reader, paint)
    }

    fn paint(&mut self) -> ShmPaint {
        let record = self.next();
        assert_eq!((record.class, record.kind), (SURFACE_CLASS, surface::SHM_PAINT));
        let paint = ShmPaint::decode(&record.payload).unwrap();
        assert_eq!(paint.producer, PRODUCER);
        assert_eq!(paint.format, PixelFormat::Rgba8Srgb);
        paint
    }
}

fn pair() -> (Surface, Peer) {
    let (a, socket) = UnixStream::pair().unwrap();
    socket.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
    let mut surface = Surface::new(a).unwrap();
    let mut peer = Peer { socket, decoder: Decoder::default(), fds: Vec::new() };
    let hello = Hello::read(&peer.next()).unwrap();
    let mut bytes = Vec::new();
    hello.record().encode_into(&mut bytes);
    channel::send_all(&peer.socket, &bytes[..4], &[]).unwrap();
    assert!(!surface.paint(1, 1, |_, _| panic!("incomplete hello")).unwrap());
    channel::send_all(&peer.socket, &bytes[4..], &[]).unwrap();
    (surface, peer)
}

fn frame(surface: &mut Surface, w: u32, color: u8) {
    assert!(surface.paint(w, 2, |pixels, stride| {
        assert_eq!(pixels.as_ptr().align_offset(64), 0);
        assert_eq!(stride % 64, 0);
        pixels.fill(color);
        Ok(())
    }).unwrap());
}

#[test]
fn reuse_only_the_acknowledged_frame_and_remap_on_growth() {
    let (mut surface, mut peer) = pair();
    frame(&mut surface, 3, 10);
    let (first, a) = peer.mapped();
    frame(&mut surface, 3, 20);
    let (second, b) = peer.mapped();
    assert_ne!(a.region, b.region);
    assert!(!surface.paint(3, 2, |_, _| panic!("both slots busy")).unwrap());
    peer.ack(b);
    frame(&mut surface, 3, 30);
    let c = peer.paint();
    assert_eq!(b.region, c.region);
    let pixel = Span { offset: 0, len: 4 };
    assert_eq!(first.copy(pixel).unwrap(), [10; 4]);
    assert_eq!(second.copy(pixel).unwrap(), [30; 4]);
    peer.ack(a);
    frame(&mut surface, 100, 40);
    let (larger, d) = peer.mapped();
    assert_eq!(d.region, a.region);
    assert_eq!(larger.copy(pixel).unwrap(), [40; 4]);
    assert_eq!(first.copy(pixel).unwrap(), [10; 4]);
    peer.ack(b);
    assert!(surface.poll().is_err(), "stale ACK must not release c");
}

#[test]
fn refuses_invalid_size_and_reports_closed_stream() {
    let (mut surface, peer) = pair();
    for width in [0, u32::MAX, 1 << 24] {
        assert!(surface.paint(width, 10, |_, _| panic!("invalid geometry")).is_err());
    }
    drop(peer);
    assert!(surface.poll().is_err());
}
