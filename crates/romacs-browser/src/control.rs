//! The control socket, in romacs-record records of class
//! [`romacs_browser_proto::CLASS`].
//!
//! Each side sends its hello first and reads the other's ([`hello`]); then
//! the session sends [`Request`]s and the helper [`Push`]es. A [`Receiver`]
//! belongs to the helper's reader thread and a [`Sender`] to its UI thread.

use std::io::{Read, Write};
use std::os::unix::net::UnixStream;

use romacs_browser_proto::{Push, Request, WATCHED_VERSION};
use romacs_record::record::MAX_PAYLOAD;
use romacs_record::{Decoder, Hello, Record};

/// The helper's side of sending.
#[derive(Debug)]
pub struct Sender {
    stream: UnixStream,
    seq: u64,
}

impl Sender {
    /// Send PUSH. A reply too large for a record is sent as a failed call
    /// that says so.
    ///
    /// # Errors
    /// The session's end is closed, or PUSH is not a reply and is too large
    /// for a record.
    pub fn send(&mut self, push: &Push) -> std::io::Result<()> {
        let (kind, payload) = push.encode();
        if payload.len() > MAX_PAYLOAD as usize {
            let result = format!("the result is {} bytes, more than a record carries ({MAX_PAYLOAD})", payload.len());
            return match push {
                Push::Reply { request, .. } => self.send(&Push::Reply { request: *request, ok: false, result }),
                _ => Err(std::io::Error::new(std::io::ErrorKind::InvalidData, result)),
            };
        }
        self.seq += 1;
        let mut bytes = Vec::new();
        romacs_record::record::encode(self.seq, romacs_browser_proto::CLASS, kind, &payload, &mut bytes);
        self.stream.write_all(&bytes)
    }

    /// Say no more: the session reads the end of the socket after what was
    /// sent. Its requests still arrive.
    pub fn hang_up(&self) { let _ = self.stream.shutdown(std::net::Shutdown::Write); }
}

/// The helper's side of receiving.
pub struct Receiver {
    version: u16,
    stream: UnixStream,
    decoder: Decoder,
    /// What an older session's last request says besides.
    implied: Option<Request>,
}

/// What REQUEST of a session that never says [`Request::Watched`] says
/// besides: a page it shows is watched, and stays so. One it hides keeps
/// its surface, and CEF paints nothing of it meanwhile.
fn implied(request: &Request) -> Option<Request> {
    match request {
        Request::Open { page, hidden: false, .. } | Request::Hidden { page, hidden: false } => Some(Request::Watched { page: *page, watched: true }),
        _ => None,
    }
}

impl Receiver {
    /// The next record, or `None` once the stream ends or breaks.
    fn record(stream: &mut UnixStream, decoder: &mut Decoder) -> Option<Record> {
        let mut buffer = [0u8; 16 << 10];
        loop {
            match decoder.pop() {
                Ok(Some(record)) => return Some(record),
                Ok(None) => {}
                Err(_) => return None,
            }
            match stream.read(&mut buffer) {
                Ok(0) => return None,
                Ok(count) => decoder.push(&buffer[..count]),
                Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
                Err(_) => return None,
            }
        }
    }

    /// Consume the first record on a framed connection. A headless
    /// session instead starts directly with page requests.
    ///
    /// # Errors
    /// The first message is incompatible with the negotiated protocol.
    pub fn presentation(&mut self) -> Result<romacs_browser_proto::Presentation, String> {
        let missing = "display-missing: expected an initial browser control record";
        let record = Self::record(&mut self.stream, &mut self.decoder)
            .filter(|record| record.class == romacs_browser_proto::CLASS)
            .ok_or(missing)?;
        let request = Request::decode(record.kind, &record.payload)
            .map_err(|error| format!("{missing}: {error}"))?
            .ok_or(missing)?;
        romacs_browser_proto::Presentation::from_startup_request(self.version, request)
            .map_err(|error| format!("display-missing: {error}"))
    }

    /// The session's next request, or `None` once the session is gone.
    /// Records of another class and kinds this version does not name are
    /// passed over. What an older session implies follows its request.
    pub fn next_request(&mut self) -> Option<Request> {
        if let Some(request) = self.implied.take() {
            return Some(request);
        }
        loop {
            let record = Self::record(&mut self.stream, &mut self.decoder)?;
            if record.class != romacs_browser_proto::CLASS {
                continue;
            }
            if let Ok(Some(request)) = Request::decode(record.kind, &record.payload) {
                if self.version < WATCHED_VERSION {
                    self.implied = implied(&request);
                }
                return Some(request);
            }
        }
    }
}

