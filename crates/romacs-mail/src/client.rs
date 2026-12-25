//! Unix-socket JSON-RPC client for the `romacs-mail` CLI and tests.

use crate::model::{MAX_LINE_BYTES, MailError};
use crate::proto::{HelloBanner, ReadLineResult, read_bounded_line};
use serde_json::{Value, json};
use std::io::{BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::Path;

/// Blocking client connected to a running `romacs-mail serve` Unix socket.
pub struct MailClient {
    hello: HelloBanner,
    reader: BufReader<UnixStream>,
    writer: UnixStream,
    next_id: u64,
}

impl MailClient {
    /// Connect to `socket_path` and read the daemon's initial `hello` banner.
    ///
    /// # Errors
    /// Returns `MailError::Io` or `MailError::Json` if connecting or reading hello fails.
    pub fn connect(socket_path: &Path) -> Result<Self, MailError> {
        let stream = UnixStream::connect(socket_path)?;
        let writer = stream.try_clone()?;
        let mut reader = BufReader::new(stream);
        let hello = loop {
            let line = match read_bounded_line(&mut reader, MAX_LINE_BYTES)? {
                ReadLineResult::Line(l) => l,
                ReadLineResult::Eof => {
                    return Err(MailError::Internal("daemon closed socket before hello".into()));
                }
                ReadLineResult::TooLong => {
                    return Err(MailError::Invalid("daemon hello exceeded max line".into()));
                }
            };
            let said: Value = serde_json::from_str(&line)?;
            match said["method"].as_str() {
                Some("upgrading") => eprintln!("romacs-mail: the mail index is being upgraded, this waits until it is done"),
                Some(_) => return Err(MailError::Internal(format!("mail {}: {}", said["params"]["op"], said["params"]["message"]).replace('"', ""))),
                None => break serde_json::from_value::<HelloBanner>(said)?,
            }
        };
        Ok(Self {
            hello,
            reader,
            writer,
            next_id: 1,
        })
    }

    /// Handshake banner received on connect.
    #[must_use]
    pub const fn hello(&self) -> &HelloBanner {
        &self.hello
    }

    /// Send one JSON-RPC request and wait for its matching reply (skipping interleaved events).
    ///
    /// # Errors
    /// Returns `MailError` if I/O fails or the daemon returns a JSON-RPC error,
    /// `MailError::Unconfirmed` when a written `send` gets no reply.
    pub fn call(&mut self, method: &str, params: &Value) -> Result<Value, MailError> {
        let id = self.next_id;
        self.next_id += 1;
        let mut req = json!({
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params,
        })
        .to_string();
        req.push('\n');
        self.writer.write_all(req.as_bytes())?;
        self.writer.flush()?;
        let reply = self.read_reply(id).map_err(|err| match method {
            "send" => MailError::Unconfirmed(format!("no reply to the request, the mail may have been sent: {err}")),
            _ => err,
        })?;
        match reply.get("error") {
            Some(err) => Err(decode_rpc_error(err)),
            None => Ok(reply.get("result").cloned().unwrap_or(Value::Null)),
        }
    }

    /// The daemon's reply to request `id`, past the events before it.
    fn read_reply(&mut self, id: u64) -> Result<Value, MailError> {
        loop {
            let line = match read_bounded_line(&mut self.reader, MAX_LINE_BYTES)? {
                ReadLineResult::Line(l) => l,
                ReadLineResult::Eof => {
                    return Err(MailError::Internal("daemon closed socket unexpectedly".into()));
                }
                ReadLineResult::TooLong => {
                    return Err(MailError::Invalid("daemon reply exceeded max line".into()));
                }
            };
            let msg: Value = serde_json::from_str(&line)?;
            if msg.get("id").and_then(Value::as_u64) == Some(id) {
                return Ok(msg);
            }
        }
    }
}

/// End the daemon at `socket_path` once it has answered what it was asked.
/// One that cannot be asked to, of before `client`, is ended at once: a
/// message it is sending then may be sent or not.
///
/// # Errors
/// Returns `MailError` when none answers there, or it cannot be ended.
pub fn stop_daemon(socket_path: &Path) -> Result<(), MailError> {
    let mut client = MailClient::connect(socket_path)?;
    if client.hello.capabilities.iter().any(|name| name == "client") {
        client.call("client", &json!({ "retire": true })).map(drop)
    } else {
        end_process(&client.writer)
    }
}

/// End the process that listens at the other end of `stream`: no other
/// daemon, found by its name, is meant.
#[cfg(target_os = "linux")]
fn end_process(stream: &UnixStream) -> Result<(), MailError> {
    let peer = rustix::net::sockopt::socket_peercred(stream).map_err(std::io::Error::from)?;
    rustix::process::kill_process(peer.pid, rustix::process::Signal::TERM).map_err(std::io::Error::from)?;
    Ok(())
}

#[cfg(not(target_os = "linux"))]
fn end_process(_: &UnixStream) -> Result<(), MailError> {
    Err(MailError::Unsupported("this system does not tell which process the mail daemon is: end `romacs-mail serve`".into()))
}

fn decode_rpc_error(err: &Value) -> MailError {
    let message = err
        .get("message")
        .and_then(Value::as_str)
        .unwrap_or("unknown daemon error")
        .to_owned();
    let kind = err
        .get("data")
        .and_then(|d| d.get("kind"))
        .and_then(Value::as_str)
        .unwrap_or("internal");
    match kind {
        "query" => MailError::Query(message),
        "not_found" => MailError::NotFound(message),
        "invalid" => MailError::Invalid(message),
        "changed" => MailError::Changed,
        "unsupported" => MailError::Unsupported(message),
        "refused" => MailError::Refused(message),
        "auth" => MailError::Auth(message),
        "network" => MailError::Network(message),
        "smtp" => MailError::Smtp(message),
        "unconfirmed" => MailError::Unconfirmed(message),
        _ => MailError::Internal(message),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::net::UnixListener;

    /// The error of request METHOD, which a daemon reads and answers with ANSWER before it goes.
    fn answered(method: &str, answer: &'static str) -> MailError {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("mail.sock");
        let listener = UnixListener::bind(&path).expect("bind");
        let daemon = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().expect("accept");
            let hello = json!({"hello": "romacs-mail", "version": [1, 1], "capabilities": [], "max_line": 1024, "index": "i"});
            writeln!(stream, "{hello}").expect("hello");
            let mut input = BufReader::new(stream.try_clone().expect("clone"));
            read_bounded_line(&mut input, MAX_LINE_BYTES).expect("request");
            stream.write_all(answer.as_bytes()).expect("answer");
        });
        let err = MailClient::connect(&path).expect("connect").call(method, &json!({})).expect_err("no result");
        daemon.join().expect("daemon");
        err
    }

    #[test]
    fn only_a_send_without_a_reply_is_unconfirmed() {
        for cut in ["", "{\"id\":"] {
            assert_eq!(answered("send", cut).kind(), "unconfirmed", "{cut:?}");
            assert_ne!(answered("tag", cut).kind(), "unconfirmed", "{cut:?}");
        }
        let refused = "{\"id\":1,\"error\":{\"message\":\"no\",\"data\":{\"kind\":\"refused\"}}}\n";
        assert_eq!(answered("send", refused).kind(), "refused");
    }
}
