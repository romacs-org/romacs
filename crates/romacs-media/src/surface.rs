//! Two sealed frame slots. The control loop never waits for the display:
//! when both are in flight, leave the latest frame with the decoder.

use std::io;
use std::os::unix::net::UnixStream;
use std::time::{Duration, Instant};

use romacs_record::surface::{self, PixelFormat, RegionMap, SURFACE_CLASS, ShmPaint};
use romacs_record::{Decoder, Hello, Record, RegionWriter, channel, hello, record};

const PRODUCER: u64 = 1;
const TIMEOUT: Duration = Duration::from_secs(5);

struct Slot {
    region: RegionWriter,
    capacity: usize,
    pending: Option<(u64, Instant)>,
}

pub(crate) struct Surface {
    socket: UnixStream,
    decoder: Decoder,
    handshake: Option<Instant>,
    seq: u64,
    slots: [Option<Slot>; 2],
    scratch: Vec<u8>,
}

impl Surface {
    pub(crate) fn new(socket: UnixStream) -> io::Result<Self> {
        socket.set_nonblocking(true)?;
        let mut bytes = Vec::new();
        // HOST(pure): identify the player to the display.
        let pid = std::process::id();
        Hello { epoch: 1, pid, classes: vec![surface::surface_class()] }.record().encode_into(&mut bytes);
        channel::send_all(&socket, &bytes, &[])?;
        Ok(Self {
            socket, decoder: Decoder::default(), handshake: Some(Instant::now()),
            seq: 0, slots: [None, None], scratch: Vec::new(),
        })
    }

    fn receive(&mut self, message: &Record) -> Result<(), String> {
        if self.handshake.is_some() {
            let peer = Hello::read(message).map_err(|e| e.to_string())?;
            hello::agree(&surface::surface_class(), &peer.classes).version()?;
            self.handshake = None;
            return Ok(());
        }
        if (message.class, message.kind) != (SURFACE_CLASS, surface::ACK) {
            return Ok(());
        }
        let (producer, seq) = surface::read_ack(&message.payload).map_err(|e| e.to_string())?;
        let slot = self.slots.iter_mut().flatten().find(|slot| {
            producer == PRODUCER && slot.pending.is_some_and(|(sent, _)| sent == seq)
        }).ok_or("unexpected surface acknowledgement")?;
        slot.pending = None;
        slot.region.reset();
        Ok(())
    }

    pub(crate) fn poll(&mut self) -> Result<(), String> {
        let mut buf = [0; 1024];
        match channel::receive(&self.socket, &mut buf, &mut Vec::new()) {
            Ok(0) => return Err("display closed the surface stream".into()),
            Ok(n) => self.decoder.push(&buf[..n]),
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => {}
            Err(e) => return Err(e.to_string()),
        }
        while let Some(message) = self.decoder.pop().map_err(|e| e.to_string())? {
            self.receive(&message)?;
        }
        let pending = self.slots.iter().flatten().filter_map(|s| s.pending.map(|(_, at)| at));
        if pending.chain(self.handshake).any(|at| at.elapsed() > TIMEOUT) {
            return Err("display timed out on the surface stream".into());
        }
        Ok(())
    }

    fn ensure_slot(&mut self, index: usize, region: u64, size: usize) -> io::Result<()> {
        let slot = &mut self.slots[index];
        if slot.as_ref().is_some_and(|s| s.capacity >= size) {
            return Ok(());
        }
        let writer = RegionWriter::create(size)?;
        let map = RegionMap { region, size: size as u64 };
        let mut bytes = Vec::new();
        self.seq += 1;
        record::encode(self.seq, SURFACE_CLASS, surface::REGION_MAP, &map.encode(), &mut bytes);
        channel::send_all(&self.socket, &bytes, &[writer.fd()])?;
        *slot = Some(Slot { region: writer, capacity: size, pending: None });
        Ok(())
    }

    /// False leaves the frame pending. Errors terminate the stream.
    pub(crate) fn paint(
        &mut self, width: u32, height: u32,
        render: impl FnOnce(&mut [u8], usize) -> Result<(), String>,
    ) -> Result<bool, String> {
        self.poll()?;
        if self.handshake.is_some() {
            return Ok(false);
        }
        let Some(index) = self.slots.iter().position(|s| s.as_ref().is_none_or(|s| s.pending.is_none())) else {
            return Ok(false);
        };
        let stride = width.checked_mul(4).and_then(|n| n.checked_next_multiple_of(64)).ok_or("invalid video width")?;
        let size = u64::from(stride) * u64::from(height);
        if !(1..=surface::MAX_REGION).contains(&size) {
            return Err(format!("invalid video size {width}x{height}"));
        }
        let size = usize::try_from(size).map_err(|e| e.to_string())?;
        let region = index as u64 + 1;
        self.ensure_slot(index, region, size).map_err(|e| e.to_string())?;
        // libmpv prefers 64-byte aligned rows. Never lend it a slice of
        // memory that another process can modify.
        if self.scratch.len() < size + 63 {
            self.scratch.resize(size + 63, 0);
        }
        let start = self.scratch.as_ptr().align_offset(64);
        let pixels = &mut self.scratch[start..start + size];
        render(pixels, stride as usize)?;
        self.submit(index, ShmPaint {
            producer: PRODUCER, seq: self.seq + 1, region, offset: 0,
            width, height, stride, format: PixelFormat::Rgba8Srgb,
        }, start..start + size)?;
        Ok(true)
    }

    fn submit(&mut self, index: usize, mut paint: ShmPaint, range: std::ops::Range<usize>) -> Result<(), String> {
        let slot = self.slots[index].as_mut().ok_or("missing video frame slot")?;
        let span = slot.region.put(&self.scratch[range]).ok_or("video frame exceeds slot")?;
        paint.offset = span.offset;
        self.seq = paint.seq;
        let mut bytes = Vec::new();
        record::encode(self.seq, SURFACE_CLASS, surface::SHM_PAINT, &paint.encode(), &mut bytes);
        channel::send_all(&self.socket, &bytes, &[]).map_err(|e| e.to_string())?;
        slot.pending = Some((self.seq, Instant::now()));
        Ok(())
    }
}

#[cfg(test)]
mod tests;