/// Greet the session on STREAM: send the helper's hello, read the session's,
/// and agree on the browser class.
///
/// # Errors
/// The stream fails, or the session does not speak this helper's version.
pub fn hello(mut stream: UnixStream) -> Result<(Sender, Receiver), String> {
    let ours = Hello { epoch: 0, pid: std::process::id(), classes: vec![romacs_browser_proto::control_class()] };
    let mut bytes = Vec::new();
    ours.record().encode_into(&mut bytes);
    let mut writer = stream.try_clone().map_err(|error| format!("control socket: {error}"))?;
    writer.write_all(&bytes).map_err(|error| format!("sending the hello: {error}"))?;
    let mut decoder = Decoder::default();
    let first = Receiver::record(&mut stream, &mut decoder).ok_or("the session closed the control socket before its hello")?;
    let theirs = Hello::read(&first).map_err(|error| format!("the session's hello: {error}"))?;
    let version = romacs_record::hello::agree(&romacs_browser_proto::control_class(), &theirs.classes).version()?;
    let receiver = Receiver { version, stream, decoder, implied: None };
    Ok((Sender { stream: writer, seq: 0 }, receiver))
}

#[cfg(test)]
mod tests {
    use super::*;
    use romacs_browser_proto::{Viewport, kind};

    fn session_hello(classes: Vec<romacs_record::ClassRange>) -> Vec<u8> {
        let mut bytes = Vec::new();
        Hello { epoch: 0, pid: 1, classes }.record().encode_into(&mut bytes);
        bytes
    }

    #[test]
    fn only_a_negotiated_software_display_consumes_the_first_record() {
        use romacs_browser_proto::{CLASS, Presentation, class, control_class};
        let startup = |range, request: Request| {
            let (helper, mut session) = UnixStream::pair().expect("pair");
            let mut wire = session_hello(vec![range]);
            let (kind, payload) = request.encode();
            romacs_record::record::encode(1, CLASS, kind, &payload, &mut wire);
            romacs_record::record::encode(2, CLASS, kind::SHUTDOWN, &[], &mut wire);
            session.write_all(&wire).expect("write");
            let (_, mut receiver) = hello(helper).expect("hello");
            let target = receiver.presentation();
            assert_eq!(receiver.next_request(), Some(Request::Shutdown));
            target
        };
        assert_eq!(startup(control_class(), Request::SoftwareDisplay), Ok(Presentation::Shm));
        assert!(startup(class(), Request::SoftwareDisplay).is_err());
        assert!(startup(control_class(), Request::Shutdown).is_err());
        assert!(matches!(startup(class(), Request::Display {
            render_node: 1, formats: vec![(1, 0)],
        }), Ok(Presentation::Dmabuf(_))));
    }

    #[test]
    fn requests_arrive_and_pushes_leave_after_the_hello() {
        let (helper, mut session) = UnixStream::pair().expect("pair");
        let mut wire = session_hello(vec![romacs_browser_proto::control_class()]);
        let open = Request::Open { page: 1, url: "about:blank".into(), viewport: Viewport { width: 8, height: 8, scale: 1.0 }, hidden: false, load: 1 };
        let (open_kind, payload) = open.encode();
        romacs_record::record::encode(1, romacs_browser_proto::CLASS, open_kind, &payload, &mut wire);
        romacs_record::record::encode(2, 99, 1, &[], &mut wire);
        romacs_record::record::encode(3, romacs_browser_proto::CLASS, kind::SHUTDOWN, &[], &mut wire);
        session.write_all(&wire).expect("write");
        let (mut sender, mut receiver) = hello(helper).expect("hello");
        assert_eq!(receiver.next_request(), Some(open));
        assert_eq!(receiver.next_request(), Some(Request::Shutdown));
        sender.send(&Push::Closed { page: 1, itself: false }).expect("send");
        drop((sender, receiver));
        let mut decoder = Decoder::default();
        let mut bytes = Vec::new();
        session.read_to_end(&mut bytes).expect("read");
        decoder.push(&bytes);
        let theirs = decoder.pop().expect("decode").expect("hello");
        assert!(Hello::read(&theirs).is_ok());
        let closed = decoder.pop().expect("decode").expect("closed");
        assert_eq!((closed.seq, Push::decode(closed.kind, &closed.payload)), (1, Ok(Some(Push::Closed { page: 1, itself: false }))));
    }

