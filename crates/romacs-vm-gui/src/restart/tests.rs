use super::*;
use super::unit::{Property, said, settled};

fn example() -> Json {
    json!({"server": "s", "image": "/i/a.image", "keep": "/r/a.image", "record": "/r/a.json",
           "old": {"pid": 7, "exe": "/old/romacs-vm-gui", "flags": ["--loadup"]},
           "target": {"exe": "/new/romacs-vm-gui", "flags": ["--loadup"], "set": {"ROMACS_RUNTIME_ROOT": "/new"},
                      "unset": ["ROMACS_LISP_DIR"]},
           "deadlines": {"ready": 5}})
}

#[test]
fn a_plan_reads_its_sides_and_deadlines() {
    let plan = plan(&example()).unwrap();
    assert_eq!(plan.old_pid, 7);
    assert_eq!(plan.target.set, [("ROMACS_RUNTIME_ROOT".to_owned(), "/new".to_owned())]);
    assert_eq!(plan.target.unset, ["ROMACS_LISP_DIR"]);
    assert_eq!(plan.old.exe, Path::new("/old/romacs-vm-gui"));
    assert_eq!((plan.ready, plan.start), (Duration::from_secs(5), Duration::from_mins(3)));
    let mut bad = example();
    bad["old"]["pid"] = json!(null);
    assert!(super::plan(&bad).is_err());
}

#[test]
fn a_session_is_up_when_it_is_the_build_with_a_window_and_its_init_and_no_failed_restore() {
    let exe = std::env::current_exe().unwrap();
    let side = Side { exe: exe.clone(), flags: vec![], set: vec![], unset: vec![] };
    let up = json!({"exe": exe, "window": true, "init": true, "restore": "done"});
    assert_eq!(missing(&up, &side), None);
    let other = Side { exe: PathBuf::from("/nonexistent/romacs-vm-gui"), ..side.clone() };
    assert!(missing(&up, &other).unwrap().starts_with("identity"));
    let mut no_window = up.clone();
    no_window["window"] = json!(false);
    assert!(missing(&no_window, &side).unwrap().starts_with("window"));
    let mut pending = up.clone();
    // A restore going on: up, it goes on behind the progress bar.
    pending["restore"] = json!("running");
    assert_eq!(missing(&pending, &side), None);
    let mut failed = up;
    failed["restore"] = json!("failed");
    failed["restoreError"] = json!("Not a usable session image");
    assert_eq!(missing(&failed, &side).unwrap(), "restore: failed: Not a usable session image");
}

#[test]
fn what_up_waits_for_is_noted_each_time_it_changes() {
    let exe = std::env::current_exe().unwrap();
    let side = Side { exe: exe.clone(), flags: vec![], set: vec![], unset: vec![] };
    let answer = |health: Json| Ok((0, format!("{:?}", health.to_string())));
    let up = json!({"pid": 9, "exe": exe, "window": true, "init": true, "restore": "running"});
    let quick = Duration::from_millis(50);
    let mut no_init = up.clone();
    no_init["init"] = json!(false);
    let answers: Vec<(Answer, Duration)> = vec![
        (Err(Silence::Late(Duration::from_secs(30))), Duration::from_secs(30)),
        (Ok((1, "no server listens".into())), quick),
        (Ok((1, "no server listens".into())), quick),
        (answer(json!({"pid": 9, "exe": exe, "window": false})), quick),
        (answer(no_init.clone()), quick),
        (answer(no_init), Duration::from_millis(1500)),
        (answer(up.clone()), Duration::from_millis(1500)),
        (answer(up.clone()), Duration::from_millis(2500)),
        (answer(up.clone()), quick),
    ];
    let mut notes: Vec<String> = vec![];
    for (answer, took) in answers {
        let (health, why) = assess(answer, took, &side);
        match why {
            Some(why) if new_reason(notes.last().map(String::as_str), &why) => notes.push(why),
            Some(_) => {}
            None => assert_eq!(health.unwrap()["pid"], json!(9), "an up answer is the session's"),
        }
    }
    let kinds: Vec<&str> = notes.iter().map(|n| n.split_once(':').unwrap().0).collect();
    assert_eq!(kinds, ["no answer", "client", "window", "init", "answer"]);
    assert_eq!(notes[4], "answer: slower than 1 s: 1.5 s");
    let slow = waiting(&notes[4], Duration::from_millis(1500), Some(up.clone()));
    assert_eq!((slow["health"]["restore"].as_str(), slow["took"].as_f64()), (Some("running"), Some(1.5)), "a slow answer says what it answered");
    assert!(waiting("no answer: no answer within 30s", Duration::from_secs(30), None).get("health").is_none());
}

