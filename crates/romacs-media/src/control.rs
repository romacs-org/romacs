//! One service connection per player. Replies follow libmpv completion.
//! Playback errors (including asynchronous load failures) arrive as events.
use serde_json::{Value, json};
use std::io::{self, BufRead, BufReader, Read, Write};
use std::os::unix::net::UnixStream;
use std::sync::mpsc::{self, Receiver};
use std::thread;

const LIMIT: u64 = 65536;

pub fn connect(mut socket: UnixStream) -> io::Result<(UnixStream, Receiver<Value>)> {
    // Darwin accepts in the listener's nonblocking mode. The control
    // reader waits for the next command, even when playback is idle.
    socket.set_nonblocking(false)?;
    socket.set_write_timeout(Some(std::time::Duration::from_secs(2)))?;
    send(
        &mut socket,
        &json!({"hello":"romacs-media","protocol":1,
        "max_line":LIMIT,"capabilities":["command"]}),
    )?;
    let mut reader = BufReader::new(socket.try_clone()?);
    let (tx, rx) = mpsc::sync_channel(16);
    let owner = thread::current();
    thread::Builder::new()
        .name("media-control".into())
        .spawn(move || {
            while let Ok(Some(message)) = read(&mut reader) {
                if tx.send(message).is_err() {
                    break;
                }
                owner.unpark();
            }
            drop(tx);
            owner.unpark();
        })?;
    Ok((socket, rx))
}

fn read(reader: &mut impl BufRead) -> io::Result<Option<Value>> {
    let mut line = Vec::new();
    reader.take(LIMIT).read_until(b'\n', &mut line)?;
    Ok((line.last() == Some(&b'\n')).then(|| serde_json::from_slice(&line).unwrap_or_default()))
}

pub fn send(socket: &mut UnixStream, message: &Value) -> io::Result<()> {
    let mut bytes = serde_json::to_vec(message)?;
    bytes.push(b'\n');
    if bytes.len() as u64 > LIMIT {
        return Err(io::Error::other("media reply exceeds protocol limit"));
    }
    socket.write_all(&bytes)
}

pub fn event(method: &str, params: &Value) -> Value {
    json!({"jsonrpc":"2.0","method":method,"params":params})
}

pub fn args(request: &Value) -> Option<Vec<&str>> {
    if request["jsonrpc"] != "2.0" || request["method"] != "command" || !request["id"].is_u64() {
        return None;
    }
    let args: Vec<_> = request["params"]["args"]
        .as_array()?
        .iter()
        .map(Value::as_str)
        .collect::<Option<_>>()?;
    match args.as_slice() {
        ["loadfile", _]
        | ["loadfile", _, "append"]
        | ["playlist-next" | "playlist-prev"]
        | ["cycle", "pause" | "audio" | "sub"]
        | ["seek", _, "relative" | "absolute"]
        | ["add", "volume", _]
        | ["multiply", "speed", _] => Some(args),
        _ => None,
    }
}

pub fn reply(id: Option<u64>, result: Result<(), String>) -> Value {
    match result {
        Ok(()) => json!({"jsonrpc":"2.0","id":id,"result":{}}),
        Err(message) => json!({"jsonrpc":"2.0","id":id,"error":{"code":-32602,"message":message}}),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn idle_control_connection_survives_a_nonblocking_listener() {
        use std::time::Duration;

        let (server, mut client) = UnixStream::pair().unwrap();
        server.set_nonblocking(true).unwrap();
        let (_socket, requests) = connect(server).unwrap();
        let mut reader = BufReader::new(&client);
        assert!(read(&mut reader).unwrap().is_some());
        assert_eq!(requests.recv_timeout(Duration::from_millis(50)), Err(mpsc::RecvTimeoutError::Timeout));
        let command = json!({"method": "command", "id": 1});
        send(&mut client, &command).unwrap();
        assert_eq!(requests.recv_timeout(Duration::from_secs(2)).unwrap(), command);
    }

    #[test]
    fn one_line_per_request_with_bounded_input() -> io::Result<()> {
        let mut lines = &b"bad\n{}\n"[..];
        assert_eq!(read(&mut lines)?, Some(Value::Null));
        assert_eq!(read(&mut lines)?, Some(json!({})));
        assert_eq!(read(&mut vec![b'x'; 65537].as_slice())?, None);
        Ok(())
    }

    #[test]
    fn file_names_are_single_arguments() {
        let mut req = json!({"jsonrpc":"2.0","id":7,"method":"command",
            "params":{"args":["loadfile","a b\nc"]}});
        assert_eq!(args(&req), Some(vec!["loadfile", "a b\nc"]));
        req["params"]["args"] = json!(["seek", "32.5", "absolute"]);
        assert_eq!(args(&req), Some(vec!["seek", "32.5", "absolute"]));
        for command in [vec!["loadfile", "a b", "append"], vec!["playlist-next"], vec!["playlist-prev"]] {
            req["params"]["args"] = json!(command);
            assert_eq!(args(&req), Some(command));
        }
        req["params"]["args"] = json!(["cycle", null]);
        assert!(args(&req).is_none());
    }
}
