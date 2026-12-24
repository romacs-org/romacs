//! Stream socket creation and the Lisp forms returned by process select.
use super::{Channel, Fault, Leaf, Out, Slot, Value, sp};
use super::super::job_wait::Parked;
use crate::host;
use crate::prim::{Next, Step};
use crate::subprocess::Address;
use crate::worker_jobs::{JobTickets, Pool, Stop};
use std::io;
// HOST(use-host): Only the address values returned by the host's resolvers.
use std::net::{IpAddr, SocketAddr};
use std::os::fd::{AsFd, AsRawFd, OwnedFd};
use std::time::Duration;

/// What make-network-process listens on or connects to.
pub(crate) enum Target {
    /// HOST:PORT, in one Internet family (Some(true) for IPv6) or either.
    Inet { host: String, port: u16, family: Option<bool> },
    /// A local (Unix domain) socket's path.
    Local(Vec<u8>),
}

/// A listening or connected socket, or one still connecting to its peer.
pub(crate) struct Socket {
    fd: OwnedFd,
    remote: Option<Address>,
    /// The peer's other addresses in reverse order, for
    /// `Channel::connect_poll` to pop on retry; None once connected.
    connecting: Option<Vec<SocketAddr>>,
}

pub(crate) enum OpenError {
    Name(String),
    Bind(io::Error),
    Failed(io::Error),
}

/// What the C library's resolver found, on a worker while the turn that
/// asked parks: DNS can take as long as its servers' timeouts, and a peer
/// as long to answer.
pub(crate) enum Resolved {
    /// The addresses for a server or a `:nowait` client, never none.
    Peers(Vec<SocketAddr>),
    /// A client's connection, no process's yet: no other turn can see it
    /// half made, and one nobody wants any more closes. Or why any of the
    /// three got no address.
    Connected(Result<Socket, OpenError>),
    /// `network-lookup-address-info`'s NAME and its addresses, or why not.
    Hosts(String, Result<Vec<IpAddr>, String>),
    Failed,
}

impl Parked for Resolved {
    const SITE: &'static str = "resolve";
    const WAITING: &'static str = "Resolving host name";
    const HOLDS: bool = true;
    fn waits(vm: &mut crate::Vm) -> &mut JobTickets<Self> {
        &mut vm.subprocesses.resolving
    }
    fn finish(self, cx: &mut Leaf<'_>, args: &[Value]) -> Next {
        match self {
            Self::Peers(peers) => cx.network_open(args, |server, _| inet_socket(peers, server)),
            Self::Connected(socket) => cx.network_open(args, |_, _| socket),
            Self::Hosts(name, found) => Ok(cx.hosts_found(&name, found)),
            Self::Failed => Err(Fault::Error(format!("{}: the resolver failed", Self::WAITING))),
        }
    }
}

/// Listen on, or start to connect to, the first of ADDRS that takes it.
fn inet_socket(mut addrs: Vec<SocketAddr>, server: bool) -> Result<Socket, OpenError> {
    addrs.reverse();
    let mut last = OpenError::Failed(io::Error::from_raw_os_error(libc::EADDRNOTAVAIL));
    while let Some(addr) = addrs.pop() {
        let opened = if server { host::listen(addr).map(OwnedFd::from) } else { host::connect_nonblocking(addr) };
        match opened {
            Ok(fd) if server => return Ok(Socket { fd, remote: None, connecting: None }),
            Ok(fd) => return Ok(Socket { fd, remote: Some(Address::Inet(addr)), connecting: Some(addrs) }),
            Err(error) => last = OpenError::Failed(error),
        }
    }
    Err(last)
}

/// How soon a wait for a peer sees that it was given up.
const SLICE: Duration = Duration::from_millis(50);

