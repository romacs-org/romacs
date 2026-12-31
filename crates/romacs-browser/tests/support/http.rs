use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::{Arc, Mutex};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::time::Duration;

/// Chromium may open a connection before it has a request. A timeout
/// on that socket must never produce a response for the next navigation.
pub(super) fn request_head(mut stream: impl Read) -> Option<String> {
    let mut buf = [0u8; 4096];
    let mut used = 0;
    loop {
        let count = stream.read(&mut buf[used..]).ok()?;
        if count == 0 { return None }
        let start = used.saturating_sub(3);
        used += count;
        if buf[start..used].windows(4).any(|w| w == b"\r\n\r\n") {
            return Some(String::from_utf8_lossy(&buf[..used]).into_owned());
        }
    }
}

/// A loopback HTTP server that answers each request with what RESPOND
/// makes of its head, until `stop` is set.
pub(super) fn http_serve(respond: fn(&str) -> String) -> (String, Arc<AtomicBool>) {
    let (port, stop) = serve(move |stream| answer(stream, respond));
    (format!("http://127.0.0.1:{port}/"), stop)
}

/// Answer the request STREAM brings, if one comes, with what RESPOND makes
/// of its head.
pub(super) fn answer(mut stream: impl Read + Write, respond: impl FnOnce(&str) -> String) {
    if let Some(head) = request_head(&mut stream) {
        let _ = stream.write_all(respond(&head).as_bytes());
        let _ = stream.flush();
    }
}

/// The port of a loopback server that gives each connection to TALK, one
/// after another, until `stop` is set.
pub(super) fn serve(talk: impl Fn(TcpStream) + Send + 'static) -> (u16, Arc<AtomicBool>) {
    let listener = TcpListener::bind("127.0.0.1:0").expect("loopback listener");
    listener.set_nonblocking(true).expect("nonblocking");
    let port = listener.local_addr().expect("addr").port();
    let stop = Arc::new(AtomicBool::new(false));
    let stopped = Arc::clone(&stop);
    std::thread::spawn(move || {
        while !stopped.load(Ordering::Acquire) {
            match listener.accept() {
                Ok((stream, _)) => {
                    let _ = stream.set_nonblocking(false);
                    let _ = stream.set_read_timeout(Some(Duration::from_millis(500)));
                    talk(stream);
                }
                Err(err) if err.kind() == std::io::ErrorKind::WouldBlock => std::thread::sleep(Duration::from_millis(5)),
                Err(_) => break,
            }
        }
    });
    (port, stop)
}

/// A minimal single-response loopback HTTP server counting GET hits until `stop` is set.
pub(super) fn http_server(body: &'static str) -> (String, Arc<AtomicUsize>, Arc<AtomicBool>) {
    let listener = TcpListener::bind("127.0.0.1:0").expect("loopback listener");
    listener.set_nonblocking(true).expect("nonblocking");
    let port = listener.local_addr().expect("addr").port();
    let hits = Arc::new(AtomicUsize::new(0));
    let stop = Arc::new(AtomicBool::new(false));
    let (hits_bg, stop_bg) = (Arc::clone(&hits), Arc::clone(&stop));
    std::thread::spawn(move || {
        while !stop_bg.load(Ordering::Acquire) {
            match listener.accept() {
                Ok((mut stream, _)) => {
                    hits_bg.fetch_add(1, Ordering::SeqCst);
                    let mut buf = [0u8; 1024];
                    let _ = stream.set_read_timeout(Some(Duration::from_millis(200)));
                    let _ = stream.read(&mut buf);
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                        body.len()
                    );
                    let _ = stream.write_all(resp.as_bytes());
                }
                Err(err) if err.kind() == std::io::ErrorKind::WouldBlock => {
                    std::thread::sleep(Duration::from_millis(5));
                }
                Err(_) => break,
            }
        }
    });
    (format!("http://127.0.0.1:{port}/"), hits, stop)
}

pub(super) fn http_response(status: &str, headers: &str, body: &str) -> String {
    format!("HTTP/1.1 {status}\r\n{headers}Content-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len())
}

/// A loopback server of small pages that are never cached: the URL of its
/// root, the page requests it keeps unanswered while `hold` is set, and
/// `stop`.
/// `/half` sends the first half of a page, and no more.
pub(super) fn http_held(hold: Arc<AtomicBool>) -> (String, Arc<Mutex<Vec<TcpStream>>>, Arc<AtomicBool>) {
    let kept = Arc::new(Mutex::new(Vec::new()));
    let keep = Arc::clone(&kept);
    let (port, stop) = serve(move |mut stream| {
        let Some(head) = request_head(&stream) else { return };
        if hold.load(Ordering::Acquire) && !head.starts_with("GET /favicon") { return keep.lock().expect("kept").push(stream) }
        let page = http_response("200 OK", "Content-Type: text/html\r\nCache-Control: no-store\r\n", "<!doctype html><title>Page</title><p>ok</p>");
        if head.starts_with("GET /half") {
            let _ = stream.write_all(&page.as_bytes()[..page.len() - 8]);
            return keep.lock().expect("kept").push(stream);
        }
        let _ = stream.write_all(page.as_bytes());
    });
    (format!("http://127.0.0.1:{port}/"), kept, stop)
}

/// A loopback server whose download sends its first bytes of many, then
/// holds on until `stop` is set. Each connection is its own: Chromium may
/// open one ahead that asks nothing.
pub(super) fn http_trickle() -> (String, Arc<AtomicBool>) {
    let listener = TcpListener::bind("127.0.0.1:0").expect("loopback listener");
    let port = listener.local_addr().expect("addr").port();
    let stop = Arc::new(AtomicBool::new(false));
    let stopped = Arc::clone(&stop);
    std::thread::spawn(move || {
        for mut stream in listener.incoming().map_while(Result::ok) {
            let stopped = Arc::clone(&stopped);
            std::thread::spawn(move || {
                let mut buf = [0u8; 4096];
                if stream.read(&mut buf).unwrap_or(0) == 0 { return }
                let head = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Disposition: attachment; filename=\"slow.bin\"\r\nContent-Length: 1000000\r\n\r\n";
                let _ = stream.write_all(head.as_bytes());
                let _ = stream.write_all(&[0u8; 1000]);
                while !stopped.load(Ordering::Acquire) {
                    std::thread::sleep(Duration::from_millis(20));
                }
            });
        }
    });
    (format!("http://127.0.0.1:{port}/slow.bin"), stop)
}

#[test]
fn only_complete_requests_receive_a_response() {
    let first = &b"GET /popup HTTP/1.1\r\n\r"[..];
    assert_eq!(request_head(std::io::empty()), None);
    assert_eq!(request_head(first), None);
    assert_eq!(request_head(first.chain(&b"\n"[..])).as_deref(), Some("GET /popup HTTP/1.1\r\n\r\n"));
}
