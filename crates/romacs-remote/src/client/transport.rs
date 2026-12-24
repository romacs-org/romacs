//! Transports for `romacs-remote`: SSH single-shot bootstrapper (native daemon
//! with automatic Python 3 fallback), direct Tailscale `WireGuard` TCP,
//! Docker/Podman exec, multi-hop SSH (`-J`), and in-process loopback mock.
use std::fs::File;
use std::io::{self, Read, Write};
use std::net::TcpStream;
use std::os::fd::OwnedFd;
use std::os::unix::net::UnixStream;
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::time::Duration;

use crossbeam_channel::bounded;
use romacs_remote_proto::msg::{ErrorCode, RpcError};
use romacs_remote_proto::path::{Hop, Method, RemotePath};

use crate::FALLBACK_PYTHON_AGENT;
use crate::endpoint::Endpoint;
use crate::server::daemon::private_runtime_dir;

use super::conn::{self, EventSink, Quit, RemoteConn};
use super::link::{Attempt, Link};
use super::tailscale::{
    EndpointState, load_endpoint_state, mark_endpoint_unreachable,
    resolve_tailscale_ip, save_cached_endpoint,
};

/// Which remote server a connection reaches.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Serve {
    /// A one-shot `romacs-remote stdio` session, gone with the connection.
    Stdio,
    /// The user's long-lived daemon (`romacs-remote attach`), which owns
    /// persistent PTYs; `/mock:` reaches the local machine's daemon.
    Daemon,
    /// The Python agent sent along, whichever `romacs-remote` the host has
    /// or runs: what installs one there cannot depend on an older one.
    Deploy,
}

impl Serve {
    fn subcommand(self) -> &'static str {
        match self {
            Serve::Stdio | Serve::Deploy => "stdio",
            Serve::Daemon => "attach",
        }
    }
}

/// What every remote script starts with, as the host may export a BIN.
const NO_AGENT: &str = "BIN=\"\"; ";

/// Sets BIN to the host's `romacs-remote`. A deployed one comes first, so
/// that deploying replaces one on the path that is too old.
const FIND_AGENT: &str = "BIN=\"\"; \
    if [ -x \"$HOME/.cache/romacs/bin/romacs-remote\" ]; then BIN=\"$HOME/.cache/romacs/bin/romacs-remote\"; \
    elif command -v romacs-remote >/dev/null 2>&1; then BIN=\"$(command -v romacs-remote)\"; fi; ";

/// The remote shell script that execs the native agent for `serve`, or the
/// Python 3 fallback when the host has no `romacs-remote`.
fn bootstrap_script(serve: Serve) -> String {
    let (find, missing) = match serve {
        Serve::Deploy => (NO_AGENT, "deploying romacs-remote needs python3, which the remote host lacks"),
        Serve::Stdio | Serve::Daemon => (FIND_AGENT, "neither romacs-remote nor python3 found on remote host"),
    };
    let mode = if serve == Serve::Deploy { " deploy" } else { "" };
    format!(
        "{find}if [ -n \"$BIN\" ]; then exec \"$BIN\" {}; fi; \
         if command -v python3 >/dev/null 2>&1; then \
         printf 'RMPY3\\n'; \
         exec python3 -u -c 'import sys; n=int(sys.stdin.buffer.readline()); \
         exec(compile(sys.stdin.buffer.read(n),\"<romacs-remote>\",\"exec\"))'{mode}; \
         fi; \
         echo 'romacs-remote: {missing}' >&2; exit 127",
        serve.subcommand()
    )
}

/// Reader that replays `prefix` bytes before delegating to `inner`.
struct PrefixedReader<R> {
    prefix: Vec<u8>,
    pos: usize,
    inner: R,
}

impl<R: Read> Read for PrefixedReader<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        if self.pos < self.prefix.len() {
            let n = (self.prefix.len() - self.pos).min(buf.len());
            buf[..n].copy_from_slice(&self.prefix[self.pos..self.pos + n]);
            self.pos += n;
            return Ok(n);
        }
        self.inner.read(buf)
    }
}

/// How long connecting may take in all, from the first command to the
/// agent's greeting.
const CONNECT_TIMEOUT: Duration = Duration::from_secs(30);