/// Connect to the first of ADDRS that answers, until STOP gives up.
fn connect(addrs: Vec<SocketAddr>, stop: &mut dyn FnMut() -> bool) -> Result<Socket, OpenError> {
    let mut last = OpenError::Failed(io::Error::from_raw_os_error(libc::EADDRNOTAVAIL));
    for addr in addrs {
        if stop() { break; }
        match connect_one(addr, stop) {
            Ok(fd) => return Ok(Socket { fd, remote: Some(Address::Inet(addr)), connecting: None }),
            Err(error) => last = OpenError::Failed(error),
        }
    }
    Err(last)
}

fn connect_one(addr: SocketAddr, stop: &mut dyn FnMut() -> bool) -> io::Result<OwnedFd> {
    let fd = host::connect_nonblocking(addr)?;
    while sp::poll_retrying(&[(fd.as_raw_fd(), libc::POLLOUT)], Some(SLICE), || false)? == [0] {
        if stop() { return Err(io::ErrorKind::Interrupted.into()); }
    }
    match sp::socket_error(fd.as_fd()) {
        0 => Ok(fd),
        errno => Err(io::Error::from_raw_os_error(errno)),
    }
}

fn local_path(path: &[u8]) -> &std::path::Path {
    std::path::Path::new(<std::ffi::OsStr as std::os::unix::ffi::OsStrExt>::from_bytes(path))
}

/// Connect to PATH once its listener's queue has room, until STOP gives up.
fn connect_local(path: Vec<u8>, stop: &mut dyn FnMut() -> bool) -> Result<Socket, OpenError> {
    loop {
        match host::connect_local(local_path(&path), SLICE) {
            Ok(fd) => return Ok(Socket { fd, remote: Some(Address::Local(path)), connecting: None }),
            Err(e) if matches!(e.kind(), io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted) && !stop() => {}
            Err(e) => return Err(OpenError::Failed(e)),
        }
    }
}

/// Listen on PATH, or connect to it, which a local socket does at once or
/// not at all.
fn local_socket(path: &[u8], server: bool, nowait: bool) -> Result<Socket, OpenError> {
    use crate::host::LOCAL_SOCKET_PATH_MAX;
    let file = local_path(path);
    if path.len() > LOCAL_SOCKET_PATH_MAX {
        return Err(OpenError::Name(format!("Service name too long: {} ({} bytes, maximum {LOCAL_SOCKET_PATH_MAX})",
                                           file.display(), path.len())));
    }
    if server {
        let listener = host::listen_local(file).map_err(OpenError::Bind)?;
        return Ok(Socket { fd: listener.into(), remote: None, connecting: None });
    }
    let fd = host::connect_local_nonblocking(file).map_err(OpenError::Failed)?;
    Ok(Socket { fd, remote: Some(Address::Local(path.to_vec())), connecting: nowait.then(Vec::new) })
}