    /// What the helper hears of REQUESTS from a session that speaks RANGE.
    fn heard(range: romacs_record::ClassRange, requests: &[Request]) -> Vec<Request> {
        let (helper, mut session) = UnixStream::pair().expect("pair");
        let mut wire = session_hello(vec![range]);
        for request in requests {
            let (kind, payload) = request.encode();
            romacs_record::record::encode(1, romacs_browser_proto::CLASS, kind, &payload, &mut wire);
        }
        session.write_all(&wire).expect("write");
        session.shutdown(std::net::Shutdown::Write).expect("the session ends");
        let (_, mut receiver) = hello(helper).expect("hello");
        std::iter::from_fn(|| receiver.next_request()).collect()
    }

    #[test]
    fn a_page_an_older_session_shows_is_watched() {
        let open = |page, hidden| Request::Open { page, url: "about:blank".into(), viewport: Viewport { width: 8, height: 8, scale: 1.0 }, hidden, load: 1 };
        let hidden = |page, hidden| Request::Hidden { page, hidden };
        let watched = |page| Request::Watched { page, watched: true };
        let said = [open(1, false), hidden(1, true), hidden(2, false), Request::Close { page: 1 }];
        let old = [open(1, false), watched(1), hidden(1, true), hidden(2, false), watched(2), Request::Close { page: 1 }];
        for range in [romacs_browser_proto::class(), romacs_browser_proto::presentation_class()] {
            assert_eq!(heard(range, &said), old);
        }
        assert_eq!(heard(romacs_browser_proto::control_class(), &said), said, "a session that says it is taken at its word");
    }

    #[test]
    fn a_helper_that_hung_up_still_hears_shutdown() {
        let (helper, mut session) = UnixStream::pair().expect("pair");
        session.write_all(&session_hello(vec![romacs_browser_proto::class()])).expect("write");
        let (mut sender, mut receiver) = hello(helper).expect("hello");
        sender.hang_up();
        let mut said = Vec::new();
        session.read_to_end(&mut said).expect("the session reads the end while the helper lives");
        assert!(sender.send(&Push::Closed { page: 1, itself: false }).is_err());
        let mut wire = Vec::new();
        romacs_record::record::encode(1, romacs_browser_proto::CLASS, kind::SHUTDOWN, &[], &mut wire);
        session.write_all(&wire).expect("the helper still reads");
        assert_eq!(receiver.next_request(), Some(Request::Shutdown));
    }

    #[test]
    fn a_reply_too_large_for_a_record_fails_the_call() {
        let (helper, mut session) = UnixStream::pair().expect("pair");
        session.write_all(&session_hello(vec![romacs_browser_proto::class()])).expect("write");
        let (mut sender, receiver) = hello(helper).expect("hello");
        let result = "x".repeat(MAX_PAYLOAD as usize + 1);
        sender.send(&Push::Reply { request: 5, ok: true, result }).expect("sent");
        assert!(sender.send(&Push::Closed { page: 1, itself: false }).is_ok());
        drop((sender, receiver));
        let mut bytes = Vec::new();
        session.read_to_end(&mut bytes).expect("read");
        let mut decoder = Decoder::default();
        decoder.push(&bytes);
        decoder.pop().expect("decode").expect("hello");
        let reply = decoder.pop().expect("decode").expect("reply");
        let Ok(Some(Push::Reply { request: 5, ok: false, result })) = Push::decode(reply.kind, &reply.payload) else { panic!("not a failed reply") };
        assert!(result.contains("more than a record carries"), "{result}");
    }

    #[test]
    fn a_session_without_the_class_is_refused() {
        let (helper, mut session) = UnixStream::pair().expect("pair");
        session.write_all(&session_hello(vec![])).expect("write");
        let Err(error) = hello(helper) else { panic!("a session without the class was greeted") };
        assert!(error.contains("browser"), "{error}");
    }
}
