use std::env;
use std::io::{BufRead, BufReader, Read, Write};

use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64;

use super::allowlist::{ALLOW_RCPT_ENV, allow_recipients};
use super::auth::resolve_password;
use super::config::{AccountConfig, SecretString, SmtpConfig, TlsMode};
use super::message::{envelope_and_invalid_recipient, prepare_smtp_data};
use super::tls::TlsStream;
use super::{ErrorKind, NetError, NetTimeouts};

const MAX_REPLY_BYTES: usize = 64 * 1024;
const EHLO_DOMAIN: &str = "localhost";

/// Result of a completed SMTP submission.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SendReceipt {
    pub message_id: Option<String>,
    pub recipients: Vec<String>,
}

/// Server reply to an SMTP command.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SmtpReply {
    pub code: u16,
    pub lines: Vec<String>,
}

impl SmtpReply {
    #[must_use]
    pub fn summary(&self) -> String {
        format!("{} {}", self.code, self.lines.join(" / "))
    }
}

/// Capabilities advertised in an `EHLO` response.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct SmtpCapabilities {
    pub starttls: bool,
    pub auth_plain: bool,
    pub auth_login: bool,
}

/// Blocking SMTP client.
pub struct SmtpClient<S: Read + Write = TlsStream> {
    reader: BufReader<S>,
    caps: SmtpCapabilities,
}

/// Send the RFC 5322 message `raw` using the given account.
///
/// Checks `ROMACS_MAIL_ALLOW_RCPT` before reading credentials or connecting.
///
/// # Errors
///
/// Returns `Refused`, `Config`, `Auth`, `Network`, or `Smtp` errors.
pub fn send_message(account: &AccountConfig, raw: &[u8]) -> Result<SendReceipt, NetError> {
    let allow_env = env::var(ALLOW_RCPT_ENV).ok();
    send_raw_message(account, raw, allow_env.as_deref(), NetTimeouts::default())
}

/// Send raw RFC 5322 message bytes, enforcing the recipient allowlist before any network I/O.
///
/// # Errors
///
/// Returns `Refused`, `Config`, `Auth`, `Network`, or `Smtp` errors.
pub fn send_raw_message(
    account: &AccountConfig,
    raw: &[u8],
    allow_rcpt: Option<&str>,
    timeouts: NetTimeouts,
) -> Result<SendReceipt, NetError> {
    let (envelope, invalid) = envelope_and_invalid_recipient(raw);
    if let Some(segment) = invalid {
        return Err(NetError::new(ErrorKind::Config, format!("invalid recipient: {segment}")));
    }
    let recipients = envelope.all_recipients();
    if recipients.is_empty() {
        return Err(NetError::new(
            ErrorKind::Config,
            "message has no To, Cc, or Bcc recipients",
        ));
    }
    allow_recipients(allow_rcpt, &recipients).map_err(|e| NetError::refused(&e))?;
    let smtp = account.smtp.as_ref().ok_or_else(|| {
        NetError::new(
            ErrorKind::Config,
            format!("account {:?} has no SMTP configuration", account.name),
        )
    })?;
    let password = resolve_password(smtp.pass.as_deref(), &smtp.host, smtp.port, &smtp.user)?;
    let sender = envelope.from.as_deref().unwrap_or(&account.address);
    let wire_body = prepare_smtp_data(raw);

    let mut client = SmtpClient::connect(smtp, timeouts)?;
    client.authenticate(&smtp.user, &password)?;
    client.submit(sender, &recipients, &wire_body)?;
    client.quit();
    Ok(SendReceipt {
        message_id: envelope.message_id,
        recipients,
    })
}

impl SmtpClient<TlsStream> {
    /// Connect to an SMTP server via implicit TLS or STARTTLS and complete `EHLO`.
    ///
    /// # Errors
    ///
    /// Returns `Network` or `Smtp` errors if connecting, TLS negotiation, or `EHLO` fails.
    pub fn connect(config: &SmtpConfig, timeouts: NetTimeouts) -> Result<Self, NetError> {
        match config.tls {
            TlsMode::Tls => {
                let stream = TlsStream::connect_tls(&config.host, config.port, timeouts)?;
                Self::from_connected_stream(stream)
            }
            TlsMode::Starttls => {
                let stream = TlsStream::connect_tcp(&config.host, config.port, timeouts)?;
                let client = Self::from_connected_stream(stream)?;
                client.upgrade_starttls(&config.host)
            }
        }
    }

