//! Multiplexed connection actor (`RemoteConn`): concurrent RPCs, cancellation,
//! push-event routing, and cache invalidation over one transport stream.
use std::collections::HashMap;
use std::io::{BufReader, BufWriter, Read, Write};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use crossbeam_channel::{Receiver, Sender, bounded, unbounded};
use romacs_remote_proto::frame::{
    Codec, FrameError, read_frame, read_handshake, write_frame_with_hint, write_handshake,
};
use romacs_remote_proto::msg::{ErrorCode, Event, Frame, HelloOk, Request, Response, RpcError};

use super::cache::RemoteCache;
use super::link::Link;
use super::procs::Procs;
use crate::lock;

pub type EventSink = Arc<dyn Fn(Event) + Send + Sync>;

/// The calls awaiting a reply, or `None` once the connection is closed: a
/// call either finds it open and is failed by the close, or finds it closed.
struct Calls(Mutex<Option<HashMap<u64, Sender<Response>>>>);

impl Calls {
    fn new() -> Self {
        Self(Mutex::new(Some(HashMap::new())))
    }

    fn is_open(&self) -> bool {
        lock(&self.0).is_some()
    }

    fn await_reply(&self, id: u64) -> Option<Receiver<Response>> {
        let (tx, rx) = bounded(1);
        lock(&self.0).as_mut()?.insert(id, tx);
        Some(rx)
    }

    /// Hand RES to the caller waiting on ID, if one still is.
    fn finish(&self, id: u64, res: Response) {
        let waiter = lock(&self.0).as_mut().and_then(|calls| calls.remove(&id));
        if let Some(tx) = waiter {
            let _ = tx.send(res);
        }
    }

    fn forget(&self, id: u64) {
        if let Some(calls) = lock(&self.0).as_mut() {
            calls.remove(&id);
        }
    }

    /// Fail every waiting call, and each later one.
    fn close(&self) {
        *lock(&self.0) = None;
    }
}

/// What ends with the connection, whichever of its threads finds out first.
pub(super) struct Live {
    calls: Calls,
    pub(super) procs: Procs,
    link: Link,
}

impl Live {
    fn close(&self) {
        self.calls.close();
        self.procs.close();
        self.link.close();
    }
}

pub struct RemoteConn {
    pub key: String,
    pub transport_kind: String,
    pub hello: HelloOk,
    pub codec: Codec,
    next_id: AtomicU64,
    tx: Sender<Frame>,
    pub(super) live: Arc<Live>,
    pub cache: Arc<Mutex<RemoteCache>>,
    pub last_rtt_us: AtomicU64,
    pub rpcs_sent: AtomicU64,
}

impl RemoteConn {
    /// Greet the agent READER and WRITER reach over LINK, and serve calls
    /// to it until LINK ends. Failing closes LINK.
    pub fn from_streams<R, W>(
        key: String,
        transport_kind: String,
        reader: R,
        writer: W,
        link: Link,
        cache_ttl: Duration,
        event_sink: EventSink,
    ) -> Result<Arc<Self>, RpcError>
    where
        R: Read + Send + 'static,
        W: Write + Send + 'static,
    {
        let mut reader = BufReader::with_capacity(64 * 1024, reader);
        let mut writer = BufWriter::with_capacity(64 * 1024, writer);
        let (codec, hello, rtt_us) = greet(&mut reader, &mut writer).inspect_err(|_| link.close())?;

        let (tx, rx) = unbounded::<Frame>();
        let conn = Arc::new(Self {
            key,
            transport_kind,
            hello,
            codec,
            next_id: AtomicU64::new(1),
            tx,
            live: Arc::new(Live { calls: Calls::new(), procs: Procs::default(), link }),
            cache: Arc::new(Mutex::new(RemoteCache::new(cache_ttl))),
            last_rtt_us: AtomicU64::new(rtt_us),
            rpcs_sent: AtomicU64::new(0),
        });
        conn.spawn_writer(writer, rx, rtt_us >= 5_000)?;
        conn.spawn_reader(reader, event_sink)?;
        Ok(conn)
    }

