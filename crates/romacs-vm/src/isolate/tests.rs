//! Frames over a real worker socket.
use super::peer::{FLAG_REGION, FLAG_SEALED, HELLO_LIMIT, PACKET, Received, WIRE, Wire, wire};
use super::peer::Report;
use super::*;
use crate::frozen::INLINE_LIMIT;
use std::sync::Arc;

fn packet(kind: Kind, generation: u64, flags: u8, body: &[u8]) -> Vec<u8> {
    let mut packet = vec![kind as u8];
    packet.extend_from_slice(&generation.to_le_bytes());
    packet.push(flags);
    packet.extend_from_slice(body);
    packet
}

fn assert_refused(peer: &mut Peer, sender: &OwnedFd, packet: &[u8], fd: Option<BorrowedFd<'_>>, reason: &str) {
    crate::host::send_packet(sender.as_fd(), packet, fd, || Ok(false)).unwrap();
    let error = peer.receive(&mut |_| panic!("unexpected process report"))
        .err().unwrap_or_else(|| panic!("accepted {reason}"));
    assert_eq!(error.kind(), std::io::ErrorKind::InvalidData);
    assert!(error.to_string().contains(reason), "{error}");
    assert!(peer.inbox.is_empty());
}

#[test]
fn malformed_reports_fail_at_the_first_invalid_field() {
    let (receiver, sender) = crate::host::socketpair().unwrap();
    let mut peer = Peer::new(receiver);
    for (bytes, reason) in [
        (vec![0xff; 9], "short isolate frame"),
        (packet(Kind::Died, u64::MAX, 0, &[]), "unknown isolate frame"),
        (packet(Kind::Fork, u64::MAX, 0, &[]), "generation"),
        (packet(Kind::Fork, 1, 0, &[]), "fork frame without a socket"),
        (packet(Kind::Reaped, 0, 0, &[0; 7]), "short report frame"),
    ] {
        assert_refused(&mut peer, &sender, &bytes, None, reason);
    }
}

#[test]
fn wire_generations_must_fit_a_nonnegative_fixnum() {
    let (receiver, sender) = crate::host::socketpair().unwrap();
    let mut vm = Vm::new();
    vm.isolates.parent = Some(Peer::new(receiver));
    let frozen = vm.encode_frozen(Value::TRUE).unwrap_or_else(|_| panic!("t must freeze"));
    let max = Value::MAX_FIXNUM as u64;
    for (kind, body) in [(Kind::Text, b"payload".as_slice()), (Kind::Message, frozen.as_slice())] {
        let peer = vm.isolates.parent.as_mut().unwrap();
        for generation in [max + 1, u64::MAX] {
            assert_refused(peer, &sender, &packet(kind, generation, 0, body), None, "generation");
        }
        crate::host::send_packet(sender.as_fd(), &packet(kind, max, 0, body), None, || Ok(false)).unwrap();
        assert!(matches!(peer.receive(&mut |_| unreachable!()).unwrap(), Received::Frame(_)));
        let value = vm.isolate_take(0).unwrap();
        let [tag, generation, _] = vm.list_values(value).unwrap().try_into().unwrap();
        assert_eq!(tag, vm.intern(kind.name()));
        assert_eq!(generation.integer_value(), Some(Value::MAX_FIXNUM));
    }
}

#[test]
fn text_packets_must_fit_their_limit_and_carry_no_stray_flags_or_descriptor() {
    let (receiver, sender) = crate::host::socketpair().unwrap();
    let mut peer = Peer::new(receiver);
    // Darwin's datagrams cannot carry these whole: no peer can send them there.
    #[cfg(target_os = "linux")]
    {
        let extra_byte = vec![b'x'; INLINE_LIMIT + 1];
        let truncated = vec![b'x'; PACKET];
        assert_refused(&mut peer, &sender, &packet(Kind::Text, 0, 0, &extra_byte), None, "inline limit");
        assert_refused(&mut peer, &sender, &packet(Kind::Text, 0, 0, &truncated), None, "larger than its buffer");
    }
    let over = crate::host::packet_region(&[b'x'; INLINE_LIMIT + 1]).unwrap();
    let over_len = ((INLINE_LIMIT + 1) as u64).to_le_bytes();
    for (body, flags, fd, reason) in [
        (b"text".as_slice(), FLAG_SEALED, None, "must be inline or a region"),
        (b"text", FLAG_SEALED | FLAG_REGION, None, "flags"),
        (b"text", 0, Some(sender.as_fd()), "must be inline or a region"),
        (&over_len, FLAG_REGION, Some(over.as_fd()), "exceeds its kind's limit"),
        (&over_len, FLAG_REGION, None, "without one descriptor"),
    ] {
        assert_refused(&mut peer, &sender, &packet(Kind::Text, 0, flags, body), fd, reason);
    }
}