    fn upgrade_starttls(mut self, host: &str) -> Result<Self, NetError> {
        if !self.caps.starttls {
            return Err(NetError::new(
                ErrorKind::Smtp,
                "server did not advertise STARTTLS",
            ));
        }
        let reply = self.command("STARTTLS")?;
        expect_code(&reply, &[220], ErrorKind::Smtp, "STARTTLS")?;
        if !self.reader.buffer().is_empty() {
            return Err(NetError::new(
                ErrorKind::Smtp,
                "unexpected pipelined bytes after STARTTLS",
            ));
        }
        let upgraded = self.reader.into_inner().upgrade_starttls(host)?;
        self.reader = BufReader::new(upgraded);
        self.caps = self.ehlo()?;
        Ok(self)
    }
}

impl<S: Read + Write> SmtpClient<S> {
    /// Wrap an already-connected stream, read the 220 banner, and send `EHLO`.
    ///
    /// # Errors
    ///
    /// Returns `Network` or `Smtp` errors if the greeting or `EHLO` fails.
    pub fn from_connected_stream(stream: S) -> Result<Self, NetError> {
        let mut client = Self {
            reader: BufReader::new(stream),
            caps: SmtpCapabilities::default(),
        };
        let banner = client.read_reply()?;
        expect_code(&banner, &[220], ErrorKind::Smtp, "greeting")?;
        client.caps = client.ehlo()?;
        Ok(client)
    }

    /// Capabilities advertised by the server's most recent `EHLO`.
    pub fn capabilities(&self) -> &SmtpCapabilities {
        &self.caps
    }

    /// Authenticate with `AUTH PLAIN` (preferred) or `AUTH LOGIN`.
    ///
    /// # Errors
    ///
    /// Returns `Auth` if credentials are rejected or `Network` on I/O failure.
    pub fn authenticate(&mut self, user: &str, password: &SecretString) -> Result<(), NetError> {
        if self.caps.auth_plain {
            return self.auth_plain(user, password);
        }
        if self.caps.auth_login {
            return self.auth_login(user, password);
        }
        self.auth_plain(user, password)
    }

    /// Transmit one message (`MAIL FROM`, `RCPT TO`..., `DATA`).
    ///
    /// # Errors
    ///
    /// Returns `Network`, `Auth`, or `Smtp` errors if the server rejects the
    /// transaction, `Unconfirmed` when the final reply leaves delivery uncertain.
    pub fn submit(
        &mut self,
        sender: &str,
        recipients: &[String],
        dot_stuffed_crlf: &[u8],
    ) -> Result<(), NetError> {
        let mail_reply = self.command(&format!("MAIL FROM:<{sender}>"))?;
        expect_code(&mail_reply, &[250], ErrorKind::Smtp, "MAIL FROM")?;
        for rcpt in recipients {
            let rcpt_reply = self.command(&format!("RCPT TO:<{rcpt}>"))?;
            expect_code(&rcpt_reply, &[250, 251], ErrorKind::Smtp, "RCPT TO")?;
        }
        let data_reply = self.command("DATA")?;
        expect_code(&data_reply, &[354], ErrorKind::Smtp, "DATA")?;
        self.write_all_bytes(dot_stuffed_crlf)?;
        let done_reply = self.read_reply().map_err(|e| {
            let why = format!("no answer to the message, which may have been sent: {}", e.message);
            NetError::new(ErrorKind::Unconfirmed, why)
        })?;
        match done_reply.code {
            250 => Ok(()),
            400..=599 => Err(NetError::new(
                ErrorKind::Smtp,
                format!("SMTP DATA end rejected: {}", done_reply.summary()),
            )),
            _ => Err(NetError::new(
                ErrorKind::Unconfirmed,
                format!("unexpected DATA reply, message may have been sent: {}", done_reply.summary()),
            )),
        }
    }

    /// Send `QUIT` cleanly, ignoring transport close errors.
    pub fn quit(mut self) {
        let _ = self.command("QUIT");
    }

    fn ehlo(&mut self) -> Result<SmtpCapabilities, NetError> {
        let reply = self.command(&format!("EHLO {EHLO_DOMAIN}"))?;
        expect_code(&reply, &[250], ErrorKind::Smtp, "EHLO")?;
        Ok(parse_ehlo_capabilities(&reply.lines))
    }

