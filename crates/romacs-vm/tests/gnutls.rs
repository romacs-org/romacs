//! gnutls.c's client sessions, on a loopback rustls server with a fixture
//! authority (tests/fixtures/tls, a test-only CA and localhost certificate),
//! against the answers in tests/fixtures/tls/gnu-answers.json: gnutls-boot's
//! results and errors, the peer status and its certificate details, the
//! records read and written, a STARTTLS upgrade, a :nowait connection's
//! :tls-parameters and the error predicates.
use romacs_vm::Vm;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::sync::Arc;
include!("support/eval.rs");
#[path = "support/gnu_lisp.rs"]
mod gnu_lisp;
use gnu_lisp::gnu_lisp;

fn fixture(name: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/tls").join(name)
}

/// The server's TLS configuration: the fixture certificate and key.
fn server_config() -> Arc<rustls::ServerConfig> {
    use rustls::pki_types::pem::PemObject;
    use rustls::pki_types::{CertificateDer, PrivateKeyDer};
    let certs = CertificateDer::pem_file_iter(fixture("server.pem")).unwrap().collect::<Result<Vec<_>, _>>().unwrap();
    let key = PrivateKeyDer::from_pem_file(fixture("server-key.pem")).unwrap();
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    Arc::new(rustls::ServerConfig::builder_with_provider(provider).with_safe_default_protocol_versions().unwrap()
        .with_no_client_auth().with_single_cert(certs, key).unwrap())
}

/// Each line a client sends comes back as "echo: LINE" until it sends
/// "bye"; a connection that first says STARTTLS in plain text is answered
/// "220 go" and continues in TLS.
fn serve(stream: TcpStream, config: Arc<rustls::ServerConfig>) {
    let mut plain = BufReader::new(stream.try_clone().unwrap());
    let mut first = [0u8; 1];
    if stream.peek(&mut first).is_err() { return; }
    if first[0] == b'S' {
        let mut line = String::new();
        if plain.read_line(&mut line).is_err() { return; }
        (&stream).write_all(b"220 go\r\n").unwrap();
    }
    let conn = rustls::ServerConnection::new(config).unwrap();
    let mut tls = BufReader::new(rustls::StreamOwned::new(conn, stream));
    let mut line = String::new();
    while tls.read_line(&mut line).is_ok_and(|n| n > 0) {
        if line.trim() == "bye" { break; }
        let reply = format!("echo: {line}");
        if tls.get_mut().write_all(reply.as_bytes()).is_err() { return; }
        let _ = tls.get_mut().flush();
        line.clear();
    }
    tls.get_mut().conn.send_close_notify();
    let _ = tls.get_mut().flush();
    let _ = tls.get_mut().sock.read(&mut [0; 1]);
}

fn start_server() -> u16 {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let config = server_config();
    std::thread::spawn(move || {
        for stream in listener.incoming().flatten() {
            let config = config.clone();
            std::thread::spawn(move || serve(stream, config));
        }
    });
    port
}