/// Open a connection for `remote` that the server named by `serve` answers.
/// Its commands and reads run on a thread of their own, so that QUIT or the
/// time limit ends the wait whichever of them hangs.
pub fn connect(
    remote: &RemotePath,
    serve: Serve,
    cache_ttl: Duration,
    sink: EventSink,
    quit: &mut Quit<'_>,
) -> Result<Arc<RemoteConn>, RpcError> {
    let attempt = Arc::new(Attempt::default());
    let dial = Dial { key: remote.connection_key(), cache_ttl, sink, attempt: Arc::clone(&attempt) };
    let remote = remote.clone();
    supervise(&attempt, CONNECT_TIMEOUT, quit, move || dial.connect(&remote, serve))
}

/// Do WORK, which makes ATTEMPT, on a thread of its own, and end the attempt
/// on QUIT or after LIMIT.
fn supervise<T: Send + 'static>(
    attempt: &Attempt,
    limit: Duration,
    quit: &mut Quit<'_>,
    work: impl FnOnce() -> Result<T, RpcError> + Send + 'static,
) -> Result<T, RpcError> {
    let (tx, rx) = bounded(1);
    conn::spawn("romacs-rc-open", move || {
        let _ = tx.send(work());
    })?;
    conn::wait(&rx, limit, quit).inspect_err(|_| attempt.end())?
}

/// What each way to connect needs to make a connection.
struct Dial {
    key: String,
    cache_ttl: Duration,
    sink: EventSink,
    attempt: Arc<Attempt>,
}

impl Dial {
    fn connect(&self, remote: &RemotePath, serve: Serve) -> Result<Arc<RemoteConn>, RpcError> {
        let target = remote
            .target()
            .ok_or_else(|| RpcError::new(ErrorCode::InvalidInput, "empty remote hops"))?;
        let script = bootstrap_script(serve);
        match target.method {
            Method::Mock if serve == Serve::Daemon => connect_local_daemon(self),
            Method::Mock => connect_mock(self),
            Method::Docker => connect_container(self, "docker", &target.host, &script),
            Method::Podman => connect_container(self, "podman", &target.host, &script),
            Method::Tailscale => connect_tailscale(self, remote, serve, &script),
            Method::Ssh | Method::Custom(_) => connect_ssh(self, remote, serve, &script),
        }
    }

    /// Greet the agent READER and WRITER reach over LINK.
    fn greet<R, W>(&self, kind: String, reader: R, writer: W, link: Arc<Link>) -> Result<Arc<RemoteConn>, RpcError>
    where
        R: Read + Send + 'static,
        W: Write + Send + 'static,
    {
        RemoteConn::from_streams(self.key.clone(), kind, reader, writer, link, self.cache_ttl, Arc::clone(&self.sink))
    }

    /// Greet the agent at the other end of SOCKET, after sending it TOKEN.
    fn greet_socket(&self, kind: &str, socket: OwnedFd, token: &[u8]) -> Result<Arc<RemoteConn>, RpcError> {
        let link = Link::socket(&socket).map_err(|e| RpcError::from_io(&e))?;
        let link = self.attempt.try_link(link)?;
        let reader = File::from(socket.try_clone().map_err(|e| RpcError::from_io(&e))?);
        let mut writer = File::from(socket);
        writer.write_all(token).map_err(|e| RpcError::from_io(&e))?;
        self.greet(kind.to_owned(), reader, writer, link)
    }
}

/// This machine's own daemon over its Unix socket, started if absent.
fn connect_local_daemon(dial: &Dial) -> Result<Arc<RemoteConn>, RpcError> {
    let socket = crate::server::daemon::default_socket_path();
    let stream = crate::server::daemon::connect_or_start(&socket)
        .map_err(|e| RpcError::new(ErrorCode::Io, e))?;
    dial.greet_socket("local-daemon", stream.into(), &[])
}

