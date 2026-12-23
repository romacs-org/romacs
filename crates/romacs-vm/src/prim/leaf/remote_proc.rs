//! Remote process execution (`Exec`), multiplexed async process attachment onto
//! `subprocess.rs`, remote signal/resize/EOF hooks, and remote watch draining.
#![expect(clippy::too_many_arguments, reason = "mirrors Emacs process-file / make-process primitive arities")]
#![expect(clippy::unnecessary_wraps, reason = "Leaf process hooks return Result to match process.rs")]
#![expect(clippy::similar_names, reason = "POSIX pid/ppid bindings mirror Emacs process-attributes")]
#![expect(clippy::cast_possible_truncation, clippy::cast_sign_loss, reason = "validated positive PTY dimensions and watch IDs")]
use std::os::fd::AsFd;

use romacs_remote::client::{Exit, Launch, RemoteProcBridge};
use romacs_remote_proto::msg::WatchEventKind;

use crate::subprocess::{self as sp, Channel, Slot};

use super::{Fault, Leaf, Out, Value};

fn fixnum(n: i64) -> Value {
    Value::integer(n).unwrap_or(Value::NIL)
}

/// What a remote process is sent for this system's SIGNO. The agent takes
/// numbers alone, so stop and continue go out as Linux counts them.
pub(super) fn sent_number(signo: i32) -> i32 {
    match signo {
        libc::SIGTSTP => 20,
        libc::SIGCONT => 18,
        signo => signo,
    }
}