/// The cases, with PORT and CA substituted; each leaves no process.
fn cases(port: u16) -> Vec<String> {
    let ca = fixture("ca.pem").display().to_string();
    let open = |name: &str| format!(r#"(make-network-process :name "{name}" :host "127.0.0.1" :service {port} :buffer (get-buffer-create "{name}") :coding 'utf-8 :noquery t)"#);
    let status = r"(let ((s (gnutls-peer-status p)))
      (list (plist-get s :warnings) (plist-get s :protocol) (plist-get s :cipher) (plist-get s :key-exchange) (plist-get s :mac)
            (plist-member s :encrypt-then-mac) (plist-member s :safe-renegotiation) (equal (plist-get s :certificate) (car (plist-get s :certificates)))
            (mapcar (lambda (c) (list (plist-get c :version) (plist-get c :serial-number) (plist-get c :issuer) (plist-get c :valid-from)
                                      (plist-get c :valid-to) (plist-get c :subject) (plist-get c :public-key-algorithm)
                                      (plist-get c :certificate-security-level) (plist-get c :signature-algorithm) (plist-get c :public-key-id)
                                      (plist-get c :public-key-id-sha256) (plist-get c :certificate-id) (plist-get c :pem)))
                    (plist-get s :certificates))))";
    let echo = |name: &str| format!(r#"(progn (process-send-string p "hello λ\n") (while (not (string-search "\n" (with-current-buffer "{name}" (buffer-string)))) (accept-process-output p 1)) (with-current-buffer "{name}" (buffer-string)))"#);
    vec![
        format!(r#"(let ((p {})) (prog1 (list (gnutls-get-initstage p) (gnutls-boot p 'gnutls-x509pki (list :hostname "localhost" :trustfiles (list {ca:?}) :verify-error t)) (gnutls-get-initstage p) {} {status}) (delete-process p)))"#, open("t1"), echo("t1")),
        format!(r#"(let ((p {})) (prog1 (list (gnutls-boot p 'gnutls-x509pki (list :hostname "localhost" :trustfiles nil)) {status}) (delete-process p)))"#, open("t2")),
        format!(r#"(let ((p {})) (prog1 (condition-case e (gnutls-boot p 'gnutls-x509pki (list :hostname "localhost" :verify-error t)) (error (list 'signal e (gnutls-get-initstage p)))) (delete-process p)))"#, open("t3")),
        format!(r#"(let ((p {})) (prog1 (list (gnutls-boot p 'gnutls-x509pki (list :hostname "127.0.0.1" :trustfiles (list {ca:?}) :verify-error t)) {status}) (delete-process p)))"#, open("t4")),
        format!(r#"(let ((p {})) (prog1 (list (gnutls-boot p 'gnutls-x509pki (list :hostname "wrong.example" :trustfiles (list {ca:?}) :verify-error '(:trustfiles))) (plist-get (gnutls-peer-status p) :warnings)) (delete-process p)))"#, open("t5")),
        format!(r#"(let ((p {})) (prog1 (condition-case e (gnutls-boot p 'gnutls-x509pki (list :hostname "wrong.example" :trustfiles (list {ca:?}) :verify-error '(:hostname))) (error (list 'signal e))) (delete-process p)))"#, open("t6")),
        format!(r#"(let ((p {})) (prog1 (list (gnutls-boot p 'gnutls-x509pki (list :hostname "localhost" :trustfiles (list "/romacs/no/such/ca.pem"))) (condition-case e (gnutls-boot p 'gnutls-bogus nil) (error e)) (condition-case e (gnutls-boot p 'gnutls-x509pki (list :hostname 7)) (error e)) (condition-case e (gnutls-boot p 'gnutls-x509pki (list :hostname "localhost" :trustfiles (list 7))) (error e))) (delete-process p)))"#, open("t7")),
        format!(r#"(let ((p {})) (process-send-string p "STARTTLS\r\n") (while (not (string-search "220 go" (with-current-buffer "t8" (buffer-string)))) (accept-process-output p 1)) (with-current-buffer "t8" (erase-buffer)) (prog1 (list (gnutls-boot p 'gnutls-x509pki (list :hostname "localhost" :trustfiles (list {ca:?}) :verify-error t)) {} (progn (process-send-string p "bye\n") (while (eq (process-status p) 'open) (accept-process-output p 1)) (list (process-status p) (with-current-buffer "t8" (buffer-string))))) (delete-process p)))"#, open("t8"), echo("t8")),
        format!(r#"(let* ((events nil) (p (make-network-process :name "t9" :host "127.0.0.1" :service {port} :buffer (get-buffer-create "t9") :coding 'utf-8 :noquery t :nowait t :sentinel (lambda (p m) (setq events (cons (list (process-status p) m) events))) :tls-parameters (cons 'gnutls-x509pki (gnutls-boot-parameters :hostname "localhost" :trustfiles (list {ca:?})))))) (prog1 (list (process-status p) (progn (while (null events) (accept-process-output nil 1)) events) (gnutls-get-initstage p) (plist-get (gnutls-peer-status p) :warnings) {}) (delete-process p)))"#, echo("t9")),
        format!(r#"(let ((p {})) (prog1 (list (gnutls-boot p 'gnutls-x509pki (list :hostname "localhost" :trustfiles (list {ca:?}) :verify-error t)) (progn (process-send-string p (concat (make-string 200000 ?a) "\n")) (while (< (with-current-buffer "t10" (buffer-size)) 200007) (accept-process-output p 1)) (with-current-buffer "t10" (list (buffer-size) (buffer-substring 1 9) (char-before))))) (delete-process p)))"#, open("t10")),
        r"(mapcar (lambda (e) (list e (gnutls-errorp e) (gnutls-error-fatalp e) (gnutls-error-string e))) '(t gnutls-e-again gnutls-e-interrupted gnutls-e-invalid-session -8 -9 -12 -15 -24 -28 -32 -43 -50 -52 -53 -54 -59 -64 -87 -110 -326 5))".into(),
        r"(mapcar #'gnutls-peer-status-warning-describe '(:invalid :revoked :self-signed :unknown-ca :not-ca :insecure :not-activated :expired :no-host-match :signature-failure :purpose-mismatch :bogus))".into(),
    ]
}

/// CASE as the answers name it: the server's port and the authority's path
/// as placeholders, so a changed case shows as one with no answer.
fn template(case: &str, port: u16) -> String {
    case.replace(&fixture("ca.pem").display().to_string(), "CA").replace(&format!(":service {port}"), ":service PORT")
}

/// The case's printed value as character codes, the form GNU prints it in.
fn as_codes(case: &str) -> String {
    format!("(append (prin1-to-string (condition-case e {case} (error (list 'signal e)))) nil)")
}

fn answers() -> serde_json::Value {
    serde_json::from_str(&std::fs::read_to_string(fixture("gnu-answers.json")).unwrap()).unwrap()
}

/// The recorded answer to each case.
fn case_answers(cases: &[String], port: u16) -> Vec<String> {
    let answers = answers();
    let recorded = answers["cases"].as_array().unwrap();
    assert_eq!(recorded.len(), cases.len(), "gnu-answers.json answers other cases");
    cases.iter().zip(recorded).map(|(case, answer)| {
        assert_eq!(answer["source"].as_str().unwrap(), template(case, port), "gnu-answers.json answers another case");
        answer["gnu"].as_str().unwrap().to_owned()
    }).collect()
}

#[test]
fn tls_sessions_match_pinned_gnu() {
    let port = start_server();
    let mut vm = gnu_lisp(&[]);
    vm.eval_source("(progn (require 'gnutls) (setq default-process-coding-system '(utf-8-unix . utf-8-unix)))").unwrap();
    let cases = cases(port);
    let answers = case_answers(&cases, port);
    let mut failures = Vec::new();
    for (index, (case, expected)) in cases.iter().zip(&answers).enumerate() {
        eprintln!("gnutls case {index}: Romacs");
        let actual = eval_display(&mut vm, &as_codes(case));
        if actual.as_deref() != Ok(expected.as_str()) {
            let text = |codes: &str| codes.trim_matches(|c| c == '(' || c == ')').split_whitespace()
                .filter_map(|n| n.parse::<u32>().ok().and_then(char::from_u32)).collect::<String>();
            failures.push(format!("{case}\n  expected {}\n  Romacs   {:?}", text(expected), actual.as_deref().map(text)));
        }
    }
    assert!(failures.is_empty(), "{}", failures.join("\n"));
}

/// A :nowait connection whose peer its :verify-error refuses fails, closed,
/// its sentinel told why. GNU's wait ignores that verdict (process.c:5466
/// discards `gnutls_verify_boot`'s result) and opens the socket plain, with
/// the session already freed; Romacs does not open it (VM2-TLS1).
#[test]
fn nowait_verification_refusal_fails_the_connection() {
    let port = start_server();
    let mut vm = gnu_lisp(&[]);
    vm.eval_source("(require 'gnutls)").unwrap();
    let case = format!(r#"(let* ((events nil) (p (make-network-process :name "t11" :host "127.0.0.1" :service {port} :buffer (get-buffer-create "t11") :noquery t :nowait t :sentinel (lambda (p m) (setq events (cons (list (process-status p) m) events))) :tls-parameters (cons 'gnutls-x509pki (gnutls-boot-parameters :hostname "localhost" :trustfiles nil :verify-error t))))) (prog1 (equal (list (progn (while (null events) (accept-process-output nil 1)) events) (process-status p) (process-live-p p)) '(((failed "failed with code Certificate validation failed localhost, verification code 42\n")) failed nil)) (delete-process p)))"#);
    assert!(vm.eval_source(&case).unwrap().is_t());
}

/// Romacs offers TLS but not `GnuTLS`'s crypto primitives, so it claims only
/// the session capability, with GNU's shape for the queries (VM2-TLS1).
#[test]
fn tls_capability_claims_sessions_only() {
    let shape = "(list (func-arity 'gnutls-available-p) (subrp (symbol-function 'gnutls-available-p)) (special-variable-p 'libgnutls-version) (integerp libgnutls-version) (listp (gnutls-available-p)) gnutls-log-level)";
    let answers = answers();
    let expected = answers["capability"].as_str().unwrap();
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    assert_eq!(vm.eval_source(&format!("(prin1-to-string {shape})")).unwrap().display().unwrap(), format!("{expected:?}"));
    assert_eq!(vm.eval_source("(list (gnutls-available-p) libgnutls-version)").unwrap().display().unwrap(), "((gnutls gnutls3) -1)");
}

/// A bootstrapped VM with gnutls loaded, then BODY with it, on a thread of
/// its own: the test fails after LIMIT of BODY, whatever it is doing, a TLS
/// handshake included, rather than waiting for it. The bootstrap is not
/// the subject and a loaded host slows it: it has a bound of its own.
fn bounded(limit: std::time::Duration, body: impl FnOnce(Vm) + Send + 'static) {
    const BOOTSTRAP: std::time::Duration = std::time::Duration::from_mins(10);
    let (phase, reached) = std::sync::mpsc::channel();
    let worker = std::thread::Builder::new().stack_size(64 << 20).spawn(move || {
        let mut vm = gnu_lisp(&[]);
        vm.eval_source("(require 'gnutls)").unwrap();
        let _ = phase.send("bootstrap");
        body(vm);
        let _ = phase.send("body");
    }).unwrap();
    for (expected, limit) in [("bootstrap", BOOTSTRAP), ("body", limit)] {
        match reached.recv_timeout(limit) {
            Ok(done) => assert_eq!(done, expected),
            Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => std::panic::resume_unwind(worker.join().unwrap_err()),
            Err(std::sync::mpsc::RecvTimeoutError::Timeout) => panic!("{expected} still running after {limit:?}"),
        }
    }
    worker.join().unwrap();
}

/// The bound holds against a peer that takes the connection and never
/// speaks TLS: gnutls-boot would wait on it for ever.
#[test]
fn a_stalled_handshake_is_cut_off_by_the_bound() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let (accepted, reached) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let mut held = Vec::new();
        for stream in listener.incoming().flatten() {
            held.push(stream);
            let _ = accepted.send(());
        }
    });
    // The peer's accept shows the bound cut off the handshake.
    let outcome = std::panic::catch_unwind(|| bounded(std::time::Duration::from_secs(10), move |mut vm| {
        let _ = vm.eval_source(&format!(r#"(gnutls-boot (make-network-process :name "stall" :host "127.0.0.1" :service {port} :noquery t) 'gnutls-x509pki (list :hostname "localhost"))"#));
    }));
    let message = outcome.expect_err("the stalled handshake finished").downcast::<String>().map(|s| *s).unwrap_or_default();
    assert!(message.starts_with("body still running after"), "{message}");
    assert!(reached.try_recv().is_ok(), "the bound ran out before gnutls-boot reached the peer");
}

/// A 200 KB line sent over TLS comes back whole, every time: twenty
/// echoes, each bounded, so a stall reports how far the echo got instead
/// of hanging the suite; the whole test is bounded too (`bounded`).
#[test]
fn a_large_echo_completes_every_time() {
    bounded(std::time::Duration::from_mins(4), large_echoes);
}

fn large_echoes(mut vm: Vm) {
    let port = start_server();
    vm.eval_source("(setq default-process-coding-system '(utf-8-unix . utf-8-unix))").unwrap();
    let ca = fixture("ca.pem").display().to_string();
    for round in 0..20 {
        let case = format!(r#"(let* ((b (get-buffer-create "echo-{round}"))
                 (p (make-network-process :name "echo-{round}" :host "127.0.0.1" :service {port} :buffer b :coding 'utf-8 :noquery t))
                 (deadline (+ (float-time) 10)))
            (gnutls-boot p 'gnutls-x509pki (list :hostname "localhost" :trustfiles (list {ca:?}) :verify-error t))
            (process-send-string p (concat (make-string 200000 ?a) "\n"))
            (while (and (< (buffer-size b) 200007) (< (float-time) deadline))
              (accept-process-output p 1))
            (prog1 (buffer-size b) (delete-process p) (kill-buffer b)))"#);
        let got = vm.eval_source(&case).unwrap().display().unwrap();
        assert_eq!(got, "200007", "round {round}: the echo stopped at {got} of 200007 bytes");
    }
}

/// A TLS server for one connection that reads slowly, so the client's
/// socket stays full, and reports the plaintext bytes it read before the
/// end of input.
fn start_slow_counter() -> (u16, std::sync::mpsc::Receiver<usize>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let config = server_config();
    let (count, counted) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let (stream, _) = listener.accept().unwrap();
        let mut tls = rustls::StreamOwned::new(rustls::ServerConnection::new(config).unwrap(), stream);
        let (mut total, mut buf) = (0, [0u8; 16384]);
        // The end comes as the socket's end, with no close_notify: an error.
        while let Ok(n @ 1..) = tls.read(&mut buf) {
            total += n;
            std::thread::sleep(std::time::Duration::from_micros(500));
        }
        let _ = count.send(total);
    });
    (port, counted)
}

/// A large send's last records reach the peer before an EOF sent straight
/// after it (romacs#428): the send returns once the session's records are
/// written, not when it has taken the bytes.
#[test]
fn an_eof_after_a_large_send_cuts_nothing() {
    bounded(std::time::Duration::from_mins(2), |mut vm| {
        const SIZE: usize = 8 << 20;
        let (port, counted) = start_slow_counter();
        let ca = fixture("ca.pem").display().to_string();
        vm.eval_source(&format!(r#"(let ((p (make-network-process :name "eof" :host "127.0.0.1" :service {port} :coding 'binary :noquery t)))
            (gnutls-boot p 'gnutls-x509pki (list :hostname "localhost" :trustfiles (list {ca:?}) :verify-error t))
            (process-send-string p (make-string {SIZE} ?a))
            (process-send-eof p)
            (setq eof-test-process p))"#)).unwrap();
        let got = counted.recv_timeout(std::time::Duration::from_mins(1)).unwrap();
        vm.eval_source("(delete-process eof-test-process)").unwrap();
        assert_eq!(got, SIZE, "the peer read {got} of {SIZE} bytes before the end");
    });
}

/// A :nowait connection that boots TLS through :tls-parameters opens and
/// tells its sentinel, every time: twenty. A sentinel does not end a wait
/// that names no process, as in GNU, so this one sends a line, whose echo
/// does. The connection's own events are all that wakes the wait: a lost
/// one leaves it to its limit and fails the round. The whole test is bounded.
#[test]
fn a_nowait_tls_connection_opens_every_time() {
    bounded(std::time::Duration::from_mins(4), nowait_connections);
}

fn nowait_connections(mut vm: Vm) {
    let port = start_server();
    let ca = fixture("ca.pem").display().to_string();
    for round in 0..20 {
        let case = format!(r#"(let* ((events nil) (echo "")
                  (p (make-network-process :name "nowait-{round}" :host "127.0.0.1" :service {port} :noquery t :nowait t
                       :filter (lambda (_p s) (setq echo (concat echo s)))
                       :sentinel (lambda (p m) (push m events) (if (equal m "open\n") (process-send-string p "hi\n")))
                       :tls-parameters (cons 'gnutls-x509pki (gnutls-boot-parameters :hostname "localhost" :trustfiles (list {ca:?})))))
                  (deadline (+ (float-time) 10)))
            (while (and (< (length echo) 9) (< (float-time) deadline))
              (accept-process-output nil 10))
            (prog1 (let ((got (list (process-status p) events echo)))
                     (if (equal got '(open ("open\n") "echo: hi\n")) t (prin1-to-string got)))
              (delete-process p)))"#);
        let got = vm.eval_source(&case).unwrap().display().unwrap();
        assert_eq!(got, "t", "round {round}: {got}");
    }
}