impl Leaf<'_> {
    /// The network half of make-network-process for a stream socket: listen
    /// on or connect to TARGET. ARGS are PROC, SERVER, NOWAIT and CONTACT.
    /// Returns (LOCAL REMOTE PORT), the addresses as `process-contact`
    /// holds them and the port a server got, or (failed . ERROR) for a
    /// :nowait connection that failed at once, ERROR the file error's data
    /// (GNU's status); signals GNU's file-error with CONTACT when it cannot
    /// connect. The turn parks while a name resolves and, without NOWAIT,
    /// while it connects, to a local socket only when its queue is full.
    pub(crate) fn process_network(&mut self, target: Target, args: [Value; 4]) -> Next {
        let connects = args[1] == Value::NIL && args[2] == Value::NIL;
        match target {
            Target::Local(path) => {
                let opened = local_socket(&path, args[1] != Value::NIL, args[2] != Value::NIL);
                if connects && matches!(&opened, Err(OpenError::Failed(e)) if e.kind() == io::ErrorKind::WouldBlock) {
                    let name = String::from_utf8_lossy(&path).into_owned();
                    let (serial, client) = self.vm.subprocesses.dial();
                    self.process_mut(args[0]).serial = serial;
                    return self.resolve(name, false, &args, move |_, stop| {
                        // Its process deleted, nobody wants the connection.
                        Resolved::Connected(connect_local(path, &mut || stop() || client.strong_count() == 0))
                    });
                }
                self.network_open(&args, |_, _| opened)
            }
            Target::Inet { host, port, family } => {
                let quick = !connects && host.parse::<IpAddr>().is_ok();
                self.resolve(host, quick, &args, move |host, stop| {
                    let found = host::resolve(host, port).and_then(|mut peers| {
                        if let Some(v6) = family { peers.retain(|a| a.is_ipv6() == v6); }
                        if peers.is_empty() { Err("Address family for hostname not supported".into()) } else { Ok(peers) }
                    });
                    match found {
                        Ok(peers) if connects => Resolved::Connected(connect(peers, stop)),
                        Ok(peers) => Resolved::Peers(peers),
                        Err(reason) => Resolved::Connected(Err(OpenError::Name(format!("{host}/{port} {reason}")))),
                    }
                })
            }
        }
    }

    /// `network-lookup-address-info` of NAME, numeric only with NUMERIC.
    pub(crate) fn lookup_hosts(&mut self, name: String, family: i32, numeric: bool) -> Next {
        self.resolve(name, numeric, &[], move |name, _| Resolved::Hosts(name.to_owned(), host::lookup_addresses(name, family, numeric)))
    }

    /// LOOKUP's answer for NAME finished with ARGS. It runs in place where
    /// it waits for no other host (QUICK), where a build's recorder has to
    /// see it, in an isolate worker, which must hold no thread, and where no
    /// thread could start.
    fn resolve(&mut self, name: String, quick: bool, args: &[Value],
               lookup: impl FnOnce(&str, &mut dyn FnMut() -> bool) -> Resolved + Send + 'static) -> Next {
        // A lookup given up holds its thread until the resolver returns, and
        // a connection holds one until its peer answers.
        static POOL: std::sync::OnceLock<Option<Pool>> = std::sync::OnceLock::new();
        let in_place = quick || self.vm.isolate_has_parent() || host::mode() != host::Mode::Off;
        let pool = if in_place { None } else { POOL.get_or_init(|| Pool::new("resolver", 8)).as_ref() };
        if pool.is_none() {
            let mut quit = None;
            let found = lookup(&name, &mut || {
                if quit.is_none() { quit = self.vm.worker_quit().or_else(|| self.job_look().err()); }
                quit.is_some()
            });
            return match quit { Some(quit) => Err(quit), None => found.finish(self, args) };
        }
        let work = move |stop: Stop<'_>| {
            #[cfg(test)]
            tests::hold(&name, stop);
            lookup(&name, &mut || stop())
        };
        self.file_job(pool, work, || Resolved::Failed, args)
    }

    fn hosts_found(&mut self, name: &str, found: Result<Vec<IpAddr>, String>) -> Step {
        match found {
            Ok(addresses) => {
                let items: Vec<Value> = addresses.into_iter().map(|a| self.ip_address(a, 0)).collect();
                Step::Done(self.list(&items))
            }
            Err(reason) => {
                let format = self.string("%s");
                let report = self.string(&format!("{name}/0 {reason}"));
                Step::Call { f: self.intern("message"), args: vec![format, report], then: crate::prim::prims::RETURN_NIL, saved: vec![] }
            }
        }
    }

    /// `process_network` with its socket from OPEN, called with SERVER and
    /// NOWAIT.
    fn network_open(&mut self, args: &[Value], open: impl FnOnce(bool, bool) -> Result<Socket, OpenError>) -> Next {
        let &[proc, server, nowait, contact] = args else { unreachable!("process_network's arguments") };
        let (server, nowait) = (server != Value::NIL, nowait != Value::NIL);
        // A turn that ran during the wait can have deleted it.
        if self.process(proc)?.get(Slot::Status) != self.intern("run") { return Err(Fault::Error("Process deleted while connecting".into())); }
        let Socket { fd, remote, connecting } = match open(server, nowait) {
            Ok(socket) => socket,
            Err(error) => return self.network_failed(error, server, nowait, contact).map(Step::Done),
        };
        let (mut channel, local) = Channel::socket(fd).map_err(|e| self.file_errno("Setting socket", &e))?;
        let filter = self.process(proc)?.get(Slot::Filter);
        channel.reading = server || (filter != Value::TRUE && !nowait);
        channel.connecting = connecting;
        self.deactivate_process(proc);
        self.attach_channel(proc, channel);
        let port = match local { Some(Address::Inet(addr)) => Value::expect_fixnum(addr.port()), _ => Value::NIL };
        let local = self.address_lisp(local);
        let remote = self.address_lisp(remote);
        Ok(Step::Done(self.list(&[local, remote, port])))
    }

    fn network_failed(&mut self, error: OpenError, server: bool, nowait: bool, contact: Value) -> Out {
        let failed = if server { "make server process failed" } else { "make client process failed" };
        match error {
            OpenError::Name(message) => Err(Fault::Error(message)),
            OpenError::Bind(e) => Err(self.file_errno("Cannot bind server socket", &e)),
            OpenError::Failed(e) => match self.file_errno_data(failed, &e, contact) {
                Fault::Signal(condition, data) if nowait => {
                    let failed = self.intern("failed");
                    let error = self.cons(condition, data);
                    Ok(self.cons(failed, error))
                }
                fault => Err(fault),
            },
        }
    }

    /// `conv_sockaddr_to_lisp`: [A B C D PORT] or [X1 ... X8 PORT].
    pub(crate) fn ip_address(&mut self, ip: IpAddr, port: u16) -> Value {
        let mut items = [Value::NIL; 9];
        let last = match ip {
            IpAddr::V4(ip) => { items[..4].copy_from_slice(&ip.octets().map(Value::expect_fixnum)); 4 }
            IpAddr::V6(ip) => { items[..8].copy_from_slice(&ip.segments().map(Value::expect_fixnum)); 8 }
        };
        items[last] = Value::expect_fixnum(port);
        self.vector(&items[..=last])
    }

    fn address_lisp(&mut self, address: Option<Address>) -> Value {
        match address {
            Some(Address::Inet(addr)) => self.ip_address(addr.ip(), addr.port()),
            Some(Address::Local(path)) => self.make_string(path, false),
            None => Value::NIL,
        }
    }

    /// (connect PROC ERRNO REMOTE LOCAL), or None during a retry.
    pub(super) fn process_connect_poll(&mut self, proc: Value) -> Option<Value> {
        let (errno, remote, local) = self.channel_mut(proc)?.connect_poll()?;
        let remote = self.address_lisp(remote);
        let local = self.address_lisp(local);
        let connect = self.intern("connect");
        Some(self.list(&[connect, proc, Value::expect_fixnum(errno), remote, local]))
    }

    /// `server_accept_connection`'s accept: nil when it would block,
    /// (error . ERRNO), or (CONNECTION HOST SERVICE REMOTE LOCAL SUFFIX),
    /// where CONNECTION is a channel handle for `romacs--process-attach`,
    /// HOST and SERVICE the peer's (t and nil for a local socket) and
    /// SUFFIX what the server's name gains for the connection's.
    pub(crate) fn process_accept(&mut self, server: Value) -> Out {
        let Some(accepted) = self.channel(server).and_then(|c| c.infd.as_ref()).map(|f| sp::accept(f.as_fd())) else { return Ok(Value::NIL) };
        let (fd, remote) = match accepted {
            Ok(accepted) => accepted,
            Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => return Ok(Value::NIL),
            Err(error) => {
                let error_symbol = self.intern("error");
                return Ok(self.cons(error_symbol, Value::expect_fixnum(error.raw_os_error().unwrap_or(0))));
            }
        };
        let (channel, local) = Channel::socket(fd).map_err(|e| self.file_errno("Setting socket", &e))?;
        let serial = self.vm.subprocesses.insert(channel);
        self.vm.subprocesses.connect_counter += 1;
        let (host, service, suffix) = match &remote {
            Some(Address::Inet(SocketAddr::V4(addr))) => {
                let host = addr.ip().to_string();
                (self.string(&host), Value::expect_fixnum(addr.port()), format!(" <{addr}>"))
            }
            Some(Address::Inet(SocketAddr::V6(addr))) => {
                // GNU prints all eight groups, even for the loopback address.
                let host = addr.ip().segments().map(|s| format!("{s:x}")).join(":");
                (self.string(&host), Value::expect_fixnum(addr.port()), format!(" <[{host}]:{}>", addr.port()))
            }
            _ => (Value::TRUE, Value::NIL, format!(" <{}>", self.vm.subprocesses.connect_counter)),
        };
        let remote = self.address_lisp(remote);
        let local = self.address_lisp(local);
        let suffix = self.string(&suffix);
        Ok(self.list(&[Value::expect_fixnum(serial.cast_signed()), host, service, remote, local, suffix]))
    }
    /// Give PROC the accepted channel CONNECTION.
    pub(crate) fn process_attach(&mut self, proc: Value, connection: i64) -> Out {
        self.process(proc)?;
        let serial = u64::try_from(connection).map_err(|_| Fault::Error("invalid connection".into()))?;
        if self.vm.subprocesses.get(serial).is_none() {
            return Err(Fault::Error("invalid connection".into()));
        }
        self.deactivate_process(proc);
        self.process_mut(proc).serial = serial;
        let filter = self.process(proc)?.get(Slot::Filter);
        self.set_process_reading(proc, filter != Value::TRUE);
        Ok(proc)
    }
}