/// A failed target's inspect reply, read: a fresh one names its stack;
/// a busy one says its snapshot is older; none says why.
#[test]
fn an_inspection_says_what_the_target_ran() {
    let fresh = r#"{"v":1,"status":"ok","generation":7,"age_ms":3,"snapshot":{"frames":[{"fn":"romacs-agent--drain","args":"x"},{"fn":{"type":"function"}},{"fn":"timer-event-handler"}],"depth":3}}"#;
    let said = inspection(&format!("{fresh}\n"));
    assert_eq!(said["status"], "ok");
    assert_eq!((said["generation"].as_u64(), said["age_ms"].as_u64(), said["depth"].as_u64()), (Some(7), Some(3), Some(3)));
    assert_eq!(said["frames"], json!(["romacs-agent--drain", "<function>", "timer-event-handler"]));
    let busy = r#"{"v":1,"status":"busy","detail":"no safe point","generation":2,"age_ms":290000,"snapshot":{"frames":[{"fn":"string-match"}],"depth":1}}"#;
    let said = inspection(busy);
    assert_eq!((said["status"].as_str(), said["age_ms"].as_u64()), (Some("busy"), Some(290_000)), "a busy reply's snapshot is an older one");
    let deep = json!({"status": "ok", "snapshot": {"frames": vec![json!({"fn": "f"}); 40]}}).to_string();
    assert_eq!(inspection(&deep)["frames"].as_array().unwrap().len(), INSPECT_FRAMES);
    assert!(inspection("romacs-mcp: Connection refused").get("error").is_some());
}