    fn auth_plain(&mut self, user: &str, password: &SecretString) -> Result<(), NetError> {
        let mut payload = Vec::with_capacity(user.len() + password.expose_secret().len() + 2);
        payload.push(0);
        payload.extend_from_slice(user.as_bytes());
        payload.push(0);
        payload.extend_from_slice(password.expose_secret().as_bytes());
        let encoded = BASE64.encode(&payload);
        let reply = self.command(&format!("AUTH PLAIN {encoded}"))?;
        expect_code(&reply, &[235], ErrorKind::Auth, "AUTH PLAIN")
    }

    fn auth_login(&mut self, user: &str, password: &SecretString) -> Result<(), NetError> {
        let start = self.command("AUTH LOGIN")?;
        expect_code(&start, &[334], ErrorKind::Auth, "AUTH LOGIN")?;
        let user_reply = self.command(&BASE64.encode(user.as_bytes()))?;
        expect_code(&user_reply, &[334], ErrorKind::Auth, "AUTH LOGIN user")?;
        let pass_reply = self.command(&BASE64.encode(password.expose_secret().as_bytes()))?;
        expect_code(&pass_reply, &[235], ErrorKind::Auth, "AUTH LOGIN password")
    }

    fn command(&mut self, line: &str) -> Result<SmtpReply, NetError> {
        let mut wire = Vec::with_capacity(line.len() + 2);
        wire.extend_from_slice(line.as_bytes());
        wire.extend_from_slice(b"\r\n");
        self.write_all_bytes(&wire)?;
        self.read_reply()
    }

    fn write_all_bytes(&mut self, data: &[u8]) -> Result<(), NetError> {
        let stream = self.reader.get_mut();
        stream
            .write_all(data)
            .map_err(|e| NetError::new(ErrorKind::Network, format!("SMTP write failed: {e}")))?;
        stream
            .flush()
            .map_err(|e| NetError::new(ErrorKind::Network, format!("SMTP flush failed: {e}")))
    }

    fn read_reply(&mut self) -> Result<SmtpReply, NetError> {
        let mut lines = Vec::new();
        let mut expected_code = None;
        let mut remaining = MAX_REPLY_BYTES;
        let mut line = Vec::new();
        loop {
            line.clear();
            let n = Read::take(&mut self.reader, remaining as u64 + 1)
                .read_until(b'\n', &mut line)
                .map_err(|e| NetError::new(ErrorKind::Network, format!("SMTP read failed: {e}")))?;
            remaining = remaining.checked_sub(n).ok_or_else(|| {
                NetError::new(ErrorKind::Smtp, "SMTP reply too large")
            })?;
            let raw = line.strip_suffix(b"\n").ok_or_else(|| {
                NetError::new(ErrorKind::Network, "incomplete SMTP reply")
            })?;
            let (code, cont, text) = parse_reply_bytes(raw.strip_suffix(b"\r").unwrap_or(raw))?;
            if let Some(prev) = expected_code
                && prev != code
            {
                return Err(NetError::new(
                    ErrorKind::Smtp,
                    format!("mismatched multiline SMTP code: {prev} vs {code}"),
                ));
            }
            expected_code = Some(code);
            lines.push(text);
            if !cont {
                return Ok(SmtpReply { code, lines });
            }
        }
    }
}

fn parse_reply_bytes(line: &[u8]) -> Result<(u16, bool, String), NetError> {
    let Some((digits, rest)) = line.split_at_checked(3) else {
        return Err(NetError::new(ErrorKind::Smtp, "short SMTP reply code"));
    };
    if !matches!(digits, [b'2'..=b'5', b'0'..=b'9', b'0'..=b'9']) {
        return Err(NetError::new(ErrorKind::Smtp, "invalid SMTP reply code"));
    }
    let code = digits.iter().fold(0u16, |n, b| n * 10 + u16::from(b - b'0'));
    let (continued, text) = match rest {
        [] => (false, rest),
        [b' ', text @ ..] => (false, text),
        [b'-', text @ ..] => (true, text),
        _ => return Err(NetError::new(ErrorKind::Smtp, "unexpected SMTP separator")),
    };
    Ok((code, continued, String::from_utf8_lossy(text).into_owned()))
}

/// Extract STARTTLS and AUTH mechanisms from `EHLO` response lines.
#[must_use]
pub fn parse_ehlo_capabilities(lines: &[String]) -> SmtpCapabilities {
    let mut caps = SmtpCapabilities::default();
    for line in lines.iter().skip(1) {
        let upper = line.trim().to_ascii_uppercase();
        if upper == "STARTTLS" {
            caps.starttls = true;
        } else if let Some(rest) = upper
            .strip_prefix("AUTH ")
            .or_else(|| upper.strip_prefix("AUTH="))
        {
            for mech in rest.split_whitespace() {
                if mech == "PLAIN" {
                    caps.auth_plain = true;
                } else if mech == "LOGIN" {
                    caps.auth_login = true;
                }
            }
        }
    }
    caps
}