/// What PAYLOAD of KIND arrives as at another peer, sent by a peer
/// dropped, with its socket, before the frame is read.
fn crossed(kind: Kind, payload: &Payload) -> Payload {
    let (receiver, sender) = crate::host::socketpair().unwrap();
    let mut peer = Peer::new(receiver);
    Peer::new(sender).send(kind, 3, payload, Delivery::Now).unwrap();
    assert!(matches!(peer.receive(&mut |_| unreachable!()).unwrap(), Received::Frame(_)));
    let frame = peer.inbox.pop_front().unwrap();
    assert_eq!((frame.kind, frame.generation), (kind, 3));
    frame.payload
}

fn crossed_text(kind: Kind, text: &str) {
    match crossed(kind, &Payload::Text(text.to_owned())) {
        Payload::Text(got) => assert_eq!(got, text),
        _ => panic!("{} frame of {} bytes did not arrive as text", kind.name(), text.len()),
    }
}

fn crossed_frozen(bytes: &[u8]) -> Arc<Vec<u8>> {
    match crossed(Kind::Message, &Payload::Frozen(Backing::Inline(Arc::new(bytes.to_vec())))) {
        Payload::Frozen(Backing::Inline(got)) => got,
        _ => panic!("a frozen frame of {} bytes did not arrive as private bytes", bytes.len()),
    }
}

#[test]
fn one_packet_up_to_the_budget_and_a_region_past_it() {
    let at = |len| Payload::Text("x".repeat(len));
    for budget in [1024, PACKET] {
        let fits = at(budget - 10);
        let over = at(budget - 9);
        assert!(matches!(wire(Kind::Hello, &fits, budget).unwrap(), Wire::Packet { flags: 0, fd: None, body } if body.len() == budget - 10));
        assert!(matches!(wire(Kind::Hello, &over, budget).unwrap(), Wire::Region(body) if body.len() == budget - 9));
        let frozen = Payload::Frozen(Backing::Inline(Arc::new(vec![0; budget - 9])));
        assert!(matches!(wire(Kind::Message, &frozen, budget).unwrap(), Wire::Region(_)));
    }
    let sealed = Payload::Frozen(Backing::Sealed(Arc::new(std::fs::File::open("/dev/null").unwrap())));
    assert!(matches!(wire(Kind::Result, &sealed, 0).unwrap(), Wire::Packet { flags: FLAG_SEALED, fd: Some(_), .. }));
    assert!(matches!(wire(Kind::Text, &at(INLINE_LIMIT + 1), WIRE), Err(e) if e.kind() == std::io::ErrorKind::InvalidInput));
    assert!(matches!(wire(Kind::Hello, &at(HELLO_LIMIT + 1), WIRE), Err(e) if e.kind() == std::io::ErrorKind::InvalidInput));
    let huge = Payload::Frozen(Backing::Inline(Arc::new(vec![0; (64 << 20) + 1])));
    assert!(matches!(wire(Kind::Job, &huge, WIRE).unwrap(), Wire::Region(body) if body.len() == (64 << 20) + 1));
}

#[test]
fn text_hello_and_frozen_frames_cross_at_every_size() {
    for len in [0, WIRE.min(INLINE_LIMIT) - 10, WIRE.min(INLINE_LIMIT) - 9, INLINE_LIMIT] {
        crossed_text(Kind::Text, &"t".repeat(len));
    }
    for len in [WIRE - 9, PACKET, HELLO_LIMIT] {
        crossed_text(Kind::Hello, &"h".repeat(len));
    }
    for len in [1, WIRE - 10, WIRE - 9, INLINE_LIMIT, 131_073] {
        let bytes: Vec<u8> = (0..251).cycle().take(len).collect();
        assert_eq!(*crossed_frozen(&bytes), bytes);
    }
}

/// A region frame's bytes are private once read: forwarded after its
/// sender and its region are gone, they arrive whole.
#[test]
fn a_frozen_region_forwards_after_its_sender_is_gone() {
    let bytes: Vec<u8> = (0..100_000_u32).map(|i| (i % 253) as u8).collect();
    let first = crossed_frozen(&bytes);
    assert_eq!(*crossed_frozen(&first), bytes);
}