/// In-process loopback transport over a socket pair for offline unit/ERT tests.
fn connect_mock(dial: &Dial) -> Result<Arc<RemoteConn>, RpcError> {
    let (ours, theirs) = UnixStream::pair().map_err(|e| RpcError::from_io(&e))?;
    let reader = theirs.try_clone().map_err(|e| RpcError::from_io(&e))?;
    conn::spawn("romacs-remote-mock", move || {
        let _ = crate::server::serve_stream(reader, theirs, 1);
    })?;
    dial.greet_socket("mock-native", ours.into(), &[])
}

fn connect_container(dial: &Dial, runtime: &str, container: &str, script: &str) -> Result<Arc<RemoteConn>, RpcError> {
    let mut cmd = Command::new(runtime);
    cmd.args(["exec", "-i", container, "sh", "-c", script])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    connect_stdio_child(dial, format!("{runtime}-exec"), cmd)
}

fn connect_ssh(dial: &Dial, remote: &RemotePath, serve: Serve, script: &str) -> Result<Arc<RemoteConn>, RpcError> {
    // Opportunistic zero-SSH fast path when a direct Tailscale daemon endpoint
    // is already cached for this single-hop user@host.
    if serve != Serve::Deploy
        && remote.hops.len() == 1
        && let Some(target) = remote.target()
        && target.port.is_none()
        && let ep_key = format_ssh_dest(target)
        && let EndpointState::Reachable(ep) = load_endpoint_state(&ep_key)
    {
        if let Ok(conn) = connect_tailscale_endpoint(dial, &ep) {
            return Ok(conn);
        }
        mark_endpoint_unreachable(&ep_key);
    }
    let cmd = build_ssh_command(&remote.hops, script)?;
    connect_stdio_child(dial, "ssh".to_owned(), cmd)
}

fn connect_tailscale(dial: &Dial, remote: &RemotePath, serve: Serve, script: &str) -> Result<Arc<RemoteConn>, RpcError> {
    let Some(target) = remote.target() else {
        return Err(RpcError::new(ErrorCode::InvalidInput, "missing tailscale target"));
    };
    let ep_key = format_ssh_dest(target);
    let mut skip_direct = false;
    match load_endpoint_state(&ep_key) {
        _ if serve == Serve::Deploy => {}
        EndpointState::Reachable(ep) => {
            if let Ok(conn) = connect_tailscale_endpoint(dial, &ep) {
                return Ok(conn);
            }
            mark_endpoint_unreachable(&ep_key);
            skip_direct = true;
        }
        EndpointState::Unreachable => skip_direct = true,
        EndpointState::Missing => {}
    }
    let ts_ip = if skip_direct { None } else { resolve_tailscale_ip(&dial.attempt, &target.host) };
    if serve != Serve::Deploy
        && let Some(ref ip) = ts_ip
        && let Ok(ep) = bootstrap_tailscale_daemon(&dial.attempt, target, ip)
    {
        if let Ok(conn) = connect_tailscale_endpoint(dial, &ep) {
            save_cached_endpoint(&ep_key, ep);
            return Ok(conn);
        }
        mark_endpoint_unreachable(&ep_key);
    }
    let mut hops = remote.hops.clone();
    if let (Some(last), Some(ip)) = (hops.last_mut(), ts_ip)
        && last.host != ip
        && !ssh_config_has_host(&last.host)
    {
        last.host = ip;
    }
    let cmd = build_ssh_command(&hops, script)?;
    connect_stdio_child(dial, "tailscale-ssh".to_owned(), cmd)
}

fn connect_tailscale_endpoint(dial: &Dial, endpoint: &Endpoint) -> Result<Arc<RemoteConn>, RpcError> {
    let stream = TcpStream::connect_timeout(&endpoint.address, Duration::from_millis(300))
        .map_err(|e| RpcError::from_io(&e))?;
    let _ = stream.set_nodelay(true);
    dial.greet_socket("tailscale-direct", stream.into(), &endpoint.token)
}

