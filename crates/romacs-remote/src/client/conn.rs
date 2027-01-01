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

/// The files that OP changes.
fn changed(op: &Request) -> Vec<String> {
    use Request::{Copy, HardLink, Mkdir, Remove, Rename, SetModes, SetTimes, Symlink, WriteFile};
    match op {
        WriteFile { path, .. } | Mkdir { path, .. } | Remove { path, .. } | SetModes { path, .. }
            | SetTimes { path, .. } | Copy { to: path, .. } | Symlink { link_path: path, .. } => vec![path.clone()],
        // What is cached of TARGET holds only while it has a single name.
        HardLink { target: path, link_path: other, .. } | Rename { from: path, to: other, .. } => {
            vec![path.clone(), other.clone()]
        }
        _ => Vec::new(),
    }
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
        let cache = Arc::clone(&self.cache);
        spawn("romacs-rc-tx", move || {
            while let Ok(frame) = rx.recv() {
                match write_frame_with_hint(&mut writer, &frame, codec, compress, compress) {
                    Ok(()) => {}
                    Err(FrameError::Io(_)) => break,
                    Err(unsent) => {
                        if let Frame::Request { id, .. } = frame {
                            lock(&cache).end_change(id);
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
                    Frame::Response { id, res } => {
                        // First, so that what the caller asks next can be kept.
                        // It comes also for a call that was given up on.
                        lock(&cache).end_change(id);
                        live.calls.finish(id, res);
                    }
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
        (get(&cache), cache.changes())
    }

    /// PUT the answer to a call made at ASKED into the cache. If the agent has
    /// pushed a change since, or the client made one or still does, the answer
    /// may be older than that, and is not kept.
    pub(super) fn keep(&self, asked: u64, put: impl FnOnce(&mut RemoteCache)) {
        let mut cache = lock(&self.cache);
        if cache.is_current(asked) {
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
        let changed = changed(&op);
        if !changed.is_empty() {
            lock(&self.cache).begin_change(id, &changed);
        }
        let answer = self.request(id, op)?;
        let start = Instant::now();
        let answer = wait(&answer, timeout, quit).map_err(|mut unanswered| {
            self.live.calls.forget(id);
            let _ = self.tx.send(Frame::Cancel { id });
            if !changed.is_empty() {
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
    use crate::client::cache::CachedDir;
    use crate::client::{Exit, Launch, RemoteManager};
    use crate::server::fs as files;
    use romacs_remote_proto::frame::{MAX_FRAME_LEN, write_frame};
    use romacs_remote_proto::path::parse_remote_path;
    use std::path::Path;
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

    /// A listing read before a write, by an agent that tells of no change, is
    /// not kept after it, whatever name the write was made by.
    #[test]
    fn a_listing_that_a_change_made_here_overtook_is_not_kept() {
        let (conn, dir) = (python(), tempfile::tempdir().expect("tempdir"));
        let at = |name: &str| dir.path().join(name).to_string_lossy().into_owned();
        let (root, target, link) = (at(""), at("target"), at("link"));
        std::fs::write(&target, "old").expect("write");
        std::os::unix::fs::symlink("target", &link).expect("symlink");
        let ((), asked) = conn.recall(|_| ());
        let listing = conn.call(Request::ReadDir { path: root.clone(), with_attrs: true, watch: true });
        let Ok(Response::DirListing { entries, uid_names, gid_names, watched }) = listing else { panic!("no listing") };
        let write = Request::WriteFile { path: link.clone(), data: b"newer".to_vec(), offset: None, append: false, atomic: true, mode: None };
        conn.call(write).expect("write");
        conn.keep(asked, |cache| cache.put_dir(&root, CachedDir { entries, uid_names, gid_names, watched }));
        let cache = lock(&conn.cache);
        let kept = [true, false].map(|follow| cache.get_stat(&target, follow).flatten().map(|attr| attr.size));
        assert_eq!((kept, cache.get_dir(&root).is_some()), ([None; 2], false));
    }

    /// The agent never hears of a write too large to send, nor answers it.
    #[test]
    fn answers_are_kept_after_a_write_that_could_not_be_sent() {
        let conn = native();
        let write = Request::WriteFile { path: "/a/f".into(), data: vec![0; MAX_FRAME_LEN + 1], offset: None, append: false, atomic: true, mode: None };
        conn.call(write).expect_err("too large");
        let ((), asked) = conn.recall(|_| ());
        conn.keep(asked, |cache| cache.put_stat("/a/f", false, None, false));
        assert_eq!(lock(&conn.cache).get_stat("/a/f", false), Some(None));
    }

    /// An agent that makes a write only once it is pinged, and answers it then.
    fn late_writer() -> Arc<RemoteConn> {
        let (ours, theirs) = std::os::unix::net::UnixStream::pair().expect("socket pair");
        thread::spawn(move || {
            let (mut reader, mut writer) = (theirs.try_clone().expect("clone"), theirs);
            write_handshake(&mut writer, Codec::Postcard).expect("greeting");
            let (_, codec) = read_handshake(&mut reader).expect("greeting");
            let mut answer = |id, res| write_frame(&mut writer, &Frame::Response { id, res }, codec).expect("answer");
            answer(0, Response::Hello(native().hello.clone()));
            let (ids, mut late) = (files::IdNames::load(), None);
            while let Ok(frame) = read_frame(&mut reader, codec) {
                let Frame::Request { id, op } = frame else { continue };
                match op {
                    Request::WriteFile { path, data, .. } => late = Some((id, path, data)),
                    Request::Ping => {
                        if let Some((id, path, data)) = late.take() {
                            answer(id, files::write_file(Path::new(&path), &data, None, false, true, None).expect("write"));
                        }
                        answer(id, Response::Pong);
                    }
                    Request::ReadDir { path, .. } => {
                        answer(id, files::read_dir(Path::new(&path), true, false, &ids).expect("listing"));
                    }
                    Request::Stat { path, follow_links } => {
                        let attr = files::stat_path(Path::new(&path), follow_links).expect("stat");
                        answer(id, Response::Stat { attr, watched: false });
                    }
                    other => panic!("{other:?}"),
                }
            }
        });
        let (reader, link) = (ours.try_clone().expect("clone"), Link::socket(&ours).expect("link"));
        connect(reader, ours, link)
    }

    /// The agent may make a change long after its caller quit, and no listing
    /// from before is to outlast it. From then on answers are kept again.
    #[test]
    fn a_write_that_was_given_up_on_is_seen_once_it_is_made() {
        let dir = tempfile::tempdir().expect("tempdir");
        std::fs::write(dir.path().join("target"), "old").expect("write");
        std::os::unix::fs::symlink("target", dir.path().join("link")).expect("symlink");
        let root = parse_remote_path(&format!("/mock:late:{}", dir.path().display())).expect("remote name");
        let at = |name: &str| root.with_localname(format!("{}/{name}", root.localname));
        let (mgr, conn) = (RemoteManager::default(), late_writer());
        lock(&mgr.conns).insert(root.connection_key(), Arc::clone(&conn));
        let size = |name: &str| mgr.stat(&at(name), true, &mut || false).expect("stat").map(|attr| attr.size);
        let list = || mgr.read_dir(&root, true, &mut || false).expect("listing");

        let quit = mgr.write_file(&at("link"), b"newer".to_vec(), None, false, true, None, &mut || true);
        assert_eq!(quit.map_err(|error| error.code), Err(ErrorCode::Cancelled));
        list();
        assert_eq!(size("target"), Some(3), "it is not made yet");
        assert_eq!(conn.call(Request::Ping), Ok(Response::Pong));
        assert_eq!(["target", "link"].map(size), [Some(5); 2]);

        list();
        let sent = conn.rpcs_sent.load(Ordering::Relaxed);
        assert_eq!(size("target"), Some(5));
        assert_eq!(conn.rpcs_sent.load(Ordering::Relaxed), sent);
    }
}