#[test]
fn malformed_region_frames_are_refused_or_unreadable() {
    let (receiver, sender) = crate::host::socketpair().unwrap();
    let mut peer = Peer::new(receiver);
    let region = crate::host::packet_region(&[7; 64]).unwrap();
    let past_end = 1_000_000_u64.to_le_bytes();
    let unsealed = std::fs::File::open("/dev/null").unwrap();
    for (kind, flags, body, fd, reason) in [
        (Kind::Message, FLAG_SEALED | FLAG_REGION, [0; 8], None, "flags"),
        (Kind::Message, 4, [0; 8], None, "flags"),
        (Kind::Bye, FLAG_REGION, [0; 8], Some(region.as_fd()), "without a payload"),
        (Kind::Hello, FLAG_SEALED, [0; 8], None, "must be inline or a region"),
        (Kind::Hello, FLAG_REGION, ((HELLO_LIMIT + 1) as u64).to_le_bytes(), Some(region.as_fd()), "exceeds its kind's limit"),
        (Kind::Text, FLAG_REGION, 64_u64.to_le_bytes(), Some(unsealed.as_fd()), "unreadable"),
    ] {
        assert_refused(&mut peer, &sender, &packet(kind, 0, flags, &body), fd, reason);
    }
    for (body, fd, reason) in [
        (past_end.as_slice(), Some(region.as_fd()), "unreadable"),
        (&u64::MAX.to_le_bytes(), Some(region.as_fd()), "unreadable"),
        (&past_end, None, "without one descriptor"),
        (&past_end[..4], Some(region.as_fd()), "without its length"),
        (&64_u64.to_le_bytes(), Some(unsealed.as_fd()), "unreadable"),
    ] {
        crate::host::send_packet(sender.as_fd(), &packet(Kind::Result, 5, FLAG_REGION, body), fd, || Ok(false)).unwrap();
        assert!(matches!(peer.receive(&mut |_| unreachable!()).unwrap(), Received::Frame(_)));
        let frame = peer.inbox.pop_front().unwrap();
        assert!(matches!(frame.payload, Payload::Unreadable(got) if got.contains(reason)), "{reason}");
    }
}

/// A region the peer can still write is never sealed data, whatever
/// the frame's flags claim.
#[test]
fn a_region_sent_as_sealed_is_refused_at_its_read() {
    let (receiver, sender) = crate::host::socketpair().unwrap();
    let mut peer = Peer::new(receiver);
    let region = crate::host::packet_region(&[7; 64]).unwrap();
    crate::host::send_packet(sender.as_fd(), &packet(Kind::Message, 1, FLAG_SEALED, &[]), Some(region.as_fd()), || Ok(false)).unwrap();
    peer.receive(&mut |_| unreachable!()).unwrap();
    let Payload::Frozen(Backing::Sealed(file)) = peer.inbox.pop_front().unwrap().payload else { panic!("not a sealed frame") };
    let error = crate::host::read_sealed(&file).unwrap_err();
    assert_eq!(error.kind(), std::io::ErrorKind::PermissionDenied);
}

#[test]
fn a_worker_text_reply_waits_for_socket_space() {
    use std::sync::mpsc::{RecvTimeoutError, channel};
    use std::time::Duration;

    let (worker, parent) = crate::host::socketpair().unwrap();
    rustix::net::sockopt::set_socket_send_buffer_size(&worker, INLINE_LIMIT * 2).unwrap();
    // Fill the worker's socket with equally sized packets before it starts the reply.
    let peer = Peer::new(worker);
    let filler = Payload::Text("x".repeat(INLINE_LIMIT));
    let mut queued = 0;
    loop {
        match peer.send(Kind::Text, 0, &filler, Delivery::Now) {
            Ok(()) => queued += 1,
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => break,
            Err(e) => panic!("filling worker socket: {e}"),
        }
    }
    assert!(queued > 0);
    let (started, sending) = channel();
    let (done, result) = channel();
    let worker = std::thread::spawn(move || {
        let mut vm = Vm::new();
        vm.isolates.parent = Some(peer);
        let value = vm.make_lisp_string(vec![b'y'; INLINE_LIMIT], true);
        started.send(()).unwrap();
        done.send(vm.isolate_post(0, Kind::Text, 17, value).is_ok()).unwrap();
    });
    sending.recv_timeout(Duration::from_secs(5)).unwrap();
    let was_waiting = result.recv_timeout(Duration::from_millis(100));
    for _ in 0..queued {
        crate::host::recv_packet(parent.as_fd(), PACKET).unwrap().unwrap();
    }
    let sent = result.recv_timeout(Duration::from_secs(5));
    let mut parent = Peer::new(parent);
    let reply = parent.receive(&mut |_| unreachable!());
    let frame = parent.inbox.pop_front();
    drop(parent);
    worker.join().unwrap();
    assert_eq!(was_waiting, Err(RecvTimeoutError::Timeout));
    assert_eq!(sent, Ok(true));
    assert!(matches!(reply.unwrap(), Received::Frame(_)));
    let frame = frame.unwrap();
    assert_eq!((frame.kind, frame.generation), (Kind::Text, 17));
    assert!(matches!(frame.payload, Payload::Text(text) if text == "y".repeat(INLINE_LIMIT)));
}