    /// Write queued frames until the last sender goes or the link fails. One
    /// that cannot be framed fails its own call: nothing of it was written.
    fn spawn_writer<W>(&self, mut writer: BufWriter<W>, rx: Receiver<Frame>, compress: bool) -> Result<(), RpcError>
    where
        W: Write + Send + 'static,
    {
        let (codec, live) = (self.codec, Arc::clone(&self.live));
        spawn("romacs-rc-tx", move || {
            while let Ok(frame) = rx.recv() {
                match write_frame_with_hint(&mut writer, &frame, codec, compress, compress) {
                    Ok(()) => {}
                    Err(FrameError::Io(_)) => break,
                    Err(unsent) => {
                        if let Frame::Request { id, .. } = frame {
                            live.calls.finish(id, Response::Error(RpcError::new(ErrorCode::Io, unsent.to_string())));
                        }
                    }
                }
                if rx.is_empty() && writer.flush().is_err() {
                    break;
                }
            }
            live.close();
        })
    }

    /// Route what the agent sends until the link ends, then close the connection.
    fn spawn_reader<R>(&self, mut reader: BufReader<R>, event_sink: EventSink) -> Result<(), RpcError>
    where
        R: Read + Send + 'static,
    {
        let (codec, live) = (self.codec, Arc::clone(&self.live));
        let cache = Arc::clone(&self.cache);
        spawn("romacs-rc-rx", move || {
            while let Ok(frame) = read_frame(&mut reader, codec) {
                match frame {
                    Frame::Response { id, res } => live.calls.finish(id, res),
                    Frame::Event(Event::CacheInvalidate { paths }) => lock(&cache).pushed_changes(&paths),
                    Frame::Event(Event::CacheUnwatched { dirs }) => lock(&cache).pushed_unwatched(&dirs),
                    Frame::Event(ev) => {
                        if let Some(ev) = live.procs.deliver(ev) {
                            event_sink(ev);
                        }
                    }
                    Frame::Request { .. } | Frame::Cancel { .. } => {}
                }
            }
            live.close();
        })
    }

    pub fn is_alive(&self) -> bool {
        self.live.calls.is_open()
    }

    /// What GET finds in the cache, and the time of asking to pass to
    /// [`RemoteCache::promised`] with the answer to a call.
    pub(super) fn recall<T>(&self, get: impl FnOnce(&RemoteCache) -> T) -> (T, u64) {
        let cache = lock(&self.cache);
        (get(&cache), cache.pushes())
    }

    /// Issue a synchronous RPC with timeout (default 30s).
    pub fn call(&self, op: Request) -> Result<Response, RpcError> {
        self.call_with_timeout(op, Duration::from_secs(30))
    }

    /// Issue an RPC while periodically calling `poll_quit` so Emacs `C-g`
    /// cancels the in-flight RPC immediately instead of stalling the VM.
    pub fn call_quittable<F>(&self, op: Request, timeout: Duration, mut poll_quit: F) -> Result<Response, RpcError>
    where
        F: FnMut() -> bool,
    {
        let (id, resp_rx) = self.request(op)?;
        let start = Instant::now();
        let step = Duration::from_millis(15);
        loop {
            match resp_rx.recv_timeout(step) {
                Ok(resp) => {
                    self.last_rtt_us.store(micros(start), Ordering::Relaxed);
                    return match resp {
                        Response::Error(err) => Err(err),
                        ok => Ok(ok),
                    };
                }
                Err(crossbeam_channel::RecvTimeoutError::Timeout) => {
                    if poll_quit() {
                        let _ = self.tx.send(Frame::Cancel { id });
                        self.live.calls.forget(id);
                        return Err(RpcError::new(ErrorCode::Cancelled, "quit"));
                    }
                    if start.elapsed() >= timeout {
                        let _ = self.tx.send(Frame::Cancel { id });
                        self.live.calls.forget(id);
                        return Err(RpcError::new(ErrorCode::Io, "remote RPC timed out"));
                    }
                }
                Err(crossbeam_channel::RecvTimeoutError::Disconnected) => {
                    return Err(RpcError::new(ErrorCode::Io, "remote connection lost"));
                }
            }
        }
    }

