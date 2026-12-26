//! Multiplexed connection actor (`RemoteConn`): concurrent RPCs, cancellation,
//! push-event routing, and cache invalidation over one transport stream.
use std::collections::HashMap;
use std::io::{BufReader, BufWriter, Read, Write};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use crossbeam_channel::{Receiver, RecvTimeoutError, Sender, bounded, unbounded};
use romacs_remote_proto::frame::{
    Codec, FrameError, read_frame, read_handshake, write_frame_with_hint, write_handshake,
};
use romacs_remote_proto::msg::{ErrorCode, Event, Frame, HelloOk, Request, Response, RpcError, WatchEventKind};

use super::cache::RemoteCache;
use super::link::Link;
use super::procs::Procs;
use super::watching::Watching;
use crate::lock;

pub type EventSink = Arc<dyn Fn(Event) + Send + Sync>;

/// Whether whoever waits wants to stop waiting.
pub type Quit<'a> = dyn FnMut() -> bool + 'a;

pub(super) const CALL_TIMEOUT: Duration = Duration::from_secs(30);

/// For a command, or for what a file holds: the largest message, 16 MiB,
/// passes in time at half a megabit per second.
pub(super) const LONG_CALL: Duration = Duration::from_mins(5);

/// Ends the message of a change that got no answer.
pub const MAYBE_DONE: &str = "it may have been done all the same";