impl Leaf<'_> {
    pub(crate) fn remote_exec(
        &mut self,
        dir: Value,
        program: Value,
        args: Value,
        env: Value,
        stdin: Value,
        capture_stdout: bool,
        capture_stderr: bool,
    ) -> Out {
        let rp = self.parse_remote_arg(dir)?;
        let prog = self.string_text(program)?;
        let arg_vec = self.string_list_arg(args)?;
        let env_vec = self.env_pairs_arg(env)?;
        let stdin_bytes = if stdin == Value::NIL { None } else { Some(self.string_bytes(stdin)?) };
        let res = self.remote_call("Running remote process", &rp, |remote, quit| {
            remote.exec_sync(&rp, prog, arg_vec, env_vec, stdin_bytes, capture_stdout, capture_stderr, quit)
        })?;
        let status_v = if let Some(code) = res.exit_code {
            self.bigint(code.into())
        } else if let Some(sig) = res.signal {
            self.string(&format!("signal {sig}"))
        } else {
            fixnum(1)
        };
        let out_v = self.make_string(res.stdout, false);
        let err_v = self.make_string(res.stderr, false);
        Ok(self.list(&[status_v, out_v, err_v]))
    }

    pub(crate) fn remote_proc_spawn(
        &mut self,
        proc: Value,
        dir: Value,
        argv: Value,
        env: Value,
        pty_cols: Value,
        pty_rows: Value,
        stderrproc: Value,
    ) -> Out {
        let rp = self.parse_remote_arg(dir)?;
        let argv_vec = self.string_list_arg(argv)?;
        let Some((program, rest)) = argv_vec.split_first() else {
            return Err(Fault::Error("Empty command for remote process".into()));
        };
        let env_vec = self.env_pairs_arg(env)?;
        let pty = match (pty_cols.integer_value(), pty_rows.integer_value()) {
            (Some(c), Some(r)) if c > 0 && r > 0 => Some((c as u16, r as u16)),
            _ => None,
        };
        let launch = Launch {
            program: program.clone(),
            args: rest.to_vec(),
            cwd: String::new(),
            env: env_vec,
            pty,
            separate_stderr: stderrproc != Value::NIL,
        };
        let bridge = self.remote_call("Starting remote process", &rp, |remote, quit| remote.spawn_process(&rp, launch, quit))?;
        self.attach_remote_bridge(proc, bridge, pty.is_some(), stderrproc)
    }

    fn attach_remote_bridge(
        &mut self,
        proc: Value,
        bridge: RemoteProcBridge,
        is_pty: bool,
        stderrproc: Value,
    ) -> Out {
        sp::set_nonblocking(bridge.stdout_read.as_fd()).map_err(|e| Fault::Error(e.to_string()))?;
        sp::set_nonblocking(bridge.stdin_write.as_fd()).map_err(|e| Fault::Error(e.to_string()))?;
        if let Some(ref err_fd) = bridge.stderr_read {
            sp::set_nonblocking(err_fd.as_fd()).map_err(|e| Fault::Error(e.to_string()))?;
        }
        self.process(proc)?;
        let mut channel = Channel {
            infd: Some(bridge.stdout_read),
            outfd: Some(bridge.stdin_write),
            remote_proc: Some(bridge.process),
            ..Channel::default()
        };
        let run = self.intern("run");
        let tty = bridge.tty_name.map(|name| self.string(&name));
        let p = self.process_mut(proc);
        p.set(Slot::Status, run);
        p.started(&mut channel, i64::from(bridge.remote_pid), tty, is_pty, is_pty);
        self.attach_channel(proc, channel);
        if let Some(err_fd) = bridge.stderr_read
            && let Some(c) = self.channel_mut(stderrproc)
        {
            c.infd = Some(err_fd);
            c.outfd = None;
            c.child_stdin = None;
            c.child_stdout = None;
            c.reading = true;
        }
        Ok(proc)
    }

    pub(super) fn remote_finish_if_eof(&mut self, proc: Value) {
        let Some(remote) = self.channel(proc).and_then(|c| c.remote_proc.as_ref()) else { return };
        let (sym_name, code) = match remote.exit() {
            Some(Exit::Code(code)) => ("exit", i64::from(code)),
            Some(Exit::Signal(signal)) => ("signal", i64::from(signal)),
            // As ssh exits when its connection fails: never as a success.
            Some(Exit::Lost) | None => ("exit", 255),
        };
        let sym = self.intern(sym_name);
        let status = self.list(&[sym, fixnum(code)]);
        self.process_mut(proc).alive = false;
        self.process_mut(proc).set(Slot::Status, status);
        self.process_tick(proc);
        self.deactivate_process(proc);
    }

    /// None for a local process. A failed bridge send still belongs to the bridge.
    pub(crate) fn remote_try_signal(&self, proc: Value, signo: i32) -> Option<bool> {
        Some(self.channel(proc)?.remote_proc.as_ref()?.signal(signo).is_ok())
    }

    pub(super) fn remote_try_window_size(&self, proc: Value, width: u16, height: u16) -> Option<Value> {
        Some(Value::from_bool(self.channel(proc)?.remote_proc.as_ref()?.resize(width, height).is_ok()))
    }

    pub(crate) fn remote_watch_add(&mut self, filename: Value, watch_attributes: bool) -> Out {
        let rp = self.parse_remote_arg(filename)?;
        let (key, id) = self.remote_call("Adding remote file watch", &rp, |remote, quit| remote.watch_add(&rp, watch_attributes, quit))?;
        let key_v = self.string(&key);
        let id_v = self.bigint(id.into());
        Ok(self.cons(key_v, id_v))
    }

    pub(crate) fn remote_watch_rm(&mut self, conn_key: Value, watch_id: i64) -> Out {
        let key = self.string_text(conn_key)?;
        self.vm.remote.watch_remove(&key, watch_id.max(0).cast_unsigned());
        Ok(Value::NIL)
    }

    pub(crate) fn remote_drain_watches(&mut self) -> Out {
        let events = self.vm.remote.drain_watch_events();
        let mut out = Vec::with_capacity(events.len());
        for ev in events {
            let key_v = self.string(&ev.conn_key);
            let id_v = self.bigint(ev.watch_id.into());
            let path_v = self.string(&ev.path);
            let kind_sym = match ev.kind {
                WatchEventKind::Created => "created",
                WatchEventKind::Deleted => "deleted",
                WatchEventKind::Changed => "changed",
                WatchEventKind::Renamed => "renamed",
                WatchEventKind::AttributeChanged => "attribute-changed",
                WatchEventKind::Stopped => "stopped",
            };
            let kind_v = self.intern(kind_sym);
            let to_v = ev.renamed_to.as_deref().map_or(Value::NIL, |t| self.string(t));
            out.push(self.list(&[key_v, id_v, path_v, kind_v, to_v]));
        }
        Ok(self.list(&out))
    }

    pub(crate) fn remote_system_processes(&mut self, dir: Value) -> Out {
        let rp = self.parse_remote_arg(dir)?;
        let procs = self.remote_call("Listing remote processes", &rp, |remote, quit| remote.system_processes(&rp, quit))?;
        let mut out = Vec::with_capacity(procs.len());
        for p in procs {
            let pid = self.bigint(p.pid.into());
            let ppid = self.bigint(p.ppid.into());
            let uid = self.bigint(p.uid.into());
            let user = self.string(&p.user);
            let comm = self.string(&p.comm);
            let args = self.string(&p.args);
            let state = self.string(&p.state);
            let k_ppid = self.intern("ppid");
            let k_euid = self.intern("euid");
            let k_user = self.intern("user");
            let k_comm = self.intern("comm");
            let k_args = self.intern("args");
            let k_state = self.intern("state");
            let a_ppid = self.cons(k_ppid, ppid);
            let a_euid = self.cons(k_euid, uid);
            let a_user = self.cons(k_user, user);
            let a_comm = self.cons(k_comm, comm);
            let a_args = self.cons(k_args, args);
            let a_state = self.cons(k_state, state);
            let alist = self.list(&[a_ppid, a_euid, a_user, a_comm, a_args, a_state]);
            out.push(self.cons(pid, alist));
        }
        Ok(self.list(&out))
    }

    fn env_pairs_arg(&mut self, env: Value) -> std::result::Result<Vec<(String, String)>, Fault> {
        let mut out = Vec::new();
        for entry in self.string_list_arg(env)? {
            if let Some((k, v)) = entry.split_once('=') {
                out.push((k.to_owned(), v.to_owned()));
            }
        }
        Ok(out)
    }
}