/// A peer that dies with a frame of ours unread: the reset comes first,
/// and its last frame and report still come through, then the close.
#[cfg(target_os = "linux")]
#[test]
fn a_peer_dead_with_our_frame_unread_still_delivers_its_last_frames() {
    let (ours, theirs) = crate::host::socketpair().unwrap();
    let mut peer = Peer::new(ours);
    peer.send(Kind::Interrupt, 7, &Payload::None, Delivery::Now).unwrap();
    crate::host::send_packet(theirs.as_fd(), &packet(Kind::Memory, 0, 0, &[]), None, || Ok(false)).unwrap();
    crate::host::send_packet(theirs.as_fd(), &packet(Kind::Child, 0, 0, &42_i32.to_le_bytes()), None, || Ok(false)).unwrap();
    drop(theirs);
    let mut reported = Vec::new();
    let mut report = |report| if let Report::Child(pid, _) = report { reported.push(pid) };
    assert!(matches!(peer.receive(&mut report).unwrap(), Received::Frame(_)), "its memory frame");
    assert!(matches!(peer.receive(&mut report).unwrap(), Received::Frame(_)), "its report");
    assert!(matches!(peer.receive(&mut report).unwrap(), Received::Closed), "then the close");
    assert_eq!(peer.inbox.iter().map(|frame| frame.kind).collect::<Vec<_>>(), [Kind::Memory]);
    assert_eq!(reported, [42]);
    assert!(peer.closed);
}

#[test]
fn disconnected_datagram_is_a_dead_peer() {
    let error = std::io::Error::from_raw_os_error(libc::EDESTADDRREQ);
    assert!(matches!(peer::send_error(&error), FreezeError::PeerGone));
}

/// A live image handed at spawn is the first packet on the worker's socket,
/// taken without waiting; nothing queued is a world boot; a first packet
/// that is no image of the generation asked for is an error, never skipped.
#[test]
fn a_handed_live_image_is_taken_whole_or_refused() {
    use std::io::{Read, Seek, Write};
    let mut image = tempfile::tempfile().unwrap();
    image.write_all(b"image bytes").unwrap();
    let (ours, theirs) = crate::host::socketpair().unwrap();
    hand_live_image(ours.as_fd(), 7, image.as_fd()).unwrap();
    let mut handed = take_live_image(theirs.as_fd(), 7).unwrap().expect("the queued image");
    let mut bytes = Vec::new();
    handed.rewind().unwrap();
    handed.read_to_end(&mut bytes).unwrap();
    assert_eq!(bytes, b"image bytes");
    assert!(take_live_image(theirs.as_fd(), 7).unwrap().is_none(), "nothing more is queued");

    let refused = |packet: &[u8], fd: Option<BorrowedFd<'_>>| {
        let (ours, theirs) = crate::host::socketpair().unwrap();
        crate::host::send_packet(ours.as_fd(), packet, fd, || Ok(false)).unwrap();
        take_live_image(theirs.as_fd(), 7).unwrap_err()
    };
    assert!(refused(b"romacs-live-image\n6", Some(image.as_fd())).contains("generation 7"), "a stale generation");
    assert!(refused(b"romacs-live-image\n7", None).contains("generation 7"), "no descriptor");
    assert!(refused(&packet(Kind::Job, 1, 0, b"x"), None).contains("generation 7"), "a frame of the spawner's");
    assert!(refused(&[b'x'; 64], None).contains("larger"), "a packet past the bound");
}