#[cfg(test)]
mod tests {
    use super::{Stop, sp};
    use romacs_core::{Step, TurnId, Wait, Woke};
    use std::time::{Duration, Instant};

    const BOUND: Duration = Duration::from_secs(10);

    /// A test's slow resolver: a NAME that is a path is looked up once that
    /// file exists.
    pub(super) fn hold(name: &str, stop: Stop<'_>) {
        let end = Instant::now() + BOUND;
        while name.starts_with('/') && !std::path::Path::new(name).exists() && !stop() && Instant::now() < end {
            std::thread::sleep(Duration::from_millis(1));
        }
    }

    fn vm() -> crate::Vm {
        let mut vm = crate::Vm::new();
        vm.install_lisp_prelude().unwrap();
        vm.share_quit_signal(std::sync::Arc::new(crate::QuitSignal::new()));
        vm.enter_busy();
        vm
    }

    fn text(vm: &mut crate::Vm, form: &str) -> String {
        vm.eval_source(form).and_then(crate::Local::display).unwrap()
    }

    /// FORM's value or error, left in `r` by turn 1, which parks.
    fn parked(vm: &mut crate::Vm, form: &str) -> Step {
        let step = vm.run_turn(TurnId(1), &format!("(setq r (condition-case e {form} ((error quit) e)))")).unwrap();
        assert!(matches!(step, Step::Waiting(Wait::Poll { .. })), "the wait blocked the VM: {step:?}");
        assert_eq!(vm.run_turn(TurnId(2), "(setq peer (accept-process-output nil 0))").unwrap(), Step::Done, "a peer ran");
        step
    }

