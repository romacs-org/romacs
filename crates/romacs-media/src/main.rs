//! One supervised player per media buffer. Only control and status cross Lisp.
mod control;
mod player;
mod surface;

use player::Player;
use serde_json::{Value, json};
use std::io;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::PathBuf;
use std::sync::mpsc::{Receiver, TryRecvError};
use std::thread;
use std::time::{Duration, Instant};
use surface::Surface;

const REPORT: Duration = Duration::from_millis(250);

fn dimensions(player: &Player) -> Option<(u32, u32)> {
    let w = player.property("dwidth")?.parse::<u32>().ok()?;
    let h = player.property("dheight")?.parse::<u32>().ok()?;
    (w > 0 && h > 0).then_some((w, h))
}

fn status(player: &Player) -> Value {
    let mut info = json!({});
    if let Some((w, h)) = dimensions(player) {
        info["width"] = json!(w);
        info["height"] = json!(h);
    }
    for (name, key) in [
        ("time", "time-pos"),
        ("duration", "duration"),
        ("speed", "speed"),
        ("volume", "volume"),
    ] {
        if let Some(number) = player
            .property(key)
            .and_then(|n| n.parse::<f64>().ok())
            .filter(|n| n.is_finite())
        {
            info[name] = json!(number);
        }
    }
    for (name, key, language) in [("audio", "aid", "current-tracks/audio/lang"),
                                  ("subtitle", "sid", "current-tracks/sub/lang")] {
        if let Some(id) = player.property(key) {
            info[name] = match player.property(language) {
                Some(lang) if id != "no" && !lang.is_empty() => json!(format!("{id} ({lang})")),
                _ => Value::String(id),
            };
        }
    }
    info["pause"] = json!(player.property("pause").as_deref() == Some("yes"));
    if let Some(index) = player.property("playlist-pos").and_then(|n| n.parse::<u32>().ok()) {
        info["index"] = json!(index);
    }
    info
}

fn commands(
    player: &mut Player,
    socket: &mut UnixStream,
    requests: &Receiver<Value>,
) -> io::Result<bool> {
    for _ in 0..16 {
        // Preserve the order of controls across the two commands of a replay.
        if player.replaying() {
            return Ok(true);
        }
        match requests.try_recv() {
            Ok(request) => {
                let id = request["id"].as_u64();
                let result = id
                    .zip(control::args(&request))
                    .ok_or_else(|| "Invalid media command".to_owned())
                    .and_then(|(id, args)| player.command(id, &args));
                if result.is_err() {
                    control::send(socket, &control::reply(id, result))?;
                }
            }
            Err(TryRecvError::Disconnected) => return Ok(false),
            Err(TryRecvError::Empty) => return Ok(true),
        }
    }
    thread::current().unpark();
    Ok(true)
}

// Bound each shared slot to 4096² RGBA pixels, even for 8K or anamorphic input.
fn render_size(w: u32, h: u32) -> (u32, u32) {
    let edge = w.max(h).max(4096);
    let scale = |n: u32| {
        u32::try_from(u64::from(n) * 4096 / u64::from(edge))
            .unwrap_or(4096)
            .max(1)
    };
    (scale(w), scale(h))
}

fn paint(
    changed: bool,
    player: &mut Player,
    surface: &mut Surface,
    pending: bool,
) -> Result<bool, String> {
    if !(changed || pending) {
        surface.poll()?;
        return Ok(false);
    }
    if let Some((w, h)) = dimensions(player) {
        let (w, h) = render_size(w, h);
        if surface.paint(w, h, |rgba, stride| player.render(w, h, stride, rgba))? {
            return Ok(false);
        }
        if changed {
            player.skip()?;
        }
        return Ok(true);
    }
    if changed {
        player.skip()?;
    }
    Ok(false)
}

fn serve(
    socket: &mut UnixStream,
    requests: &Receiver<Value>,
    frames: &UnixListener,
) -> Result<(), String> {
    let mut surface =
        Surface::new(accept(frames).map_err(|e| e.to_string())?).map_err(|e| e.to_string())?;
    let owner = thread::current();
    let mut player = Player::new(move || owner.unpark())?;
    let mut previous = Value::Null;
    let mut next = Instant::now();
    let mut pending = false;
    while commands(&mut player, socket, requests).map_err(|e| e.to_string())? {
        let changed = player.poll(|notice| {
            let message = match notice {
                player::Notice::Reply(id, result) => control::reply(Some(id), result),
                player::Notice::TrackError(reason) => control::event("track-error", &json!({"message": reason})),
            };
            control::send(socket, &message).map_err(|e| e.to_string())
        })?;
        pending = paint(changed, &mut player, &mut surface, pending)?;
        if Instant::now() >= next {
            let current = status(&player);
            if current != previous {
                control::send(socket, &control::event("status", &current))
                    .map_err(|e| e.to_string())?;
                previous = current;
            }
            next = Instant::now() + REPORT;
        }
        let delay = next.saturating_duration_since(Instant::now());
        thread::park_timeout(if pending {
            delay.min(Duration::from_millis(4))
        } else {
            delay
        });
    }
    Ok(())
}

fn accept(listener: &UnixListener) -> io::Result<UnixStream> {
    listener.set_nonblocking(true)?;
    let start = Instant::now();
    loop {
        match listener.accept() {
            Ok((socket, _)) => return Ok(socket),
            Err(e)
                if e.kind() == io::ErrorKind::WouldBlock
                    && start.elapsed() < Duration::from_secs(10) =>
            {
                thread::sleep(Duration::from_millis(5));
            }
            Err(e) => return Err(e),
        }
    }
}

struct Endpoint(PathBuf, UnixListener);

impl Endpoint {
    fn bind(path: PathBuf) -> io::Result<Self> {
        let listener = UnixListener::bind(&path)?;
        Ok(Self(path, listener))
    }
}

impl Drop for Endpoint {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}

fn main() -> io::Result<()> {
    let mut args = std::env::args_os().skip(1);
    let (Some(flag), Some(path), None) = (args.next(), args.next(), args.next()) else {
        return Err(io::Error::other("usage: romacs-media --socket PATH"));
    };
    if flag != "--socket" {
        return Err(io::Error::other("expected --socket"));
    }
    let mut frame_path = path.clone();
    frame_path.push(".frames");
    let frames = Endpoint::bind(frame_path.into())?;
    let listener = Endpoint::bind(path.into())?;
    let (mut socket, requests) = control::connect(accept(&listener.1)?)?;
    if let Err(message) = serve(&mut socket, &requests, &frames.1) {
        control::send(
            &mut socket,
            &control::event("error", &json!({"message":message})),
        )?;
        return Err(io::Error::other(message));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::render_size;
    #[test]
    fn scale_only_beyond_slot_limit() {
        assert_eq!(render_size(3840, 2160), (3840, 2160));
        assert_eq!(render_size(7680, 4320), (4096, 2304));
        assert_eq!(render_size(1, u32::MAX), (1, 4096));
    }
}