    pub fn call_with_timeout(&self, op: Request, timeout: Duration) -> Result<Response, RpcError> {
        self.call_quittable(op, timeout, || false)
    }

    /// Send OP; its answer arrives on the receiver, which the end of the
    /// connection closes.
    pub(super) fn start(&self, op: Request) -> Result<Receiver<Response>, RpcError> {
        self.request(op).map(|(_, answer)| answer)
    }

    fn request(&self, op: Request) -> Result<(u64, Receiver<Response>), RpcError> {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let answer = self.live.calls.await_reply(id).ok_or_else(closed)?;
        self.rpcs_sent.fetch_add(1, Ordering::Relaxed);
        self.tx.send(Frame::Request { id, op }).map_err(|_| closed())?;
        Ok((id, answer))
    }

    pub fn fire_and_forget(&self, op: Request) -> Result<(), RpcError> {
        if !self.is_alive() {
            return Err(closed());
        }
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        self.rpcs_sent.fetch_add(1, Ordering::Relaxed);
        self.tx
            .send(Frame::Request { id, op })
            .map_err(|_| closed())
    }

    pub fn ping_us(&self) -> Result<u64, RpcError> {
        let t0 = Instant::now();
        let _ = self.call_with_timeout(Request::Ping, Duration::from_secs(5))?;
        let us = micros(t0);
        self.last_rtt_us.store(us, Ordering::Relaxed);
        Ok(us)
    }

    /// End the connection: its calls fail and its processes are lost.
    pub fn close(&self) {
        self.live.close();
    }
}

impl Drop for RemoteConn {
    fn drop(&mut self) {
        self.close();
    }
}

pub(super) fn closed() -> RpcError {
    RpcError::new(ErrorCode::Io, "remote connection closed")
}

fn micros(since: Instant) -> u64 {
    u64::try_from(since.elapsed().as_micros()).unwrap_or(u64::MAX)
}

pub(super) fn spawn(name: &str, body: impl FnOnce() + Send + 'static) -> Result<(), RpcError> {
    thread::Builder::new().name(name.to_owned()).spawn(body).map(drop).map_err(|e| RpcError::from_io(&e))
}

/// Agree with the agent on a codec, and time its answer.
fn greet(reader: &mut impl Read, writer: &mut impl Write) -> Result<(Codec, HelloOk, u64), RpcError> {
    let (_ver, codec) =
        read_handshake(reader).map_err(|e| RpcError::new(ErrorCode::Io, format!("handshake read failed: {e}")))?;
    let t0 = Instant::now();
    write_handshake(writer, codec)
        .map_err(|e| RpcError::new(ErrorCode::Io, format!("handshake write failed: {e}")))?;
    // The agent sends its Hello (id 0) unasked, which saves a round trip.
    let hello = read_initial_hello(reader, codec)?;
    Ok((codec, hello, micros(t0)))
}

fn read_initial_hello(reader: &mut impl Read, codec: Codec) -> Result<HelloOk, RpcError> {
    match read_frame(reader, codec)
        .map_err(|e| RpcError::new(ErrorCode::Io, format!("initial hello read failed: {e}")))?
    {
        Frame::Response { res: Response::Hello(h), .. } => Ok(h),
        Frame::Response { res: Response::Error(e), .. } => Err(e),
        other => Err(RpcError::new(ErrorCode::Io, format!("expected initial Hello, got {other:?}"))),
    }
}