#[cfg(test)]
mod tests {
    use super::{Leaf, Slot, Value, sp};
    use std::time::{Duration, Instant};

    fn process(cx: &mut Leaf<'_>, name: &str) -> Value {
        let name = cx.string(name);
        let Ok(proc) = cx.make_process(name) else { panic!("make-process") };
        proc
    }

    fn waitable_child(cx: &mut Leaf<'_>) -> std::io::Result<(Value, i32)> {
        let proc = process(cx, "local");
        let argv = [b"/bin/sh".to_vec(), b"-c".to_vec(), b"exit 37".to_vec()];
        assert!(cx.process_spawn(proc, &argv, &[], b"/", Value::NIL).is_ok());
        let Some(pid) = cx.local_child(proc) else { panic!("missing local child") };
        cx.vm.subprocesses.children.insert(pid, None); // Ownership must survive a failed pidfd_open.
        let deadline = Instant::now() + Duration::from_secs(10);
        while !sp::child_exited(pid)? {
            assert!(Instant::now() < deadline, "timed out waiting for child exit");
            std::thread::sleep(Duration::from_millis(1));
        }
        Ok((proc, pid))
    }

    fn attach_bridge(cx: &mut Leaf<'_>, remote_pid: u32) -> std::io::Result<Value> {
        let remote = process(cx, "bridge");
        let (stdout_read, stdin_write) = crate::host::pipe()?;
        let bridge = romacs_remote::client::RemoteProcBridge {
            process: romacs_remote::client::RemoteProcess::default(), remote_pid,
            tty_name: None, stdout_read, stdin_write, stderr_read: None,
        };
        assert!(cx.attach_remote_bridge(remote, bridge, false, Value::NIL).is_ok());
        Ok(remote)
    }

