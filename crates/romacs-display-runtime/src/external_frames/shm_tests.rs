//! The `surface-frames` class over a socketpair: a peer maps a region no
//! process can resize (`romacs_record::RegionWriter`) and paints from it.
//! The tests that read pixels back say `skipped:` without a GPU; the rest
//! need none. All run wherever the class is read, macOS included.

use std::os::fd::{AsFd, BorrowedFd};
use std::os::unix::net::UnixStream;
use std::sync::Arc;
use std::time::Duration;

use romacs_display_protocol::SurfaceStreamEnd;
use romacs_record::surface::{self, DmabufPaint, PixelFormat, Plane, RegionMap, SURFACE_CLASS, ShmPaint, surface_class};
use romacs_record::{Decoder, Hello, RegionWriter, Span};
use romacs_renderer_wgpu::gpu_policy::test_gpu;

use super::{Gpu, Key, Shared, StreamId, paint_counts, run};

/// Whether every pixel of TEXTURE, read back, is EXPECTED.
fn verdict(what: &str, expected: [u8; 4], device: &wgpu::Device, queue: &wgpu::Queue, texture: &wgpu::Texture) -> bool {
    let pixels = test_gpu::read_texture(device, queue, texture, Duration::from_secs(5));
    let differs = pixels.chunks(4).position(|pixel| pixel != expected);
    println!("{what}: {} ({} pixels of {expected:?}, first differing {differs:?})", if differs.is_none() && !pixels.is_empty() { "PASS" } else { "FAIL" }, pixels.len() / 4);
    differs.is_none() && !pixels.is_empty()
}

fn gpu() -> Option<Gpu> {
    let Some((device, queue)) = test_gpu::renderer_device("Romacs Surface Frames Test") else {
        println!("skipped: no GPU");
        return None;
    };
    Some(Gpu { device, queue, generation: 1 })
}

/// A peer of the `surface-frames` class: its socket, and a region of
/// 64 KiB it mapped as region 1.
struct Peer {
    socket: UnixStream,
    decoder: Decoder,
    region: RegionWriter,
    seq: u64,
}