/// A pool with one worker: a child that sleeps, WATCHED or known by its pid
/// alone, whose own end of the socket is closed.
fn sleeping_worker(watched: bool) -> (Isolates, u64, std::process::Child) {
    let child = std::process::Command::new("sleep").arg("30").spawn().unwrap();
    let pid = child.id().cast_signed();
    let watch = watched.then(|| crate::host::pidfd_open(pid).unwrap());
    let (ours, _) = crate::host::socketpair().unwrap();
    let mut pool = Isolates::default();
    let id = pool.add_worker(ours, pid, watch, None);
    (pool, id, child)
}

/// The watch is a pidfd on Linux and a kqueue on macOS, which no signal
/// goes through: either way, and without one, the signal arrives.
#[test]
fn a_worker_is_signalled_with_its_watch_or_without() {
    use std::os::unix::process::ExitStatusExt;
    for watched in [true, false] {
        let (mut pool, id, mut child) = sleeping_worker(watched);
        pool.signal(id, libc::SIGTERM).unwrap();
        assert_eq!(child.wait().unwrap().signal(), Some(libc::SIGTERM), "watched: {watched}");
    }
}

/// On Linux the pidfd alone names a watched worker: beside a number no
/// process has (past the kernel's highest, 2^22), the signal still arrives.
#[cfg(target_os = "linux")]
#[test]
fn a_watched_worker_is_signalled_through_its_pidfd_and_never_its_number() {
    use std::os::unix::process::ExitStatusExt;
    let (mut pool, id, mut child) = sleeping_worker(true);
    pool.workers.get_mut(&id).unwrap().pid = i32::MAX;
    let sent = pool.signal(id, libc::SIGTERM);
    if sent.is_err() { child.kill().unwrap(); }
    let ended = child.wait().unwrap();
    assert_eq!(sent, Ok(()));
    assert_eq!(ended.signal(), Some(libc::SIGTERM));
}

/// Once its death is published, a wait polls nothing of the worker's,
/// whether or not its socket reads its end.
#[test]
fn a_dead_worker_is_published_once_and_polled_no_more() {
    let (mut pool, id, mut child) = sleeping_worker(true);
    pool.signal(id, libc::SIGKILL).unwrap();
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
    while pool.reap(id).unwrap().is_none() {
        assert!(std::time::Instant::now() < deadline, "the killed worker was not reaped");
        std::thread::sleep(std::time::Duration::from_millis(5));
    }
    assert_eq!(pool.reap(id).unwrap(), Some(Exit::Status(libc::SIGKILL)));
    assert_eq!(pool.inbox_len(id), 1);
    assert!(pool.fds(None).is_empty());
    assert!(child.wait().is_err(), "the pool reaped it");
}

/// A peer that sends as fast as it is read ends no drain: what its socket
/// held at the start is read, and one packet more, the rest at the next.
#[test]
fn a_drain_ends_while_its_peer_keeps_sending() {
    let (ours, theirs) = crate::host::socketpair().unwrap();
    let mut peer = Peer::new(ours);
    let (next, read) = (std::cell::Cell::new(0_i32), std::cell::Cell::new(0_i32));
    let send = || {
        crate::host::send_packet(theirs.as_fd(), &packet(Kind::Retire, 0, 0, &next.get().to_le_bytes()), None, || Ok(false)).unwrap();
        next.set(next.get() + 1);
    };
    for _ in 0..3 { send(); }
    let mut refilling = |report| {
        assert!(matches!(report, Report::Retire(pid) if pid == read.get()), "in order");
        read.set(read.get() + 1);
        if next.get() < 1000 { send(); }
    };
    let first = peer.drain(&mut refilling).unwrap();
    // Darwin counts more than the packets' own bytes.
    assert!(if cfg!(target_os = "macos") { (4..100).contains(&first) } else { first == 4 }, "{first} packets");
    peer.drain(&mut refilling).unwrap();
    assert!(read.get() > i32::try_from(first).unwrap());
}