fn bootstrap_tailscale_daemon(attempt: &Attempt, target: &Hop, ts_ip: &str) -> Result<Endpoint, RpcError> {
    let bootstrap = format!(
        "{FIND_AGENT}\
         [ -n \"$BIN\" ] || exit 42; \
         exec \"$BIN\" serve-tailscale --daemon --bind {ts_ip} --port 0"
    );
    let mut cmd = build_ssh_command(std::slice::from_ref(target), &bootstrap)?;
    let out = attempt
        .output(&mut cmd)
        .ok_or_else(|| RpcError::new(ErrorCode::Io, "tailscale daemon bootstrap failed"))?;
    let banner = serde_json::from_slice(&out)
        .map_err(|e| RpcError::new(ErrorCode::Io, format!("bad tailscale banner: {e}")))?;
    Endpoint::from_json(&banner).ok_or_else(|| RpcError::new(ErrorCode::Io, "incomplete tailscale banner"))
}

fn connect_stdio_child(dial: &Dial, kind: String, mut cmd: Command) -> Result<Arc<RemoteConn>, RpcError> {
    let mut child = cmd
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| RpcError::from_io(&e))?;
    let Some(mut stdin) = child.stdin.take() else {
        return Err(RpcError::new(ErrorCode::Io, "missing child stdin"));
    };
    let Some(mut stdout) = child.stdout.take() else {
        return Err(RpcError::new(ErrorCode::Io, "missing child stdout"));
    };
    let stderr = child.stderr.take();
    let link = dial.attempt.try_link(Link::child(child))?;
    match sniff_bootstrap(&mut stdout) {
        Ok(BootstrapProbe::Native(prefix)) => {
            let reader = PrefixedReader { prefix, pos: 0, inner: stdout };
            dial.greet(kind, reader, stdin, link)
        }
        Ok(BootstrapProbe::Python3) => {
            send_python_bootstrap(&mut stdin).inspect_err(|_| link.close())?;
            dial.greet(format!("{kind}+py3"), stdout, stdin, link)
        }
        Err(err) => Err(bootstrap_failure(&link, stderr, &err)),
    }
}

fn send_python_bootstrap(stdin: &mut impl Write) -> Result<(), RpcError> {
    let script = FALLBACK_PYTHON_AGENT.as_bytes();
    let header = format!("{}\n", script.len());
    stdin.write_all(header.as_bytes()).map_err(|e| RpcError::from_io(&e))?;
    stdin.write_all(script).map_err(|e| RpcError::from_io(&e))?;
    stdin.flush().map_err(|e| RpcError::from_io(&e))
}

fn bootstrap_failure(link: &Link, stderr: Option<std::process::ChildStderr>, err: &str) -> RpcError {
    // What it said is in the pipe, which ends once it is dead.
    link.close();
    let mut err_text = String::new();
    if let Some(se) = stderr {
        let _ = se.take(2048).read_to_string(&mut err_text);
    }
    let detail = err_text.trim();
    let msg = if detail.is_empty() {
        format!("remote bootstrap failed: {err}")
    } else {
        format!("remote bootstrap failed: {detail}")
    };
    RpcError::new(ErrorCode::Io, msg)
}

enum BootstrapProbe {
    Native(Vec<u8>),
    Python3,
}

fn sniff_bootstrap(reader: &mut impl Read) -> Result<BootstrapProbe, String> {
    let mut window = Vec::with_capacity(64);
    let mut byte = [0u8; 1];
    for _ in 0..8192 {
        reader.read_exact(&mut byte).map_err(|e| e.to_string())?;
        window.push(byte[0]);
        if window.ends_with(b"RMTR") {
            return Ok(BootstrapProbe::Native(b"RMTR".to_vec()));
        }
        if window.ends_with(b"RMPY3\n") {
            return Ok(BootstrapProbe::Python3);
        }
    }
    Err("remote agent banner not detected within 8 KiB".into())
}

fn build_ssh_command(hops: &[Hop], remote_cmd: &str) -> Result<Command, RpcError> {
    let mut cmd = Command::new("ssh");
    cmd.args([
        "-T",
        "-x",
        "-o",
        "BatchMode=yes",
        "-o",
        "ForwardX11=no",
        "-o",
        "ServerAliveInterval=15",
        "-o",
        "ServerAliveCountMax=3",
        "-o",
        "RemoteCommand=none",
        "-o",
        "ControlMaster=auto",
        "-o",
        "ControlPersist=600",
    ]);
    cmd.args(["-o", &control_path_arg()?]);
    if hops.len() > 1 {
        let jumps: Vec<String> = hops[..hops.len() - 1].iter().map(ssh_jump).collect();
        cmd.args(["-J", &jumps.join(",")]);
    }
    if let Some(target) = hops.last() {
        if let Some(port) = target.port {
            cmd.args(["-p", &port.to_string()]);
        }
        cmd.arg(format_ssh_dest(target));
    }
    cmd.args(["--", &login_command(remote_cmd)]);
    Ok(cmd)
}