impl Peer {
    fn send(&mut self, kind: u16, payload: &[u8], fds: &[BorrowedFd<'_>]) {
        self.seq += 1;
        let mut bytes = Vec::new();
        romacs_record::record::encode(self.seq, SURFACE_CLASS, kind, payload, &mut bytes);
        romacs_record::channel::send_all(&self.socket, &bytes, fds).expect("sent");
    }

    /// Paint SIZE pixels of PIXEL as PRODUCER in FORMAT from region 1,
    /// SHIFT bytes past where the pixels were put: its seq.
    fn paint(&mut self, producer: u64, (width, height): (u32, u32), format: PixelFormat, pixel: [u8; 4], shift: u64) -> u64 {
        let pixels: Vec<u8> = (0..width * height).flat_map(|_| pixel).collect();
        let Span { offset, .. } = self.region.put(&pixels).expect("room in the region");
        let paint = ShmPaint { producer, seq: self.seq + 1, region: 1, offset: offset + shift, width, height, stride: width * 4, format };
        self.send(surface::SHM_PAINT, &paint.encode(), &[]);
        self.region.release(Span { offset, len: pixels.len() as u64 }).expect("released");
        paint.seq
    }

    /// The next ack: (producer, seq).
    fn ack(&mut self) -> (u64, u64) {
        loop {
            if let Some(record) = self.decoder.pop().expect("a record") {
                if Hello::read(&record).is_ok() {
                    continue;
                }
                assert_eq!((record.class, record.kind), (SURFACE_CLASS, surface::ACK));
                return surface::read_ack(&record.payload).expect("an ack");
            }
            let mut buffer = [0u8; 256];
            let count = romacs_record::channel::receive(&self.socket, &mut buffer, &mut Vec::new()).expect("read");
            assert!(count > 0, "the import thread hung up");
            self.decoder.push(&buffer[..count]);
        }
    }
}

/// An import thread for stream ID on SHARED, and its peer, which has
/// said hello and mapped its region.
fn connect(id: StreamId, shared: &Arc<Shared>) -> Peer { connect_joined(id, shared).0 }

/// As [`connect`], with the import thread's handle, which gives how its
/// stream ended.
fn connect_joined(id: StreamId, shared: &Arc<Shared>) -> (Peer, std::thread::JoinHandle<SurfaceStreamEnd>) {
    let (ours, theirs) = UnixStream::pair().expect("a socketpair");
    ours.set_read_timeout(Some(Duration::from_secs(5))).expect("timeout");
    let thread_shared = Arc::clone(shared);
    let thread = std::thread::spawn(move || run(id, &theirs, thread_shared, || {}));
    let mut hello = Vec::new();
    Hello { epoch: 0, pid: 1, classes: vec![surface_class()] }.record().encode_into(&mut hello);
    romacs_record::channel::send_all(&ours, &hello, &[]).expect("hello");
    let mut peer = Peer { socket: ours, decoder: Decoder::default(), region: RegionWriter::create(64 << 10).expect("a region"), seq: 0 };
    let map = RegionMap { region: 1, size: 64 << 10 }.encode();
    let fd = peer.region.fd().try_clone_to_owned().expect("dup");
    peer.send(surface::REGION_MAP, &map, &[fd.as_fd()]);
    (peer, thread)
}

/// A peer's records are read only of the classes both hellos named: a
/// browser frame from a surfaces-only peer, and any before its hello, end
/// the stream instead of a paint no one would ack.
#[test]
fn a_record_of_a_class_not_agreed_on_ends_the_stream() {
    let hide = (romacs_browser_proto::FRAME_CLASS, romacs_browser_proto::frame::POPUP_HIDE, romacs_browser_proto::frame::hide(1));
    let unmap = (SURFACE_CLASS, surface::REGION_UNMAP, 1_u64.to_le_bytes().to_vec());
    for (greeted, (class, kind, payload)) in [(true, hide), (false, unmap)] {
        let (ours, theirs) = UnixStream::pair().expect("a socketpair");
        let thread = std::thread::spawn(move || run(StreamId(1), &theirs, Arc::new(Shared::default()), || {}));
        let mut bytes = Vec::new();
        if greeted { Hello { epoch: 0, pid: 1, classes: vec![surface_class()] }.record().encode_into(&mut bytes); }
        romacs_record::record::encode(1, class, kind, &payload, &mut bytes);
        romacs_record::channel::send_all(&ours, &bytes, &[]).expect("sent");
        assert_eq!(thread.join().expect("ended"), SurfaceStreamEnd::Error);
    }
}

fn producer(stream: StreamId, producer: u64) -> Key { Key { stream, producer } }

#[test]
fn a_bound_producers_picture_lands_in_its_surface_and_is_acked() {
    let Some(gpu) = gpu() else { return };
    let (device, queue) = (gpu.device.clone(), gpu.queue.clone());
    let shared = Arc::new(Shared::default());
    shared.set_gpu(Some(gpu));
    let stream = shared.new_stream();
    shared.bind(producer(stream, 1), 40);
    let mut peer = connect(stream, &shared);
    let seq = peer.paint(1, (4, 2), PixelFormat::Bgra8Srgb, [0x30, 0x60, 0x90, 0xff], 0);
    assert_eq!(peer.ack(), (1, seq));
    let installs = shared.take_mail().installs;
    assert_eq!(installs.len(), 1);
    let texture = &installs[0].texture;
    assert_eq!((installs[0].surface, texture.width(), texture.height(), texture.format()), (40, 4, 2, wgpu::TextureFormat::Bgra8UnormSrgb));
    assert!(verdict("shared memory", [0x30, 0x60, 0x90, 0xff], &device, &queue, texture));

    let seq = peer.paint(1, (4, 2), PixelFormat::Bgra8Srgb, [1, 2, 3, 0xff], 0);
    assert_eq!(peer.ack(), (1, seq));
    let mail = shared.take_mail();
    assert!(mail.installs.is_empty() && mail.painted.contains(&40), "the same size is written in place");
    assert!(verdict("written again", [1, 2, 3, 0xff], &device, &queue, texture));
}

#[test]
fn a_rebound_producer_paints_the_replacement_after_the_old_surface_is_freed() {
    let Some(gpu) = gpu() else { return };
    let shared = Arc::new(Shared::default());
    shared.set_gpu(Some(gpu));
    let stream = shared.new_stream();
    let key = producer(stream, 1);
    let mut peer = connect(stream, &shared);
    let paint = |peer: &mut Peer, surface| {
        let seq = peer.paint(1, (4, 2), PixelFormat::Rgba8Unorm, [1, 2, 3, 0xff], 0);
        assert_eq!(peer.ack(), (1, seq));
        let installs = shared.take_mail().installs;
        assert_eq!(installs.len(), 1);
        assert_eq!((installs[0].surface, installs[0].epoch), (surface, shared.binding(key).unwrap().epoch));
    };
    shared.bind(key, 40);
    paint(&mut peer, 40);
    shared.bind(key, 42);
    shared.unbind_surface(40);
    paint(&mut peer, 42);
}

#[test]
fn a_new_size_or_format_makes_a_new_texture() {
    let Some(gpu) = gpu() else { return };
    let shared = Arc::new(Shared::default());
    shared.set_gpu(Some(gpu));
    let stream = shared.new_stream();
    shared.bind(producer(stream, 1), 40);
    let mut peer = connect(stream, &shared);
    let installed = |peer: &mut Peer, size, format| {
        let seq = peer.paint(1, size, format, [9, 9, 9, 0xff], 0);
        assert_eq!(peer.ack(), (1, seq));
        shared.take_mail().installs.into_iter().map(|install| (install.texture.width(), install.texture.format())).collect::<Vec<_>>()
    };
    assert_eq!(installed(&mut peer, (4, 2), PixelFormat::Rgba8Unorm), [(4, wgpu::TextureFormat::Rgba8Unorm)]);
    assert_eq!(installed(&mut peer, (8, 2), PixelFormat::Rgba8Unorm), [(8, wgpu::TextureFormat::Rgba8Unorm)]);
    assert_eq!(installed(&mut peer, (8, 2), PixelFormat::Bgra8Unorm), [(8, wgpu::TextureFormat::Bgra8Unorm)]);
    assert_eq!(installed(&mut peer, (8, 2), PixelFormat::Bgra8Unorm), []);
}

/// A paint is acked whatever becomes of it: unbound, out of its region,
/// in a region never mapped, or of a format no one knows.
#[test]
fn every_paint_is_acked_even_when_dropped() {
    let Some(gpu) = gpu() else { return };
    let shared = Arc::new(Shared::default());
    shared.set_gpu(Some(gpu));
    let stream = shared.new_stream();
    let mut peer = connect(stream, &shared);
    let seq = peer.paint(1, (4, 2), PixelFormat::Rgba8Srgb, [1, 1, 1, 1], 0);
    assert_eq!(peer.ack(), (1, seq), "unbound");
    shared.bind(producer(stream, 1), 40);
    let seq = peer.paint(1, (4, 2), PixelFormat::Rgba8Srgb, [1, 1, 1, 1], 64 << 10);
    assert_eq!(peer.ack(), (1, seq), "past the region's end");
    let unmapped = ShmPaint { producer: 1, seq: 77, region: 9, offset: 0, width: 1, height: 1, stride: 4, format: PixelFormat::Rgba8Srgb };
    peer.send(surface::SHM_PAINT, &unmapped.encode(), &[]);
    assert_eq!(peer.ack(), (1, 77), "a region never mapped");
    let mut unknown = unmapped.encode();
    unknown[44..48].copy_from_slice(&9u32.to_le_bytes());
    peer.send(surface::SHM_PAINT, &unknown, &[]);
    assert_eq!(peer.ack(), (1, 77), "an unknown format");
    peer.send(surface::REGION_UNMAP, &surface::region_unmap(1), &[]);
    let seq = peer.paint(1, (4, 2), PixelFormat::Rgba8Srgb, [1, 1, 1, 1], 0);
    assert_eq!(peer.ack(), (1, seq), "a region since unmapped");
    assert!(shared.take_mail().installs.is_empty(), "nothing was installed");
}

/// Two streams whose peers both paint producer 1, bound to different
/// surfaces: each picture lands in its own.
#[test]
fn two_streams_with_the_same_producer_never_collide() {
    let Some(gpu) = gpu() else { return };
    let (device, queue) = (gpu.device.clone(), gpu.queue.clone());
    let shared = Arc::new(Shared::default());
    shared.set_gpu(Some(gpu));
    let (one, two) = (shared.new_stream(), shared.new_stream());
    shared.bind(producer(one, 1), 40);
    shared.bind(producer(two, 1), 41);
    let (mut first, mut second) = (connect(one, &shared), connect(two, &shared));
    let seq = first.paint(1, (4, 2), PixelFormat::Rgba8Unorm, [10, 20, 30, 0xff], 0);
    assert_eq!(first.ack(), (1, seq));
    let seq = second.paint(1, (4, 2), PixelFormat::Rgba8Unorm, [40, 50, 60, 0xff], 0);
    assert_eq!(second.ack(), (1, seq));
    let mut installs = shared.take_mail().installs;
    installs.sort_by_key(|install| install.surface);
    assert_eq!(installs.iter().map(|install| (install.key, install.surface)).collect::<Vec<_>>(), [(producer(one, 1), 40), (producer(two, 1), 41)]);
    assert!(verdict("stream one", [10, 20, 30, 0xff], &device, &queue, &installs[0].texture));
    assert!(verdict("stream two", [40, 50, 60, 0xff], &device, &queue, &installs[1].texture));
}

/// A region a peer could still shrink, a plain file, is refused: reading
/// it would kill the reader. Its paints are dropped, and acked.
#[test]
fn an_unsealed_region_is_refused() {
    let Some(gpu) = gpu() else { return };
    let shared = Arc::new(Shared::default());
    shared.set_gpu(Some(gpu));
    let stream = shared.new_stream();
    shared.bind(producer(stream, 1), 40);
    let mut peer = connect(stream, &shared);
    let file = tempfile::tempfile().expect("a file");
    file.set_len(4096).expect("sized");
    let fd = std::os::fd::OwnedFd::from(file);
    peer.send(surface::REGION_MAP, &RegionMap { region: 2, size: 4096 }.encode(), &[fd.as_fd()]);
    let paint = ShmPaint { producer: 1, seq: 5, region: 2, offset: 0, width: 1, height: 1, stride: 4, format: PixelFormat::Rgba8Srgb };
    peer.send(surface::SHM_PAINT, &paint.encode(), &[]);
    assert_eq!(peer.ack(), (1, 5));
    assert!(shared.take_mail().installs.is_empty());
}

/// With no device, a bound producer's paint is acked and counted dropped;
/// nothing is installed.
#[test]
fn without_a_device_a_paint_is_acked_and_dropped() {
    let shared = Arc::new(Shared::default());
    let stream = shared.new_stream();
    shared.bind(producer(stream, 1), 40);
    let mut peer = connect(stream, &shared);
    let (_, dropped) = paint_counts();
    let seq = peer.paint(1, (4, 2), PixelFormat::Rgba8Srgb, [1, 1, 1, 1], 0);
    assert_eq!(peer.ack(), (1, seq));
    assert!(paint_counts().1 > dropped, "counted as dropped");
    assert!(shared.take_mail().installs.is_empty());
}

/// A DMA-BUF paint's descriptors are taken with it, whether it is
/// imported or refused, so the next record's descriptor is its own: a
/// region mapped after it is the peer's region, and a paint from it lands.
#[test]
fn a_dmabuf_paint_keeps_the_descriptors_in_step() {
    let Some(gpu) = gpu() else { return };
    let shared = Arc::new(Shared::default());
    shared.set_gpu(Some(gpu));
    let stream = shared.new_stream();
    shared.bind(producer(stream, 1), 40);
    let mut peer = connect(stream, &shared);
    peer.send(surface::REGION_UNMAP, &surface::region_unmap(1), &[]);
    let stray = tempfile::tempfile().expect("a file");
    let paint = DmabufPaint { producer: 2, seq: 50, width: 4, height: 2, fourcc: u32::from_le_bytes(*b"AR24"), modifier: 0, planes: vec![Plane { stride: 16, offset: 0, size: 32 }] };
    peer.send(surface::DMABUF_PAINT, &paint.encode(), &[stray.as_fd()]);
    assert_eq!(peer.ack(), (2, 50), "acked in its class");
    let fd = peer.region.fd().try_clone_to_owned().expect("dup");
    peer.send(surface::REGION_MAP, &RegionMap { region: 1, size: 64 << 10 }.encode(), &[fd.as_fd()]);
    let seq = peer.paint(1, (4, 2), PixelFormat::Rgba8Unorm, [7, 7, 7, 0xff], 0);
    assert_eq!(peer.ack(), (1, seq));
    assert_eq!(shared.take_mail().installs.len(), 1, "the region mapped after it was the peer's");
}

/// A peer hanging up ends its import thread as closed, after its last
/// paint was acked; one that sends what cannot be read ends it as an
/// error. Either way the display's end of the socket is shut.
#[test]
fn a_stream_ends_as_its_peer_leaves_it() {
    let shared = Arc::new(Shared::default());
    let stream = shared.new_stream();
    let (mut peer, thread) = connect_joined(stream, &shared);
    let seq = peer.paint(1, (4, 2), PixelFormat::Rgba8Srgb, [1, 1, 1, 1], 0);
    assert_eq!(peer.ack(), (1, seq));
    drop(peer);
    assert_eq!(thread.join().expect("the thread"), SurfaceStreamEnd::Closed);

    let (mut peer, thread) = connect_joined(stream, &shared);
    peer.send(surface::DMABUF_PAINT, b"not a paint", &[]);
    assert_eq!(thread.join().expect("the thread"), SurfaceStreamEnd::Error);
    let mut rest = [0u8; 256];
    while romacs_record::channel::receive(&peer.socket, &mut rest, &mut Vec::new()).expect("the end, not a timeout") > 0 {}
}