    fn resumed(vm: &mut crate::Vm, mut step: Step) {
        while let Step::Waiting(Wait::Poll { fds, .. }) = &step {
            let woke = sp::poll(fds, Some(BOUND)).unwrap();
            assert!(woke.iter().any(|&event| event != 0), "nothing woke the wait");
            text(vm, "(garbage-collect)");
            step = vm.resume_turn(TurnId(1), Woke::Polled(woke)).unwrap();
        }
        assert_eq!(step, Step::Done);
    }

    #[test]
    fn a_slow_name_parks_its_turn_and_keeps_its_error() {
        let dir = tempfile::TempDir::new().unwrap();
        let name = dir.path().join("name");
        let host = name.to_str().unwrap();
        let mut vm = vm();
        let form = format!("(make-network-process :name \"c\" :host {host:?} :service 9)");
        let step = parked(&mut vm, &form);
        assert_eq!(text(&mut vm, "(length (process-list))"), "1");
        std::fs::write(&name, "").unwrap();
        resumed(&mut vm, step);
        assert_eq!(text(&mut vm, "(list r (process-list))"),
                   format!("((error \"{host}/9 {}\") nil)", if cfg!(target_os = "macos") { "nodename nor servname provided, or not known" } else { "Name or service not known" }));
        assert!(vm.subprocesses.resolving.is_empty(), "no residual ticket");
    }