    #[test]
    fn process_signals_use_the_bridge_or_report_failure() -> std::io::Result<()> {
        let mut vm = crate::Vm::new();
        // This disconnected bridge deliberately has no representable local PID.
        attach_bridge(&mut Leaf::new(&mut vm), u32::MAX)?;
        let signals = r#"(list (internal-default-signal-process "bridge" 0)
                               (internal-default-signal-process (get-process "bridge") 0))"#;
        let result = vm.eval_source(signals).and_then(crate::Local::display);
        assert_eq!(result.as_deref(), Ok("(-1 -1)"));
        let mut cx = Leaf::new(&mut vm);
        let name = cx.string("bridge");
        let Ok(remote) = cx.process_named(name) else { panic!("missing bridge") };
        assert!(cx.process_read_done(remote, 0, 0).is_ok());
        let result = vm.eval_source(signals).and_then(crate::Local::display);
        assert_eq!(result.as_deref(), Ok("(-1 -1)"));
        Ok(())
    }

    /// Stop and continue reach a remote process with Linux's numbers,
    /// whatever this system's own are.
    #[test]
    fn a_remote_process_is_stopped_and_continued_by_linux_numbers() {
        use romacs_remote::client::{Launch, conn::RemoteConn, link::Link};
        use romacs_remote_proto::frame::{Codec, read_frame, read_handshake, write_frame, write_handshake};
        use romacs_remote_proto::msg::{Frame, HelloOk, Request, Response};
        let (ours, mut agent) = std::os::unix::net::UnixStream::pair().unwrap();
        let (heard, signals) = std::sync::mpsc::channel();
        let agent = std::thread::spawn(move || {
            write_handshake(&mut agent, Codec::Postcard).unwrap();
            let (_, codec) = read_handshake(&mut agent).unwrap();
            let hello = HelloOk { server_version: 0, uid: 0, gid: 0, user: String::new(), home: String::new(), hostname: String::new(), os: String::new(), arch: String::new(), pid: 0, capabilities: 0, daemon_epoch: 0, backend: String::new() };
            write_frame(&mut agent, &Frame::Response { id: 0, res: Response::Hello(hello) }, codec).unwrap();
            while let Ok(frame) = read_frame(&mut agent, codec) {
                match frame {
                    Frame::Request { id, op: Request::ProcSpawn { .. } } => {
                        let res = Response::ProcSpawned { pid: 7, tty_name: None };
                        write_frame(&mut agent, &Frame::Response { id, res }, codec).unwrap();
                    }
                    Frame::Request { op: Request::ProcSignal { signal, .. }, .. } => heard.send(signal).unwrap(),
                    _ => {}
                }
            }
        });
        let (reader, link) = (ours.try_clone().unwrap(), Link::socket(&ours).unwrap());
        let conn = RemoteConn::from_streams("k".into(), "test".into(), reader, ours, link, Duration::from_secs(5), std::sync::Arc::new(|_| {})).unwrap();
        let launch = Launch { program: "p".into(), args: vec![], cwd: "/".into(), env: vec![], pty: None, separate_stderr: false };
        let bridge = conn.spawn_process(launch, &mut || false).unwrap();
        let mut vm = crate::Vm::new();
        vm.install_lisp_prelude().unwrap();
        let mut cx = Leaf::new(&mut vm);
        let remote = process(&mut cx, "far");
        let real = cx.intern("real");
        cx.process_mut(remote).set(Slot::Type, real);
        assert!(cx.attach_remote_bridge(remote, bridge, false, Value::NIL).is_ok());
        vm.eval_source(r#"(progn (stop-process "far") (continue-process "far"))"#).unwrap();
        let sent = [(); 2].map(|()| signals.recv_timeout(Duration::from_secs(10)).unwrap());
        conn.close();
        agent.join().unwrap();
        assert_eq!(sent, [20, 18]);
    }

    #[test]
    fn process_bridge_does_not_reap_a_local_child_with_the_same_pid() -> std::io::Result<()> {
        let mut vm = crate::Vm::new();
        let mut cx = Leaf::new(&mut vm);
        let (local, pid) = waitable_child(&mut cx)?;
        // Newest first in process-alist, so the bridge gets the first look.
        let remote = attach_bridge(&mut cx, pid.cast_unsigned())?;
        cx.reap_children();
        assert_eq!(cx.process_exit_status(local).ok(), Some(Value::expect_fixnum(37)));
        assert_eq!(cx.process_numeric(remote, "pid").ok(), Some(Value::expect_fixnum(pid)));
        assert_eq!(cx.process_numeric(remote, "alive").ok(), Some(Value::TRUE));
        assert_eq!(cx.process_numeric(remote, "raw-status-new").ok(), Some(Value::NIL));
        assert!(cx.process_read_done(remote, 0, 0).is_ok());
        assert_eq!(cx.process_numeric(remote, "alive").ok(), Some(Value::NIL));
        // Nobody told how it ended, so it did not end well.
        assert_eq!(cx.process_exit_status(remote).ok(), Some(Value::expect_fixnum(255)));
        assert!(cx.channel(remote).is_none());
        Ok(())
    }

    #[test]
    fn process_read_errors_preserve_only_the_local_child_for_reaping() -> std::io::Result<()> {
        let mut vm = crate::Vm::new();
        let mut cx = Leaf::new(&mut vm);
        let (local, pid) = waitable_child(&mut cx)?;
        let remote = attach_bridge(&mut cx, pid.cast_unsigned())?;
        for proc in [local, remote] {
            assert!(cx.process_read_done(proc, -1, i64::from(libc::EBADF)).is_ok());
            assert!(cx.channel(proc).is_none());
        }
        cx.reap_children();
        assert_eq!(cx.process_exit_status(local).ok(), Some(Value::expect_fixnum(37)));
        assert_eq!(cx.process_exit_status(remote).ok(), Some(Value::expect_fixnum(256)));
        Ok(())
    }

    /// The VM's end hangs up each child it still owns, one with no pidfd or
    /// no channel left included, and never a pid it already reaped.
    #[test]
    fn a_dropped_vm_hangs_up_the_children_it_has_not_reaped() -> std::io::Result<()> {
        let mut vm = crate::Vm::new();
        let mut cx = Leaf::new(&mut vm);
        let (reaped, gone) = waitable_child(&mut cx)?;
        cx.reap_children();
        assert_eq!((cx.local_child(reaped), cx.vm.subprocesses.children.contains_key(&gone)), (None, false));
        let live = process(&mut cx, "live");
        let argv = [b"/bin/sleep".to_vec(), b"60".to_vec()];
        assert!(cx.process_spawn(live, &argv, &[], b"/", Value::NIL).is_ok());
        let Some(pid) = cx.local_child(live) else { panic!("missing local child") };
        cx.vm.subprocesses.children.insert(pid, None);
        assert!(cx.process_read_done(live, -1, i64::from(libc::EBADF)).is_ok());
        assert!(cx.channel(live).is_none() && cx.local_child(live) == Some(pid));
        drop(vm);
        let deadline = Instant::now() + Duration::from_secs(10);
        while sp::child_exited(pid).is_ok() {
            assert!(Instant::now() < deadline, "the child outlived its VM unreaped");
            std::thread::sleep(Duration::from_millis(1));
        }
        Ok(())
    }
}