fn expect_code(
    reply: &SmtpReply,
    accepted: &[u16],
    fallback_kind: ErrorKind,
    stage: &str,
) -> Result<(), NetError> {
    if accepted.contains(&reply.code) {
        return Ok(());
    }
    let kind = if matches!(reply.code, 530 | 534 | 535) {
        ErrorKind::Auth
    } else {
        fallback_kind
    };
    Err(NetError::new(
        kind,
        format!("SMTP {stage} rejected: {}", reply.summary()),
    ))
}

#[cfg(test)]
mod tests {
    use std::io::{BufRead, BufReader, Write};
    use std::net::{TcpListener, TcpStream};
    use std::thread;

    use super::*;

    fn spawn_mock_smtp(
        script: Vec<(Option<&'static str>, &'static str)>,
    ) -> (u16, thread::JoinHandle<Vec<String>>) {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind loopback");
        let port = listener.local_addr().expect("local addr").port();
        let handle = thread::spawn(move || {
            let (stream, _) = listener.accept().expect("accept");
            let mut reader = BufReader::new(stream);
            let mut received = Vec::new();
            for (expect_prefix, reply) in script {
                if let Some(prefix) = expect_prefix {
                    let mut line = String::new();
                    reader.read_line(&mut line).expect("read line");
                    let trimmed = line.trim_end_matches(['\r', '\n']).to_string();
                    assert!(
                        trimmed.starts_with(prefix),
                        "expected {prefix:?}, got {trimmed:?}"
                    );
                    received.push(trimmed);
                }
                if !reply.is_empty() {
                    reader.get_mut().write_all(reply.as_bytes()).expect("write");
                    reader.get_mut().flush().expect("flush");
                }
            }
            received
        });
        (port, handle)
    }

    #[test]
    fn a_reply_whose_code_ends_inside_a_character_is_an_error() {
        assert_eq!(parse_reply_bytes("25\u{e9} ok".as_bytes()).expect_err("no code").kind, ErrorKind::Smtp);
    }

    #[test]
    fn ehlo_parses_starttls_and_auth_mechanisms() {
        let lines = vec![
            "mail.example.org".to_string(),
            "SIZE 35882577".to_string(),
            "STARTTLS".to_string(),
            "AUTH PLAIN LOGIN XOAUTH2".to_string(),
        ];
        let caps = parse_ehlo_capabilities(&lines);
        assert!(caps.starttls);
        assert!(caps.auth_plain);
        assert!(caps.auth_login);
    }

    #[test]
    fn smtp_auth_plain_and_submit_over_loopback() {
        let (port, server) = spawn_mock_smtp(vec![
            (None, "220 mock.example.org ESMTP\r\n"),
            (Some("EHLO "), "250-mock.example.org\r\n250 AUTH PLAIN\r\n"),
            (Some("AUTH PLAIN "), "235 2.7.0 Authentication successful\r\n"),
            (Some("MAIL FROM:<alice@example.org>"), "250 OK\r\n"),
            (Some("RCPT TO:<bob@example.net>"), "250 OK\r\n"),
            (Some("RCPT TO:<bcc@example.net>"), "250 OK\r\n"),
            (Some("DATA"), "354 End data with <CR><LF>.<CR><LF>\r\n"),
            (Some("From: alice@example.org"), ""),
            (Some("To: bob@example.net"), ""),
            (Some(""), ""),
            (Some("Hello"), ""),
            (Some("..dot"), ""),
            (Some("."), "250 OK queued\r\n"),
            (Some("QUIT"), "221 Bye\r\n"),
        ]);
        let stream = TcpStream::connect(("127.0.0.1", port)).expect("connect");
        let mut client = SmtpClient::from_connected_stream(stream).expect("greeting");
        client
            .authenticate("alice@example.org", &SecretString::new("s3cr3t".into()))
            .expect("auth");
        let raw = b"From: alice@example.org\nTo: bob@example.net\nBcc: bcc@example.net\n\nHello\n.dot\n";
        let env = crate::net::parse_envelope(raw);
        let wire = prepare_smtp_data(raw);
        client
            .submit("alice@example.org", &env.all_recipients(), &wire)
            .expect("submit");
        client.quit();
        let received = server.join().expect("server thread");
        assert!(received.iter().all(|l| !l.contains("Bcc:")));
    }