    #[test]
    fn a_slow_name_quits_and_a_process_deleted_meanwhile_does_not_connect() {
        let dir = tempfile::TempDir::new().unwrap();
        let name = dir.path().join("name");
        let host = name.to_str().unwrap();
        let mut vm = vm();
        parked(&mut vm, &format!("(network-lookup-address-info {host:?})"));
        assert_eq!(vm.resume_turn(TurnId(1), Woke::Quit).unwrap(), Step::Done);
        assert_eq!(text(&mut vm, "r"), "(quit)");
        let step = parked(&mut vm, &format!("(make-network-process :name \"c\" :host {host:?} :service 9)"));
        text(&mut vm, "(delete-process \"c\")");
        std::fs::write(&name, "").unwrap();
        resumed(&mut vm, step);
        assert_eq!(text(&mut vm, "(list r (process-list))"), r#"((error "Process deleted while connecting") nil)"#);
        assert!(vm.subprocesses.resolving.is_empty() && vm.subprocesses.is_empty());
    }

    /// A listener whose accept queue is full, so a connect to it stays in
    /// progress until one of the queued connections is accepted.
    #[cfg(target_os = "linux")]
    fn saturated() -> (std::net::TcpListener, Vec<std::os::fd::OwnedFd>, u16) {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        rustix::net::listen(&listener, 0).unwrap();
        let addr = listener.local_addr().unwrap();
        let mut queued = Vec::new();
        loop {
            use std::os::fd::AsRawFd;
            let fd = crate::host::connect_nonblocking(addr).unwrap();
            let ready = sp::poll(&[(fd.as_raw_fd(), libc::POLLOUT)], Some(Duration::from_millis(300))).unwrap();
            queued.push(fd);
            if ready == [0] { return (listener, queued, addr.port()); }
            assert!(queued.len() < 64, "the accept queue never filled");
        }
    }

    /// LISTENER answers: its queue leaves room for the client's retry.
    #[cfg(target_os = "linux")]
    fn answer(listener: &std::net::TcpListener, queued: Vec<std::os::fd::OwnedFd>) {
        drop(queued);
        listener.set_nonblocking(true).unwrap();
        while listener.accept().is_ok() {}
    }

    #[cfg(target_os = "linux")]
    fn client(port: u16) -> String {
        format!("(process-contact (make-network-process :name \"c\" :host \"127.0.0.1\" :service {port} :noquery t) :remote)")
    }

    // Linux's: macOS's accept queue never fills, so the connect never waits.
    #[cfg(target_os = "linux")]
    #[test]
    fn a_slow_connect_parks_its_turn_until_the_peer_answers_or_a_quit() {
        let (listener, queued, port) = saturated();
        let mut vm = vm();
        parked(&mut vm, &client(port));
        assert_eq!(vm.resume_turn(TurnId(1), Woke::Quit).unwrap(), Step::Done);
        assert_eq!(text(&mut vm, "(list r (process-list))"), "((quit) nil)");
        let step = parked(&mut vm, &client(port));
        answer(&listener, queued);
        resumed(&mut vm, step);
        assert_eq!(text(&mut vm, "(list r (process-status \"c\"))"), format!("([127 0 0 1 {port}] open)"));
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn a_peer_waiting_for_the_process_leaves_its_connection_to_the_creator() {
        let (listener, queued, port) = saturated();
        let mut vm = vm();
        let step = parked(&mut vm, &client(port));
        let wait = "(setq peer (condition-case nil (accept-process-output (get-process \"c\") 60) (quit 'quit)))";
        let peer = vm.run_turn(TurnId(2), wait).unwrap();
        let (Step::Waiting(Wait::Poll { fds, .. }), Step::Waiting(Wait::Poll { fds: peers, .. })) = (&step, &peer) else {
            panic!("a wait blocked the VM: {step:?} {peer:?}")
        };
        answer(&listener, queued);
        assert_ne!(sp::poll(fds, Some(BOUND)).unwrap(), [0], "the connect never ended");
        // The peer goes first, with whatever the connection's end woke of it.
        let woke = sp::poll_now(peers).unwrap();
        assert!(matches!(vm.resume_turn(TurnId(2), Woke::Polled(woke)).unwrap(), Step::Waiting(Wait::Poll { .. })));
        resumed(&mut vm, step);
        assert_eq!(text(&mut vm, "(list r (process-status \"c\"))"), format!("([127 0 0 1 {port}] open)"));
        assert_eq!(vm.resume_turn(TurnId(2), Woke::Quit).unwrap(), Step::Done);
        assert_eq!(text(&mut vm, "peer"), "quit");
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn a_connect_outlives_its_deleted_process_apart_from_a_new_listener() {
        let (listener, queued, port) = saturated();
        let mut vm = vm();
        let step = parked(&mut vm, &client(port));
        text(&mut vm, "(delete-process \"c\")");
        text(&mut vm, "(make-network-process :name \"s\" :server t :host \"127.0.0.1\" :service t :noquery t)");
        answer(&listener, queued);
        resumed(&mut vm, step);
        assert_eq!(text(&mut vm, "(list r (mapcar #'process-name (process-list)) (process-status \"s\"))"),
                   r#"((error "Process deleted while connecting") ("s") listen)"#);
    }

    /// A local listener at PATH whose queue is full, and what fills it.
    #[cfg(target_os = "linux")]
    fn saturated_local(path: &std::path::Path) -> (std::os::unix::net::UnixListener, Vec<std::os::fd::OwnedFd>) {
        let listener = std::os::unix::net::UnixListener::bind(path).unwrap();
        rustix::net::listen(&listener, 0).unwrap();
        let mut queued = Vec::new();
        loop {
            match crate::host::connect_local_nonblocking(path) {
                Ok(fd) => queued.push(fd),
                Err(error) => { assert_eq!(error.kind(), std::io::ErrorKind::WouldBlock); return (listener, queued); }
            }
            assert!(queued.len() < 64, "the accept queue never filled");
        }
    }

    // Linux's: macOS refuses a connection its listener has no room for.
    #[cfg(target_os = "linux")]
    #[test]
    fn a_full_local_listener_parks_its_client_until_it_has_room_or_a_quit() {
        let dir = tempfile::TempDir::new().unwrap();
        let path = dir.path().join("s");
        let (listener, _queued) = saturated_local(&path);
        let mut vm = vm();
        let client = format!("(process-status (make-network-process :name \"c\" :family 'local :service {path:?} :noquery t))");
        parked(&mut vm, &client);
        assert_eq!(vm.resume_turn(TurnId(1), Woke::Quit).unwrap(), Step::Done);
        assert_eq!(text(&mut vm, "(list r (process-list))"), "((quit) nil)");
        let step = parked(&mut vm, &client);
        // It serves whoever comes, the client that quit perhaps still leaving.
        listener.set_nonblocking(true).unwrap();
        let (serving, over) = std::sync::mpsc::channel::<()>();
        let server = std::thread::spawn(move || {
            while over.recv_timeout(Duration::from_millis(1)) == Err(std::sync::mpsc::RecvTimeoutError::Timeout) {
                let _ = listener.accept();
            }
        });
        resumed(&mut vm, step);
        drop(serving);
        server.join().unwrap();
        assert_eq!(text(&mut vm, "r"), "open");
        assert!(vm.subprocesses.resolving.is_empty(), "no residual ticket");
    }

    // Linux's, as above.
    #[cfg(target_os = "linux")]
    #[test]
    fn deleting_a_client_of_a_full_local_listener_ends_its_job() {
        let dir = tempfile::TempDir::new().unwrap();
        let path = dir.path().join("s");
        let _full = saturated_local(&path);
        let mut vm = vm();
        let step = parked(&mut vm, &format!("(make-network-process :name \"c\" :family 'local :service {path:?} :noquery t)"));
        text(&mut vm, "(delete-process \"c\")");
        resumed(&mut vm, step);
        assert_eq!(text(&mut vm, "(list r (process-list))"), r#"((error "Process deleted while connecting") nil)"#);
        assert!(vm.subprocesses.resolving.is_empty() && vm.subprocesses.is_empty());
    }

    /// A local listener with room is reached at once, with no worker's job.
    #[test]
    fn a_local_connect_with_room_waits_for_nothing() {
        let dir = tempfile::TempDir::new().unwrap();
        let path = dir.path().join("s");
        let _listener = std::os::unix::net::UnixListener::bind(&path).unwrap();
        let mut vm = vm();
        let client = format!("(setq r (process-status (make-network-process :name \"c\" :family 'local :service {path:?} :noquery t)))");
        assert_eq!(vm.run_turn(TurnId(1), &client).unwrap(), Step::Done);
        assert_eq!(text(&mut vm, "r"), "open");
        assert!(vm.owner_turns.held.is_zero(), "the turn held for a job");
    }

    #[test]
    fn four_slow_hosts_leave_threads_for_another() {
        let dir = tempfile::TempDir::new().unwrap();
        let slow = dir.path().join("never");
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let mut vm = vm();
        for id in 2..6 {
            let step = vm.run_turn(TurnId(id), &format!("(network-lookup-address-info {:?})", slow.to_str().unwrap())).unwrap();
            assert!(matches!(step, Step::Waiting(Wait::Poll { .. })));
        }
        let began = Instant::now();
        let step = vm.run_turn(TurnId(1), &format!("(setq r (process-status (make-network-process :name \"c\" :host \"127.0.0.1\" :service {port})))")).unwrap();
        resumed(&mut vm, step);
        assert!(began.elapsed() < BOUND / 2, "it waited for a slow host's thread");
        assert_eq!(text(&mut vm, "r"), "open");
    }

    // Linux alone counts threads in the process limit. macOS counts processes,
    // and refuses to raise the limit again.
    #[cfg(target_os = "linux")]
    #[test]
    fn a_client_connects_in_place_when_no_thread_can_start() {
        use rustix::process::{Resource, geteuid, getrlimit, setrlimit};
        if !crate::alone_tests::in_child() { return; }
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let mut vm = vm();
        let usual = getrlimit(Resource::Nproc);
        let mut none = usual;
        none.current = Some(0);
        let form = format!("(setq r (process-status (make-network-process :name \"c\" :host \"127.0.0.1\" :service {port})))");
        setrlimit(Resource::Nproc, none).unwrap();
        let bound = super::Pool::new("probe", 1).is_none();
        let step = vm.run_turn(TurnId(1), &form);
        // The collector needs its own threads as the VM ends.
        setrlimit(Resource::Nproc, usual).unwrap();
        assert!(bound || geteuid().is_root(), "the limit binds all but root");
        assert_eq!(step.unwrap(), Step::Done);
        assert_eq!(text(&mut vm, "r"), "open");
    }
}