/// What has any login shell run SCRIPT in `sh`: SSH hands it one line.
fn login_command(script: &str) -> String {
    format!("exec sh -c '{}'", script.replace('\'', r"'\''"))
}

fn ssh_jump(hop: &Hop) -> String {
    let user = hop.user.as_ref().map_or_else(String::new, |user| format!("{user}@"));
    let port = hop.port.map_or_else(String::new, |port| format!(":{port}"));
    if hop.host.contains(':') {
        format!("{user}[{}]{port}", hop.host)
    } else {
        format!("{user}{}{port}", hop.host)
    }
}

fn format_ssh_dest(hop: &Hop) -> String {
    match &hop.user {
        Some(u) => format!("{u}@{}", hop.host),
        None => hop.host.clone(),
    }
}

/// Where SSH shares its connections: in this user's own directory, as
/// whoever holds such a socket is logged in as them.
fn control_path_arg() -> Result<String, RpcError> {
    let dir = private_runtime_dir().map_err(|e| RpcError::new(ErrorCode::Io, e))?;
    Ok(format!("ControlPath={}/ssh-%C", dir.display()))
}

fn ssh_config_has_host(host: &str) -> bool {
    super::tailscale::discover_ssh_config_hosts().iter().any(|h| h == host)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ssh_keeps_jump_ports() {
        for port in ["", "#2222"] {
            let path = format!("/ssh:a@[::1]#2200|ssh:[::2]|ssh:[::3]{port}:/");
            let route = romacs_remote_proto::path::parse_remote_path(&path).expect("route");
            let command = build_ssh_command(&route.hops, "true").expect("ssh");
            let mut args = command.get_args();
            assert!(args.any(|arg| arg == "-J"));
            assert_eq!(args.next().and_then(|arg| arg.to_str()), Some("a@[::1]:2200,[::2]"));
            if !port.is_empty() {
                assert_eq!(args.next().and_then(|arg| arg.to_str()), Some("-p"));
                assert_eq!(args.next().and_then(|arg| arg.to_str()), Some("2222"));
            }
            assert_eq!(args.next().and_then(|arg| arg.to_str()), Some("::3"));
        }
    }

    /// The file system of a host whose path has a `romacs-remote` that only says
    /// WORDS, and how to connect to it as SSH would.
    fn old_host(words: &str) -> (tempfile::TempDir, impl Fn(Serve, &str) -> Result<Arc<RemoteConn>, RpcError>) {
        let home = tempfile::tempdir().expect("tempdir");
        let bin = home.path().join("romacs-remote");
        std::fs::write(&bin, format!("#!/bin/sh\n{words}\n")).expect("agent");
        std::fs::set_permissions(&bin, std::os::unix::fs::PermissionsExt::from_mode(0o755)).expect("mode");
        let dir = home.path().to_path_buf();
        (home, move |serve, path: &str| {
            let sink: EventSink = Arc::new(|_| {});
            let dial = Dial { key: "k".into(), cache_ttl: Duration::ZERO, sink, attempt: Arc::default() };
            let mut shell = Command::new("/bin/sh");
            shell.args(["-c", &login_command(&bootstrap_script(serve))]);
            shell.env("HOME", &dir).env("PATH", format!("{}:{path}", dir.display())).env("BIN", "/bin/false");
            connect_stdio_child(&dial, "test".into(), shell)
        })
    }

    /// A host whose agent speaks another version says how to replace it, and
    /// what is deployed there then goes before the old one.
    #[test]
    fn an_old_agent_can_be_replaced() {
        let (_home, connect) = old_host(r"printf 'RMTR\001\000\000'; cat");
        let path = std::env::var("PATH").expect("path");
        let refused = connect(Serve::Stdio, &path).map(drop).expect_err("version 1");
        assert!(refused.message.contains("romacs-remote-deploy"), "{refused:?}");

        let conn = connect(Serve::Deploy, &path).expect("the Python agent");
        let agent = format!("#!/usr/bin/env python3\n{FALLBACK_PYTHON_AGENT}");
        crate::client::ops::install(&conn, agent.into_bytes(), &mut || false).expect("install");
        assert_eq!(connect(Serve::Stdio, &path).expect("upgraded").hello.backend, "python3-fallback");
    }

    #[test]
    fn a_failed_start_leaves_the_host_usable() {
        use crate::client::ops::install;

        let (home, connect) = old_host("");
        std::fs::remove_file(home.path().join("romacs-remote")).expect("Python-only host");
        let path = std::env::var("PATH").expect("path");
        for tool in ["sh", "python3"] {
            let program = std::env::split_paths(&path).map(|dir| dir.join(tool)).find(|bin| bin.is_file()).expect("tool");
            std::os::unix::fs::symlink(program, home.path().join(tool)).expect("link");
        }
        let conn = connect(Serve::Deploy, &path).expect("deploy");
        let bad = b"#!/no/such/interpreter\n".to_vec();
        install(&conn, bad.clone(), &mut || false).expect_err("missing loader");
        assert_eq!(connect(Serve::Stdio, "/nonexistent").expect("fallback").hello.backend, "python3-fallback");

        for (body, detail) in [("echo missing-lib >&2; exit 127", "missing-lib"), ("exit 1", "RMTR"), ("exec sleep 60", "timed out")] {
            let script = format!("#!/bin/sh\n{body}\n");
            let err = install(&conn, script.into_bytes(), &mut || false).expect_err("failed startup");
            assert!(err.message.contains(detail), "{err:?}");
            assert!(!home.path().join(".cache/romacs/bin/romacs-remote").exists());
        }

        let good = b"#!/bin/sh\nif [ \"$1\" = stdio ]; then printf RMTR; exit; fi\nexec cat\n";
        let bin = install(&conn, good.to_vec(), &mut || false).expect("install");
        conn.close();
        assert!(connect(Serve::Stdio, &path).is_err());
        assert_eq!(std::fs::read(&bin).expect("survives disconnect"), good);
        let mut running = Command::new(&bin).stdin(Stdio::piped()).spawn().expect("another session");
        let next = connect(Serve::Deploy, &path).expect("redeploy");
        install(&next, bad, &mut || false).expect_err("missing loader");
        assert_eq!(std::fs::read(&bin).expect("previous installation"), good);
        assert!(running.try_wait().expect("status").is_none());
        assert!(running.wait().expect("close stdin").success());
    }

    #[test]
    fn deploying_says_that_it_needs_python() {
        let (home, connect) = old_host("");
        std::os::unix::fs::symlink("/bin/sh", home.path().join("sh")).expect("sh");
        let refused = connect(Serve::Deploy, "").map(drop).expect_err("no python3");
        assert!(refused.message.contains("needs python3"), "{refused:?}");
    }

    /// Connecting to a host that never answers ends at the limit and on a quit,
    /// and so does the command that was reaching for it.
    #[test]
    fn an_attempt_that_hangs_can_be_ended() {
        let silent = |limit, quit: &mut Quit<'_>| {
            let attempt = Arc::new(Attempt::default());
            let sink: EventSink = Arc::new(|_| {});
            let dial = Dial { key: "k".into(), cache_ttl: Duration::ZERO, sink, attempt: Arc::clone(&attempt) };
            let (done, ended) = bounded(1);
            let result = supervise(&attempt, limit, quit, move || {
                let mut sleep = Command::new("sleep");
                sleep.arg("60");
                let result = connect_stdio_child(&dial, "test".into(), sleep);
                let _ = done.send(());
                result
            });
            ended.recv_timeout(Duration::from_secs(10)).expect("the command ends with the attempt");
            result.map(drop).map_err(|e| e.code)
        };
        assert_eq!(silent(Duration::from_millis(50), &mut || false), Err(ErrorCode::Io));
        assert_eq!(silent(CONNECT_TIMEOUT, &mut || true), Err(ErrorCode::Cancelled));
    }
}