    fn submit_with_replies(after_mail: &[u8]) -> Result<(), NetError> {
        struct Replies<'a>(&'a [u8]);

        impl Read for Replies<'_> {
            fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
                self.0.read(buf)
            }
        }

        impl Write for Replies<'_> {
            fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
                Ok(buf.len())
            }

            fn flush(&mut self) -> std::io::Result<()> {
                Ok(())
            }
        }

        let mut replies = b"220 hi\r\n250 hi\r\n250 OK\r\n".to_vec();
        replies.extend_from_slice(after_mail);
        let mut client = SmtpClient::from_connected_stream(Replies(&replies)).expect("greeting");
        client.submit("a@example.org", &["b@example.net".into()], b"hi\r\n.\r\n")
    }

    fn submit_with_data_reply(answer: &[u8]) -> Result<(), NetError> {
        submit_with_replies(&[b"250 OK\r\n354 go\r\n", answer].concat())
    }

    #[test]
    fn smtp_rcpt_preserves_refusal_reason() {
        let err = submit_with_replies(b"571 recipient refused\r\n").unwrap_err();
        assert_eq!(err.kind, ErrorKind::Smtp);
        assert!(err.message.contains("571 recipient refused"), "{err}");
    }

    #[test]
    fn smtp_data_preserves_refusal_reason() {
        let err = submit_with_data_reply(b"571 refused\r\n").unwrap_err();
        assert_eq!(err.kind, ErrorKind::Smtp, "{err}");
        assert!(err.message.contains("571 refused"), "{err}");
    }

    #[test]
    fn smtp_data_requires_complete_byte_reply() {
        let mut oversized = b"250-continue\r\n".repeat(8192);
        oversized.extend_from_slice(b"250 OK\r\n");
        let unknown = Err(ErrorKind::Unconfirmed);
        for (answer, expected) in [
            (b"250".as_slice(), unknown),
            (b"250 OK", unknown),
            (b"250 accept\xe9\r\n", Ok(())),
            (b"554 refus\xe9\r\n", Err(ErrorKind::Smtp)),
            (b"999 unknown\xe9\r\n", unknown),
            (b"150 bad class\r\n", unknown),
            (b"600 bad class\r\n", unknown),
            (b"260 unexpected\r\n", unknown),
            (b"251 ok\r\n", unknown),
            (b"200 ok\r\n", unknown),
            (b"354 unexpected\r\n", unknown),
            (b"471 refused\r\n", Err(ErrorKind::Smtp)),
            (b"535 refused\r\n", Err(ErrorKind::Smtp)),
            (b"250 OK\r\r\n", Ok(())),
            (b"250-start\r\n554 no\r\n", unknown),
            (b"250:bad\n", unknown),
            (b"+25 bad\n", unknown),
            (&oversized, unknown),
            (b"250\n", Ok(())),
        ] {
            let prefix = &answer[..answer.len().min(16)];
            let result = submit_with_data_reply(answer).map_err(|e| e.kind);
            assert_eq!(result, expected, "reply prefix {prefix:?}");
        }
    }

    /// Only a server that answers says that it did not take the message.
    #[test]
    fn a_message_without_an_answer_is_unconfirmed_not_refused() {
        for (answer, kind) in [("", ErrorKind::Unconfirmed), ("25", ErrorKind::Unconfirmed), ("554 no\r\n", ErrorKind::Smtp)] {
            let (port, server) = spawn_mock_smtp(vec![
                (None, "220 mock.example.org ESMTP\r\n"),
                (Some("EHLO "), "250 mock.example.org\r\n"),
                (Some("MAIL FROM:"), "250 OK\r\n"),
                (Some("RCPT TO:"), "250 OK\r\n"),
                (Some("DATA"), "354 go on\r\n"),
                (Some("Subject: s"), ""),
                (Some(""), ""),
                (Some("body"), ""),
                (Some("."), answer),
            ]);
            let stream = TcpStream::connect(("127.0.0.1", port)).expect("connect");
            let mut client = SmtpClient::from_connected_stream(stream).expect("greeting");
            let wire = prepare_smtp_data(b"Subject: s\n\nbody\n");
            let err = client.submit("a@example.org", &["b@example.net".into()], &wire).unwrap_err();
            assert_eq!(err.kind, kind, "{answer:?}: {}", err.message);
            server.join().expect("server");
        }
    }

    #[test]
    fn smtp_auth_login_and_535_classed_as_auth() {
        let (port, server) = spawn_mock_smtp(vec![
            (None, "220 mock.example.org ESMTP\r\n"),
            (Some("EHLO "), "250-mock.example.org\r\n250 AUTH LOGIN\r\n"),
            (Some("AUTH LOGIN"), "334 VXNlcm5hbWU6\r\n"),
            (Some("YWxpY2U="), "334 UGFzc3dvcmQ6\r\n"),
            (Some("YmFk"), "535 5.7.8 Authentication credentials invalid\r\n"),
        ]);
        let stream = TcpStream::connect(("127.0.0.1", port)).expect("connect");
        let mut client = SmtpClient::from_connected_stream(stream).expect("greeting");
        let err = client
            .authenticate("alice", &SecretString::new("bad".into()))
            .unwrap_err();
        assert_eq!(err.kind, ErrorKind::Auth);
        assert!(err.message.contains("535"));
        let _ = server.join();
    }

    #[test]
    fn send_never_submits_a_subset_of_recipients() {
        let account: AccountConfig = serde_json::from_str(r#"{"name":"test"}"#).unwrap();
        let send = |to: &str| {
            let raw = format!("To: undisclosed:;, alice@example.org\nCc: {to}\n\nhi\n");
            send_raw_message(&account, raw.as_bytes(), Some("alice@example.org"), NetTimeouts::default()).unwrap_err()
        };
        let quoted = r#""a b"@example.org"#;
        let err = send(quoted);
        assert_eq!(err.kind, ErrorKind::Refused, "{err}");
        assert!(err.message.contains(quoted));
        let reply = send(r#"bar@example.net <bar@example.net>, "'foo@example.org' via List" <list@example.org>"#);
        assert_eq!(reply.kind, ErrorKind::Refused, "{reply}");
        assert!(reply.message.contains("bar@example.net") && reply.message.contains("list@example.org"));
        let repeated = send("'foo@example.org' <foo@example.org>");
        assert_eq!(repeated.kind, ErrorKind::Refused, "{repeated}");
        assert!(repeated.message.contains("foo@example.org"));
        for bad in ["missing domain", "a@x.org b@y.org", "a@x.org <b@y.org>"] {
            let err = send(bad);
            assert_eq!(err.kind, ErrorKind::Config);
            assert!(err.message.contains(bad), "{err}");
        }
    }

    #[test]
    fn mixed_display_name_reaches_the_recipient_allowlist() {
        let account: AccountConfig = serde_json::from_str(r#"{"name":"test"}"#).unwrap();
        let raw = b"To: =?utf-8?Q?Ren=C3=A9?= \"B @ Work\" <b@example.org>\n\nhi\n";
        let err = send_raw_message(&account, raw, Some("alice@example.org"), NetTimeouts::default()).unwrap_err();
        assert_eq!(err.kind, ErrorKind::Refused, "{err}");
        assert!(err.message.contains("b@example.org"));

        let missing_comma = b"To: \"A\" a@x.org \"B\" <b@y.org>\n\nhi\n";
        let err = send_raw_message(&account, missing_comma, Some("alice@example.org"), NetTimeouts::default()).unwrap_err();
        assert_eq!(err.kind, ErrorKind::Config);
        assert!(err.message.contains("a@x.org") && err.message.contains("b@y.org"));
    }

    #[test]
    fn send_raw_refuses_disallowed_recipient_before_connecting() {
        let account = AccountConfig {
            name: "test".to_string(),
            address: "alice@example.org".to_string(),
            display: None,
            maildir: "Test".to_string(),
            smtp: Some(SmtpConfig {
                host: "nonexistent.invalid".to_string(),
                port: 587,
                tls: TlsMode::Starttls,
                user: "alice@example.org".to_string(),
                pass: Some("nonexistent/entry".to_string()),
            }),
            imap: None,
            sent: None,
        };
        let raw = b"From: alice@example.org\nTo: alice@example.org\nBcc: intruder@example.invalid\n\nhi\n";
        let err = send_raw_message(
            &account,
            raw,
            Some("alice@example.org, bob@example.net"),
            NetTimeouts::default(),
        )
        .unwrap_err();
        assert_eq!(err.kind, ErrorKind::Refused);
        assert!(err.message.contains("intruder@example.invalid"));
    }
}