/// A death is published after all that came before it, however much: the
/// child's own frames, and its zygote's report of how it ended.
#[cfg(target_os = "linux")]
#[test]
fn a_childs_death_follows_a_long_queue_of_its_zygotes_and_its_own() {
    let (mut pool, id, mut child) = sleeping_worker(true);
    let (ours, zygote) = crate::host::socketpair().unwrap();
    let parent = pool.add_worker(ours, 0, None, None);
    let (ours, own) = crate::host::socketpair().unwrap();
    let worker = pool.workers.get_mut(&id).unwrap();
    (worker.zygote, worker.peer) = (Some(parent), Peer::new(ours));
    let send = |socket: &OwnedFd, packet: &[u8]| crate::host::send_packet(socket.as_fd(), packet, None, || Ok(false)).unwrap();
    for n in 0..200 {
        send(&zygote, &packet(Kind::Retire, 0, 0, &i32::MAX.to_le_bytes()));
        send(&own, &packet(Kind::Text, n, 0, b"x"));
    }
    child.kill().unwrap();
    child.wait().unwrap();
    let report = [child.id().cast_signed().to_le_bytes(), libc::SIGKILL.to_le_bytes()];
    send(&zygote, &packet(Kind::Reaped, 0, 0, report.as_flattened()));
    let fds = pool.fds(None);
    let events = crate::subprocess::poll_now(&fds).unwrap();
    let ready: Vec<_> = fds.iter().zip(events).filter(|(_, events)| *events != 0).map(|((fd, _), _)| *fd).collect();
    assert!(pool.read_ready(&ready).unwrap());
    let mut inbox = std::mem::take(&mut pool.workers.get_mut(&id).unwrap().peer.inbox);
    let death = inbox.pop_back().unwrap();
    assert!(death.kind == Kind::Died && matches!(death.payload, Payload::Status(libc::SIGKILL)));
    assert!(inbox.iter().map(|frame| frame.generation).eq(0..200));
}

/// The part a process of `a_worker_ends_with_its_spawner` plays.
const ROLE: &str = "ROMACS_TEST_PARENT_END";

/// `a_worker_ends_with_its_spawner` run again in a process of its own, as ROLE.
fn playing(role: &str) -> std::process::Command {
    let mut command = std::process::Command::new(std::env::current_exe().unwrap());
    command.args(["--exact", "isolate::tests::a_worker_ends_with_its_spawner", "--nocapture", "--test-threads=1"]).env(ROLE, role);
    command
}

/// Start the worker, and exit with it running once stdin ends. One that
/// ends first ends this process too, so its silence is heard. This thread
/// starts it: Linux's death signal follows the thread.
fn play_spawner() -> ! {
    use std::io::Read;
    let mut worker = playing("worker").stdin(std::process::Stdio::null()).spawn().unwrap();
    std::thread::spawn(move || {
        let _ = worker.wait();
        std::process::exit(1);
    });
    std::io::stdin().read_to_end(&mut Vec::new()).unwrap();
    std::process::exit(0);
}

/// Take the control socket from standard input, with what waits on it, say
/// when bound to the parent, then whether its end came as a termination.
fn play_worker() -> ! {
    assert!(!crate::host::end_with_parent(crate::host::pid().cast_signed()).unwrap(), "no process is its own parent");
    let (spawner, socket) = crate::host::socketpair().unwrap();
    let image = std::fs::File::open("/dev/null").unwrap();
    hand_live_image(spawner.as_fd(), 4, image.as_fd()).unwrap();
    rustix::stdio::dup2_stdin(&socket).unwrap();
    drop(socket);
    let socket = worker_socket(Some(crate::host::parent_pid())).unwrap();
    let stdin = rustix::fs::fstat(std::io::stdin()).unwrap();
    assert_eq!(rustix::fs::FileType::from_raw_mode(stdin.st_mode), rustix::fs::FileType::CharacterDevice, "nothing else reads the control socket");
    assert!(take_live_image(socket.as_fd(), 4).unwrap().is_some(), "what the spawner queued first waits on it");
    println!("bound");
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(20);
    while !crate::host::terminate_pending() && std::time::Instant::now() < deadline {
        std::thread::sleep(std::time::Duration::from_millis(10));
    }
    println!("{}", if crate::host::terminate_pending() { "terminated" } else { "outlived" });
    std::process::exit(0);
}

/// A spawner that ends without a word, its socket's end held elsewhere,
/// still ends its worker: the worker's signal says so, never the socket.
#[test]
fn a_worker_ends_with_its_spawner() {
    use std::io::{BufRead, Read};
    match std::env::var(ROLE).as_deref() {
        Ok("spawner") => play_spawner(),
        Ok("worker") => play_worker(),
        _ => {}
    }
    let piped = std::process::Stdio::piped;
    let mut spawner = playing("spawner").stdin(piped()).stdout(piped()).spawn().unwrap();
    let mut said = std::io::BufReader::new(spawner.stdout.take().unwrap());
    let mut text = String::new();
    while !text.contains("bound") {
        assert_ne!(said.read_line(&mut text).unwrap(), 0, "no worker was bound: {text}");
    }
    drop(spawner.stdin.take());
    said.read_to_string(&mut text).unwrap();
    assert!(spawner.wait().unwrap().success());
    assert!(text.contains("terminated"), "{text}");
}