/// A reply past a pipe's 64 KiB comes back whole and at once: the
/// child's output is read while it runs, not once it ends.
#[test]
fn a_large_reply_is_read_while_the_client_writes_it() {
    let mut command = std::process::Command::new("sh");
    command.args(["-c", r#"printf '{"v":1,"status":"ok","generation":1,"age_ms":0,"snapshot":{"depth":0,"frames":[],"pad":"'
                               head -c 72000 /dev/zero | tr '\0' a; printf '"}}\n'"#]);
    let begun = Instant::now();
    let (code, out) = run(command, Duration::from_secs(10)).unwrap();
    assert!(begun.elapsed() < Duration::from_secs(5), "took {:?}", begun.elapsed());
    assert_eq!(code, 0);
    assert!(out.len() > 72_000, "{} bytes", out.len());
    assert_eq!(inspection(&out)["status"], "ok");
}

/// The supervisor may observe a session's exit but cannot reap it.
/// Keep a process alive with a pipe until the first deadline has passed.
#[cfg(target_os = "linux")]
#[test]
fn a_session_wait_distinguishes_timeout_from_exit_without_reaping() {
    let mut child = std::process::Command::new("sh").args(["-c", "read line || exit 17"])
        .stdin(std::process::Stdio::piped()).spawn().unwrap();
    let pid = child.id();
    let early = wait_exit(pid, Duration::from_millis(10));
    drop(child.stdin.take());
    let ended = wait_exit(pid, Duration::from_secs(3));
    assert_eq!(child.wait().unwrap().code(), Some(17));
    assert!(!early);
    assert!(ended);
}

/// A client that never answers is killed and reaped at its limit; one
/// whose descendant holds its streams open is done when it ends, its
/// output what it wrote by then.
#[test]
fn a_hung_client_is_killed_at_its_limit() {
    let mut hung = std::process::Command::new("sh");
    hung.args(["-c", "echo started; exec sleep 30"]);
    let begun = Instant::now();
    assert_eq!(run(hung, Duration::from_millis(300)), Err(Silence::Late(Duration::from_millis(300))));
    assert!(begun.elapsed() < Duration::from_secs(3), "took {:?}", begun.elapsed());
    let mut held = std::process::Command::new("sh");
    held.args(["-c", "sleep 10 & echo done"]);
    let begun = Instant::now();
    assert_eq!(run(held, Duration::from_secs(30)), Ok((0, "done\n".into())), "what it wrote, kept");
    assert!(begun.elapsed() < Duration::from_secs(5), "took {:?}", begun.elapsed());
}

/// A user manager that does not answer in time is no missing one, whose
/// unit is settled: nothing is known of the unit yet.
#[test]
fn a_silent_user_manager_is_not_a_missing_one() {
    let state = |script: &str| {
        let mut command = std::process::Command::new("sh");
        command.args(["-c", script]);
        said(run(command, Duration::from_millis(300)))
    };
    let begun = Instant::now();
    let silent = state("exec sleep 30");
    assert!(begun.elapsed() < Duration::from_secs(5), "took {:?}", begun.elapsed());
    assert_eq!(silent, Property::Unanswered);
    assert!(!settled(&silent));
    let missing = said(run(std::process::Command::new("/nonexistent/systemctl"), Duration::from_secs(5)));
    assert_eq!((&missing, &state("echo no bus >&2; exit 1")), (&Property::NoManager, &Property::NoManager));
    assert!(settled(&missing));
    let said = |state: &str| said(Ok((0, format!("{state}\na warning\n"))));
    assert_eq!(said("active"), Property::Is("active".into()));
    assert!(!settled(&said("deactivating")));
    assert!(settled(&said("inactive")) && settled(&said("")), "ended, or no such unit");
}

/// macOS sockets need a larger send buffer to hold more than two turns.
#[cfg(target_os = "macos")]
fn roomy(writer: &std::os::unix::net::UnixStream) {
    rustix::net::sockopt::set_socket_send_buffer_size(writer, 256 << 10).unwrap();
}

#[cfg(target_os = "linux")]
fn roomy(_writer: &std::os::unix::net::UnixStream) {}

/// One turn reads a pipe's worth at most, however much more is there:
/// the other stream, the child's end and the deadline come round.
#[test]
fn a_turn_reads_a_pipes_worth_at_most() {
    use std::io::Write;
    let (mut writer, reader) = std::os::unix::net::UnixStream::pair().unwrap();
    writer.set_nonblocking(true).unwrap();
    roomy(&writer);
    let mut written = 0;
    while let Ok(n) = writer.write(&[b'y'; 4096]) { written += n; }
    assert!(written > 64 << 10, "only {written} bytes fit");
    let mut stream = Stream::new(reader).unwrap();
    assert_eq!(stream.take(TURN), TURN, "one turn");
    assert_eq!(stream.kept.len(), TURN);
    stream.take(TURN);
    assert_eq!(stream.kept.len(), (128 << 10).min(written));
    assert!(stream.open);
}

/// Once the child ended, all its stream holds is read, past a turn,
/// and nothing written after: a writer going on is not read to its end.
#[test]
fn an_ended_childs_stream_is_read_to_what_it_held() {
    use std::io::Write;
    let (mut writer, reader) = std::os::unix::net::UnixStream::pair().unwrap();
    writer.set_nonblocking(true).unwrap();
    roomy(&writer);
    let mut written = 0;
    while let Ok(n) = writer.write(&[b'y'; 4096]) { written += n; }
    assert!(written > 2 * TURN, "only {written} bytes fit");
    let mut stream = Stream::new(reader).unwrap();
    stream.finish();
    assert_eq!(stream.kept.len(), written, "all it held, past a turn");
    writer.write_all(b"after").unwrap();
    stream.kept.clear();
    stream.finish();
    assert_eq!(stream.kept, b"after");
}

/// The bytes a descendant writes after the count was read stay unread,
/// however soon after they come.
#[test]
fn an_ended_childs_stream_is_read_to_its_count_and_no_further() {
    use std::io::Write;
    let (mut writer, reader) = std::os::unix::net::UnixStream::pair().unwrap();
    writer.write_all(b"the reply").unwrap();
    writer.write_all(b"and more!").unwrap();
    let mut stream = Stream::new(reader).unwrap();
    stream.finish_to(9);
    assert_eq!(stream.kept, b"the reply");
    assert_eq!(stream.take(TURN), 9, "the later bytes left unread");
    assert_eq!(&stream.kept[9..], b"and more!");
}

/// A client's >3*TURN reply is read whole (enlarging the pipe on Linux when permitted).
#[test]
fn a_reply_queued_in_an_enlarged_pipe_is_read_whole() {
    let mut command = std::process::Command::new("python3");
    command.args(["-I", "-c", concat!(
        "import errno, fcntl, sys\n",
        "try:\n    fcntl.fcntl(1, 1031, 262144)\n",
        "except OSError as e:\n    if e.errno != errno.EPERM and sys.platform == 'linux': raise\n",
        "sys.stdout.buffer.write(b'a' * 196608 + b'END'); sys.stdout.buffer.flush()",
    )]);
    let (code, out) = run(command, Duration::from_secs(10)).unwrap();
    assert_eq!((code, out.len(), out.ends_with("aEND")), (0, 196_611, true));
}

/// A client writing without end meets its deadline all the same; a
/// descendant writing without end after the client ended is not read
/// to its end.
#[test]
fn endless_output_keeps_no_deadline_or_end_waiting() {
    let mut endless = std::process::Command::new("sh");
    endless.args(["-c", "exec yes"]);
    let begun = Instant::now();
    assert_eq!(run(endless, Duration::from_millis(150)), Err(Silence::Late(Duration::from_millis(150))));
    assert!(begun.elapsed() < Duration::from_millis(500), "took {:?}", begun.elapsed());
    let mut writing = std::process::Command::new("sh");
    writing.args(["-c", "yes >&2 & echo done"]);
    let begun = Instant::now();
    let (code, out) = run(writing, Duration::from_secs(10)).unwrap();
    assert!(begun.elapsed() < Duration::from_millis(200), "took {:?}", begun.elapsed());
    assert_eq!(code, 0);
    assert!(out.starts_with("done\n"), "{:?}", &out[..out.len().min(20)]);
}

/// A reply is kept whole and private, over a link without following it.
#[test]
fn a_reply_is_kept_private_and_whole() {
    use std::os::unix::fs::PermissionsExt;
    let dir = std::env::temp_dir().join(format!("romacs-restart-keep-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let (keep, target) = (dir.join("r1.inspect.json"), dir.join("elsewhere"));
    std::fs::write(&target, "untouched").unwrap();
    std::os::unix::fs::symlink(&target, &keep).unwrap();
    std::os::unix::fs::symlink(&target, keep.with_extension("json.tmp")).unwrap();
    keep_private(&keep, "{\"v\":1}\n").unwrap();
    assert_eq!(std::fs::read_to_string(&keep).unwrap(), "{\"v\":1}\n");
    assert_eq!(std::fs::read_to_string(&target).unwrap(), "untouched", "no link followed");
    assert_eq!(std::fs::symlink_metadata(&keep).unwrap().permissions().mode() & 0o777, 0o600);
    assert!(!keep.with_extension("json.tmp").exists());
    assert!(keep_private(&dir.join("no/such/dir.json"), "x").is_err());
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn a_server_is_found_by_its_name_and_image_alone() {
    let args = b"romacs\0--serve\0work\0--restore\0/a b.image";
    assert!(serves_image(args, "work", "/a b.image"));
    assert!(!serves_image(args, "work", "b.image"));
    assert!(!serves_image(args, "other", "/a b.image"));
    assert_eq!(server_pid("no-such-server", Path::new("/no/such.image")), None);
}

#[test]
fn a_printed_lisp_string_reads_back() {
    assert_eq!(lisp_string(r#""{\"pid\":1,\"a\\\\b\":true}""#).as_deref(), Some(r#"{"pid":1,"a\\b":true}"#));
    assert_eq!(lisp_string("nil"), None);
}

/// A notice's texts are whole arguments after `--`: what a failure says is
/// never read as an option or as `AppleScript`.
#[test]
fn a_notice_passes_its_texts_as_arguments() {
    let (title, body) = ("Romacs restart failed", "-e \"quoted\" & do shell script\nRecord: /r/a.json");
    let command = notice(title, body);
    let args: Vec<_> = command.get_args().map(|arg| arg.to_str().unwrap()).collect();
    let program = if cfg!(target_os = "macos") { "/usr/bin/osascript" } else { "notify-send" };
    assert_eq!(command.get_program(), program);
    assert_eq!(args[args.len() - 3..], ["--", title, body]);
    assert!(args[..args.len() - 3].iter().all(|arg| !arg.contains("quoted")));
}

/// A restart in a directory of its own, both sides one script as the
/// client: asked to start, it runs SERVER with the arguments a server
/// has, its pid in `pid`; asked for its health, it answers with `health`.
struct Staged { dir: PathBuf, plan: Json }

impl Staged {
    fn new(name: &str, server: &str, old_pid: u32) -> Self {
        use std::os::unix::fs::PermissionsExt;
        let id = format!("{name}-{}", std::process::id());
        let dir = std::env::temp_dir().join(format!("romacs-restart-{id}"));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let exe = dir.join("client");
        let script = format!("#!/bin/sh\ncd {}\necho \"$@\" >>asked\ncase \"$*\" in\n\
                              *--restore*) for image; do :; done; {server} ;;\n*) [ -e health ] && cat health ;;\nesac\n", dir.display());
        std::fs::write(&exe, script).unwrap();
        std::fs::set_permissions(&exe, std::fs::Permissions::from_mode(0o700)).unwrap();
        let side = json!({"exe": exe, "flags": [], "set": {}, "unset": []});
        let mut old = side.clone();
        old["pid"] = json!(old_pid);
        let plan = json!({"server": id, "image": dir.join("r1.image"), "keep": dir.join("r1.keep"),
                          "record": dir.join("r1.json"), "old": old, "target": side,
                          "deadlines": {"exit": 5, "start": 1, "ready": 2}});
        std::fs::write(dir.join("r1.plan.json"), plan.to_string()).unwrap();
        Staged { dir, plan }
    }

    /// The health the script answers: process PID, which runs EXE.
    fn answers(&self, pid: u32, exe: &str) {
        let health = json!({"pid": pid, "exe": exe, "window": true, "init": true, "restore": "done"}).to_string();
        std::fs::write(self.dir.join("health"), format!("{health:?}\n")).unwrap();
    }

    fn supervise(&self) -> i32 { supervise(&["--restart-supervise".into(), self.dir.join("r1.plan.json").display().to_string()]) }
    fn read(&self, name: &str) -> String { std::fs::read_to_string(self.dir.join(name)).unwrap_or_default() }
    fn record(&self) -> Json { serde_json::from_str(&self.read("r1.json")).unwrap() }
}

impl Drop for Staged {
    fn drop(&mut self) { let _ = std::fs::remove_dir_all(&self.dir); }
}

/// A child that is killed and reaped however its test ends.
struct Running(std::process::Child);

impl Running {
    fn new() -> Self { Running(std::process::Command::new("sleep").arg("60").spawn().unwrap()) }
    /// SCRIPT with ARGS, once it has said `ready`: its arguments show in the
    /// process table only some time after `spawn` returns.
    fn speaking(script: &str, args: &[&str]) -> Self {
        let mut child = std::process::Command::new("sh").args(["-c", script]).args(args)
            .stdin(std::process::Stdio::piped()).stdout(std::process::Stdio::piped()).spawn().unwrap();
        std::io::Read::read_exact(child.stdout.as_mut().unwrap(), &mut [0; 6]).unwrap();
        Running(child)
    }
    fn ended() -> u32 {
        let mut child = std::process::Command::new("true").spawn().unwrap();
        child.wait().unwrap();
        child.id()
    }
    fn goes_on(&mut self) -> bool { self.0.try_wait().unwrap().is_none() }
}

impl Drop for Running {
    fn drop(&mut self) { let _ = self.0.kill(); let _ = self.0.wait(); }
}

/// A session that took its restart back, a C-g as the supervisor started,
/// is neither ended past the deadline nor followed by another, and the
/// supervisor does not stay till then.
#[test]
fn a_withdrawn_restart_leaves_the_session_alone() {
    let mut session = Running::new();
    let staged = Staged::new("withdrawn", "exit 1", session.0.id());
    let withdraw = std::thread::spawn({
        let file = staged.dir.join("r1.plan.json");
        move || { std::thread::sleep(Duration::from_millis(300)); std::fs::remove_file(file).unwrap(); }
    });
    let begun = Instant::now();
    let code = staged.supervise();
    withdraw.join().unwrap();
    assert!(session.goes_on(), "the session that took it back was ended");
    assert_eq!(staged.read("asked"), "", "a build was started");
    assert_eq!((code, staged.record()["state"].as_str()), (0, Some("withdrawn")));
    assert!(begun.elapsed() < Duration::from_secs(4));
}

/// The server was restarted into another build before the supervisor of
/// the restart before had judged it: that session goes on, nothing is
/// rolled back over it, and it is told, for the one that asked.
#[test]
fn a_restart_stands_down_before_another_session() {
    let mut newer = Running::new();
    let staged = Staged::new("elsewhere", "exit 0", Running::ended());
    staged.answers(newer.0.id(), "/newer/romacs-vm-gui");
    std::fs::write(staged.dir.join("r1.keep"), "text").unwrap();
    let begun = Instant::now();
    let code = staged.supervise();
    assert!(newer.goes_on(), "the newer session was ended");
    assert_eq!(staged.read("r1.keep"), "text", "the text may be nowhere else");
    let (record, asked) = (staged.record(), staged.read("asked"));
    assert_eq!((code, record["verdict"].as_str()), (0, Some("superseded")));
    assert!(record["failed"].as_str().unwrap().contains(&format!("process {}", newer.0.id())), "{record}");
    assert!(!asked.contains("r1.keep"), "rolled back: {asked}");
    assert!(asked.lines().last().unwrap().contains("romacs-restart-verdict"), "not told: {asked}");
    assert!(begun.elapsed() < Duration::from_secs(plan(&staged.plan).unwrap().ready.as_secs() + 5));
}

/// The target it started is ended whether it answers as a wrong program
/// or does not answer, and nothing else is.
#[test]
fn a_failed_target_is_ended() {
    for answers in [true, false] {
        let started = "sh -c 'echo $$ >pid; exec sh -c \"sleep 20; :\" x --serve \"$1\" --restore \"$2\"' x \"$2\" \"$image\" >/dev/null 2>&1 &\n\
                       while [ ! -s pid ]; do sleep 0.01; done";
        let staged = Staged::new(if answers { "wrong" } else { "hung" }, started, 0);
        let (plan, mut record) = (plan(&staged.plan).unwrap(), Record::begin(staged.dir.join("r1.json"), json!({})));
        let answering = std::thread::spawn({
            let staged = Staged { dir: staged.dir.clone(), plan: Json::Null };
            move || {
                while answers && staged.read("pid").trim().is_empty() { std::thread::sleep(Duration::from_millis(10)); }
                if answers { staged.answers(staged.read("pid").trim().parse().unwrap(), "/wrong/program"); }
                std::mem::forget(staged);
            }
        });
        let Outcome::Failed(why) = attempt(&plan, &plan.target, &plan.image, "target", &mut record) else { panic!("not failed") };
        answering.join().unwrap();
        let pid = staged.read("pid").trim().parse().unwrap();
        assert!(alive(pid), "the target ended by itself");
        assert_eq!(why.starts_with("identity"), answers, "{why}");
        give_up(&plan, &mut record, &why);
        assert!(!alive(pid), "the target goes on");
    }
}

/// The copy of the image a rollback restores goes once the target is
/// verified, the image itself, which its restore may still read, does not;
/// after a rollback it stays. The record is as private as the plan.
#[test]
fn the_kept_image_goes_once_nothing_rolls_back() {
    use std::os::unix::fs::PermissionsExt;
    for (starts, verdict) in [("r1.image", "verified"), ("r1.keep", "rolled-back")] {
        let server = format!("case $image in *{starts}) sh -c 'echo $$ >pid; exec sh -c \"sleep 20; :\" x --serve \"$1\" --restore \"$2\"' x \"$2\" \"$image\" >/dev/null 2>&1 &\n\
                              while [ ! -s pid ]; do sleep 0.01; done ;; *) exit 1 ;; esac");
        let staged = Staged::new(verdict, &server, Running::ended());
        for file in ["r1.image", "r1.keep"] { std::fs::write(staged.dir.join(file), "text").unwrap(); }
        let answering = std::thread::spawn({
            let staged = std::mem::ManuallyDrop::new(Staged { dir: staged.dir.clone(), plan: Json::Null });
            move || {
                while staged.read("pid").trim().is_empty() { std::thread::sleep(Duration::from_millis(10)); }
                staged.answers(staged.read("pid").trim().parse().unwrap(), staged.dir.join("client").to_str().unwrap());
            }
        });
        let code = staged.supervise();
        answering.join().unwrap();
        signal(staged.read("pid").trim().parse().unwrap(), rustix::process::Signal::KILL);
        let record = staged.record();
        assert_eq!((code, record["verdict"].as_str()), (0, Some(verdict)), "{record}");
        assert_eq!(staged.read("r1.image"), "text");
        assert_eq!(staged.dir.join("r1.keep").exists(), verdict != "verified");
        assert_eq!(std::fs::metadata(staged.dir.join("r1.json")).unwrap().permissions().mode() & 0o777, 0o600);
    }
}

/// Another session of the target's own build serves, a launcher's: that is
/// the restart verified, but it may not have restored the image, so the
/// copy stays.
#[test]
fn the_kept_image_stays_when_another_session_serves() {
    let mut other = Running::new();
    let staged = Staged::new("same-build", "exit 0", Running::ended());
    staged.answers(other.0.id(), staged.dir.join("client").to_str().unwrap());
    std::fs::write(staged.dir.join("r1.keep"), "text").unwrap();
    let code = staged.supervise();
    assert!(other.goes_on(), "the other session was ended");
    let record = staged.record();
    assert_eq!((code, record["verdict"].as_str()), (0, Some("verified")), "{record}");
    assert_eq!(staged.read("r1.keep"), "text", "the text may be nowhere else");
}

/// What a session that did not end answers is no start's, even as the same
/// build: neither the old one's for the target, nor the target's for its
/// rollback. That start failed, and is waited for no longer.
#[test]
fn a_session_that_did_not_end_answers_for_no_start() {
    let mut left = Running::new();
    let staged = Staged::new("left", "exit 0", Running::ended());
    staged.answers(left.0.id(), staged.dir.join("client").to_str().unwrap());
    let mut plan = plan(&staged.plan).unwrap();
    plan.ready = Duration::from_mins(1);
    let mut record = Record::begin(staged.dir.join("r1.json"), json!({}));
    record.left.push(left.0.id());
    let begun = Instant::now();
    for (side, image) in [(&plan.target, &plan.image), (&plan.old, &plan.keep)] {
        let Outcome::Failed(why) = attempt(&plan, side, image, "start", &mut record) else { panic!("not failed") };
        assert!(why.starts_with("identity") && why.contains(&left.0.id().to_string()), "{why}");
    }
    assert!(begun.elapsed() < Duration::from_secs(30), "took {:?}", begun.elapsed());
    assert!(left.goes_on(), "an attempt ends no process");
}

/// A target that showed only once it was given up, as its unit's start was
/// still pending then: its answers are not its rollback's, which restored
/// the kept image, even as the same build.
#[test]
fn a_target_that_came_late_is_not_its_rollback() {
    let staged = Staged::new("late", "exit 0", Running::ended());
    let plan = plan(&staged.plan).unwrap();
    let mut late = Running::speaking("echo ready; read line", &["x", "--serve", &plan.server, "--restore", plan.image.to_str().unwrap()]);
    staged.answers(late.0.id(), staged.dir.join("client").to_str().unwrap());
    let mut record = Record::begin(staged.dir.join("r1.json"), json!({}));
    let outcome = attempt(&plan, &plan.old, &plan.keep, "rollback", &mut record);
    assert!(matches!(&outcome, Outcome::Failed(why) if why.starts_with("identity")), "{outcome:?}");
    assert!(record.left.is_empty() && late.goes_on());
    assert_eq!(attempt(&plan, &plan.target, &plan.image, "target", &mut record), Outcome::Up { own: true }, "its own start takes it");
}

/// The old session ended, and another's server was given its number: that
/// one serves, as any other session does.
#[test]
fn a_server_given_the_old_sessions_number_is_not_the_old_session() {
    let other = Running::new();
    let staged = Staged::new("number", "exit 0", other.0.id());
    let plan = plan(&staged.plan).unwrap();
    let mut record = Record::begin(staged.dir.join("r1.json"), json!({}));
    staged.answers(other.0.id(), staged.dir.join("client").to_str().unwrap());
    assert_eq!(attempt(&plan, &plan.target, &plan.image, "target", &mut record), Outcome::Up { own: false });
    staged.answers(other.0.id(), "/newer/romacs-vm-gui");
    assert!(matches!(attempt(&plan, &plan.target, &plan.image, "target", &mut record), Outcome::Elsewhere(_)));
}

/// A session is told once it says so: a build without the command answers
/// nil, and its client ends well.
#[test]
fn a_session_without_the_verdict_command_is_not_told() {
    let staged = Staged::new("told", "exit 0", 0);
    let plan = plan(&staged.plan).unwrap();
    let mut record = Record::begin(staged.dir.join("r1.json"), json!({}));
    std::fs::write(staged.dir.join("health"), "a warning\nt\n").unwrap();
    tell(&plan.old, &plan.server, &mut record);
    assert!(record.json.get("untold").is_none(), "{}", record.json);
    std::fs::write(staged.dir.join("health"), "nil\n").unwrap();
    tell(&plan.old, &plan.server, &mut record);
    assert_eq!(staged.record()["untold"], "the client ended with 0: nil");
}

/// A process that takes no TERM is killed, and gone when that is said.
#[test]
fn a_process_that_ignores_its_termination_is_killed() {
    let mut stubborn = Running::speaking("trap '' TERM; echo ready; read line", &[]);
    assert!(end(stubborn.0.id(), Duration::from_millis(100)));
    assert!(!stubborn.goes_on());
}

/// A record that cannot be written, and a session that cannot be told,
/// stop no restart, and neither is lost.
#[test]
fn an_unwritable_record_stops_no_restart() {
    let other = Running::new();
    let staged = Staged::new("unwritable", "exit 0", Running::ended());
    staged.answers(other.0.id(), staged.dir.join("client").to_str().unwrap());
    let plan = plan(&staged.plan).unwrap();
    let mut record = Record::begin(staged.dir.join("absent/r1.json"), json!({}));
    assert_eq!(restart(&plan, &staged.dir.join("r1.plan.json"), &mut record), 0);
    assert_eq!(record.json["verdict"], "verified");
    assert!(record.unwritten.as_ref().unwrap().contains("absent/r1.json"), "{:?}", record.unwritten);
    // The directory is there again: the whole record is, too.
    std::fs::create_dir(staged.dir.join("absent")).unwrap();
    std::fs::remove_file(staged.dir.join("health")).unwrap();
    tell(&plan.target, &plan.server, &mut record);
    assert_eq!(record.unwritten, None);
    let written: Json = serde_json::from_str(&staged.read("absent/r1.json")).unwrap();
    assert_eq!((&written["verdict"], &written["untold"]), (&json!("verified"), &json!("the client ended with 1: ")));
}