/// Whether OP changes a file.
fn changes(op: &Request) -> bool {
    use Request::{Copy, HardLink, Mkdir, Remove, Rename, SetModes, SetTimes, Symlink, WriteFile};
    matches!(
        op,
        WriteFile { .. } | Mkdir { .. } | Remove { .. } | Rename { .. } | Copy { .. }
            | Symlink { .. } | HardLink { .. } | SetModes { .. } | SetTimes { .. }
    )
}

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
    pub(super) watching: Watching,
    link: Arc<Link>,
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
        link: impl Into<Arc<Link>>,
        cache_ttl: Duration,
        event_sink: EventSink,
    ) -> Result<Arc<Self>, RpcError>
    where
        R: Read + Send + 'static,
        W: Write + Send + 'static,
    {
        let link = link.into();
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
            live: Arc::new(Live { calls: Calls::new(), procs: Procs::default(), watching: Watching::default(), link }),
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

    /// Route what the agent sends until the link ends, then close the
    /// connection and tell its watches' users, after all else they are told.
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
                        if let Event::WatchEvent { watch_id, kind: WatchEventKind::Stopped, .. } = ev {
                            live.watching.remove(watch_id);
                        }
                        if let Some(ev) = live.procs.deliver(ev) {
                            event_sink(ev);
                        }
                    }
                    Frame::Request { .. } | Frame::Cancel { .. } => {}
                }
            }
            live.close();
            live.watching.end().for_each(|stopped| event_sink(stopped));
        })
    }

    pub fn is_alive(&self) -> bool {
        self.live.calls.is_open()
    }

    /// What GET finds in the cache, and the time of asking to pass to
    /// [`Self::keep`] with the answer to a call.
    pub(super) fn recall<T>(&self, get: impl FnOnce(&RemoteCache) -> T) -> (T, u64) {
        let cache = lock(&self.cache);
        (get(&cache), cache.pushes())
    }

    /// PUT the answer to a call made at ASKED into the cache. If the agent has
    /// pushed a change since, the answer may be older than that, and is not kept.
    pub(super) fn keep(&self, asked: u64, put: impl FnOnce(&mut RemoteCache)) {
        let mut cache = lock(&self.cache);
        if cache.pushes() == asked {
            put(&mut cache);
        }
    }

    /// Issue a synchronous RPC with the usual timeout.
    pub fn call(&self, op: Request) -> Result<Response, RpcError> {
        self.ask(op, &mut || false)
    }

    /// [`Self::call`], which QUIT can end.
    pub fn ask(&self, op: Request, quit: &mut Quit<'_>) -> Result<Response, RpcError> {
        self.ask_within(op, CALL_TIMEOUT, quit)
    }

    /// Issue OP and wait for its answer until TIMEOUT or QUIT. Then the agent
    /// is told to drop it, and the error of a change says `MAYBE_DONE`.
    pub fn ask_within(&self, op: Request, timeout: Duration, quit: &mut Quit<'_>) -> Result<Response, RpcError> {
        self.ask_as(self.next_id(), op, timeout, quit)
    }

    /// [`Self::ask_within`], as call ID.
    pub(super) fn ask_as(&self, id: u64, op: Request, timeout: Duration, quit: &mut Quit<'_>) -> Result<Response, RpcError> {
        let changes = changes(&op);
        let answer = self.request(id, op)?;
        let start = Instant::now();
        let answer = wait(&answer, timeout, quit).map_err(|mut unanswered| {
            self.live.calls.forget(id);
            let _ = self.tx.send(Frame::Cancel { id });
            if changes {
                unanswered.message = format!("{}; {MAYBE_DONE}", unanswered.message);
            }
            unanswered
        })?;
        self.last_rtt_us.store(micros(start), Ordering::Relaxed);
        match answer {
            Response::Error(err) => Err(err),
            answer => Ok(answer),
        }
    }

    /// Send OP; its answer arrives on the receiver, which the end of the
    /// connection closes.
    pub(super) fn start(&self, op: Request) -> Result<Receiver<Response>, RpcError> {
        self.request(self.next_id(), op)
    }

    /// The id of the next call, which also names the process it starts.
    pub(super) fn next_id(&self) -> u64 {
        self.next_id.fetch_add(1, Ordering::Relaxed)
    }

    fn request(&self, id: u64, op: Request) -> Result<Receiver<Response>, RpcError> {
        let answer = self.live.calls.await_reply(id).ok_or_else(closed)?;
        self.rpcs_sent.fetch_add(1, Ordering::Relaxed);
        self.tx.send(Frame::Request { id, op }).map_err(|_| closed())?;
        Ok(answer)
    }

    pub fn fire_and_forget(&self, op: Request) -> Result<(), RpcError> {
        if !self.is_alive() {
            return Err(closed());
        }
        self.rpcs_sent.fetch_add(1, Ordering::Relaxed);
        self.tx.send(Frame::Request { id: self.next_id(), op }).map_err(|_| closed())
    }

    pub fn ping_us(&self, quit: &mut Quit<'_>) -> Result<u64, RpcError> {
        let t0 = Instant::now();
        let _ = self.ask_within(Request::Ping, Duration::from_secs(5), quit)?;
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

/// Wait for ANSWER until TIMEOUT, or until QUIT, asked every few
/// milliseconds, returns true.
pub(super) fn wait<T>(answer: &Receiver<T>, timeout: Duration, quit: &mut Quit<'_>) -> Result<T, RpcError> {
    let start = Instant::now();
    loop {
        match answer.recv_timeout(Duration::from_millis(15)) {
            Ok(answer) => return Ok(answer),
            Err(RecvTimeoutError::Disconnected) => return Err(closed()),
            Err(RecvTimeoutError::Timeout) if quit() => return Err(RpcError::new(ErrorCode::Cancelled, "quit")),
            Err(RecvTimeoutError::Timeout) if start.elapsed() >= timeout => {
                let limit = timeout.as_secs();
                return Err(RpcError::new(ErrorCode::Io, format!("no answer from the remote host within {limit} s")));
            }
            Err(RecvTimeoutError::Timeout) => {}
        }
    }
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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::client::{Exit, Launch};
    use std::process::{Command, Stdio};

    fn connect<R, W>(reader: R, writer: W, link: Link) -> Arc<RemoteConn>
    where
        R: Read + Send + 'static,
        W: Write + Send + 'static,
    {
        let ttl = Duration::from_mins(1);
        RemoteConn::from_streams("k".into(), "test".into(), reader, writer, link, ttl, Arc::new(|_| {})).expect("greeting")
    }

    fn native() -> Arc<RemoteConn> {
        let (ours, theirs) = std::os::unix::net::UnixStream::pair().expect("socket pair");
        let (reader, link) = (ours.try_clone().expect("clone"), Link::socket(&ours).expect("link"));
        thread::spawn(move || crate::server::serve_stream(theirs.try_clone().expect("clone"), theirs, 1));
        connect(reader, ours, link)
    }

    fn python() -> Arc<RemoteConn> {
        let mut agent = Command::new("python3");
        agent.args(["-u", "-c", crate::FALLBACK_PYTHON_AGENT]).stdin(Stdio::piped()).stdout(Stdio::piped());
        let mut agent = agent.spawn().expect("python3");
        let (stdin, stdout) = (agent.stdin.take().expect("stdin"), agent.stdout.take().expect("stdout"));
        connect(stdout, stdin, Link::child(agent))
    }

    /// Processes that close their input with more of it on the way leave no
    /// call without an answer behind.
    fn refused_input_is_answered(conn: &Arc<RemoteConn>) {
        // The first chunk fills the pipe, so the rest waits behind the second.
        let args = vec!["-c".into(), "sleep 0.3; exec <&-; sleep 0.3".into()];
        let bridges = [(); 3].map(|()| {
            let (args, env) = (args.clone(), Vec::new());
            let launch = Launch { program: "sh".into(), args, cwd: "/".into(), env, pty: None, separate_stderr: false };
            let bridge = conn.spawn_process(launch, &mut || false).expect("sh");
            let mut stdin = std::fs::File::from(bridge.stdin_write.try_clone().expect("clone"));
            thread::spawn(move || while stdin.write_all(&vec![b'x'; 64 * 1024]).is_ok() {});
            bridge
        });
        let soon = |what: &str, holds: &dyn Fn() -> bool| {
            let end = Instant::now() + Duration::from_secs(10);
            while !holds() {
                assert!(Instant::now() < end, "{what}");
                thread::sleep(Duration::from_millis(10));
            }
        };
        for bridge in &bridges {
            soon("the process ends", &|| bridge.process.exit() == Some(Exit::Code(0)));
        }
        let waiting = || lock(&conn.live.calls.0).as_ref().map(HashMap::len);
        soon("calls still wait for an answer", &|| waiting() == Some(0));
    }

    #[test]
    fn refused_input_is_answered_by_either_agent() {
        refused_input_is_answered(&native());
        refused_input_is_answered(&python());
    }

    /// Whatever the agent promised, a push may have been about an answer it
    /// overtook, which even its short life in the cache would outlast.
    #[test]
    fn an_answer_that_a_push_overtook_is_not_kept() {
        let conn = native();
        for (path, overtaken) in [("/a/f", false), ("/a/g", true)] {
            let ((), asked) = conn.recall(|_| ());
            if overtaken {
                lock(&conn.cache).pushed_changes(&["/a".to_owned()]);
            }
            conn.keep(asked, |cache| cache.put_stat(path, false, None, false));
            assert_eq!(lock(&conn.cache).get_stat(path, false).is_some(), !overtaken, "{path}");
        }
    }
}
