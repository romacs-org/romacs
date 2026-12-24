//! Subprocesses against pinned GNU (process.c, callproc.c): process objects
//! and their accessors, make-process with pipes and a pty, pipe processes as
//! stderr, filters, sentinels and their default insertion (decoded output into
//! a unibyte buffer as bytes, as a filter's own insert), call-process and
//! call-process-region destinations and statuses, signals, and loopback
//! network servers and clients (blocking and :nowait), decoding carried
//! across reads, waits for children that already exited, sleep-for's
//! deadline and reaping after the VM is gone. Every case starts its own
//! children and waits for them with accept-process-output; none sleeps to
//! synchronize. A child that must split its output across reads waits for a
//! line the test sends once the filter has seen the first part; a part has
//! a newline only at its end, since sh's printf may write before one.
#[path = "support/gnu_batch.rs"]
mod gnu_batch;
use romacs_vm::Vm;
use std::path::Path;
include!("support/eval.rs");
#[path = "support/gnu_lisp.rs"]
mod gnu_lisp;
use gnu_lisp::gnu_lisp;

/// The prologue both sides run: GNU's batch UTF-8 process coding, a wait
/// for a process to finish, whether its child has exited (Linux drops a
/// process's exe link once it is a zombie), and the chunks a filter sees
/// from a child that reads a line before each further part of its output.
const PROLOGUE: &str = r#"(progn
  (setq default-process-coding-system '(utf-8-unix . utf-8-unix))
  (defun romacs-test-wait (p)
    (while (memq (process-status p) '(run open listen connect stop))
      (accept-process-output p 1))
    (accept-process-output nil 0.01))
  (defun romacs-test-note (_p m) (setq romacs-test-events (cons m romacs-test-events)))
  (defun romacs-test-exited (p)
    (not (file-symlink-p (format "/proc/%d/exe" (process-id p)))))
  (defun romacs-test-chunks (command coding phases)
    (let* ((chunks nil)
           (p (make-process :name "chunks" :command (list "sh" "-c" command) :connection-type 'pipe
                            :coding coding :filter (lambda (_p s) (setq chunks (cons s chunks))))))
      (dotimes (i phases)
        (while (<= (length chunks) i) (accept-process-output p 1))
        (process-send-string p "go\n"))
      (romacs-test-wait p)
      (reverse chunks))))"#;

fn scratch(name: &str) -> std::path::PathBuf {
    std::env::temp_dir().join(format!("romacs-process-{name}-{}", std::process::id()))
}

/// A child starts with SIGXFSZ at its default although this session
/// inherited it ignored, however it is spawned: synchronously, on pipes or
/// on a pty.
// Linux's: it reads the ignored set from /proc.
#[cfg(target_os = "linux")]
#[test]
fn a_child_does_not_inherit_an_ignored_sigxfsz() {
    use std::io::Write;
    use std::process::{Command, Stdio};
    let form = r#"(let* ((read "printf '%s ' $(sed -n 's/^SigIgn://p' /proc/self/status)") (out "")
             (run #'(lambda (type)
               (let ((p (make-process :name "x" :command (list "/bin/sh" "-c" read) :connection-type type
                                      :filter #'(lambda (_p s) (setq out (concat out s))) :sentinel #'ignore)))
                 (while (memq (process-status p) '(run open)) (accept-process-output p 1))
                 (accept-process-output nil 0.01)))))
        (setq out (cdr (romacs--call-process-run (list "/bin/sh" "-c" read) process-environment "/" "/dev/null" 'pipe t t (cons nil nil))))
        (funcall run 'pipe)
        (funcall run 'pty)
        out)"#;
    let mut session = Command::new("sh").args(["-c", "trap '' XFSZ; exec \"$0\" --source", env!("CARGO_BIN_EXE_romacs-vm")])
        .stdin(Stdio::piped()).stdout(Stdio::piped()).spawn().unwrap();
    session.stdin.take().unwrap().write_all(form.as_bytes()).unwrap();
    let output = session.wait_with_output().unwrap();
    let text = String::from_utf8(output.stdout).unwrap();
    let ignored: Vec<u64> = text.trim().trim_matches('"').split_whitespace()
        .map(|mask| u64::from_str_radix(mask, 16).unwrap() >> (libc::SIGXFSZ - 1) & 1).collect();
    assert_eq!(ignored, [0, 0, 0], "{text}");
}

/// A busy VM with GNU's Lisp, the signal its host's input thread holds,
/// and a private scratch directory NAME.
fn busy_gnu_vm(name: &str) -> (Vm, std::sync::Arc<romacs_vm::QuitSignal>, std::path::PathBuf) {
    let mut vm = gnu_lisp(&[]);
    let base = scratch(name);
    std::fs::create_dir_all(&base).unwrap();
    let signal = std::sync::Arc::new(romacs_vm::QuitSignal::new());
    vm.share_quit_signal(signal.clone());
    vm.enter_busy();
    (vm, signal, base)
}

// The child observes its own pipe. The marker certifies the complete output
// was read, with no descriptor lookup or exec between that check and readiness.
const QUIT_OUTPUT_CHILD: &str = r"
import array, fcntl, pathlib, signal, sys, termios, time

if len(sys.argv) == 4:
    count = pathlib.Path(sys.argv[3])
    runs = int(count.read_text()) + 1 if count.exists() else 1
    count.write_text(str(runs))
    if runs != 1:
        sys.exit(0)

signal.signal(signal.SIGINT, signal.SIG_DFL)
signal.alarm(30)
sys.stdout.buffer.write(b'a' * int(sys.argv[2]))
sys.stdout.buffer.flush()
unread = array.array('i', [0])
while True:
    fcntl.ioctl(sys.stdout.fileno(), termios.FIONREAD, unread, True)
    if unread[0] == 0:
        break
    time.sleep(0.001)
pathlib.Path(sys.argv[1]).touch()
time.sleep(30)
";

/// C-g on SIGNAL when the child has published MARKER after its last output
/// was read, from another thread. Return the moment of the press.
fn press_once_drained(signal: &std::sync::Arc<romacs_vm::QuitSignal>, marker: &Path) -> std::thread::JoinHandle<std::time::Instant> {
    use std::time::{Duration, Instant};
    let (signal, marker) = (signal.clone(), marker.to_path_buf());
    std::thread::spawn(move || {
        let start = Instant::now();
        while !marker.exists() {
            assert!(start.elapsed() < Duration::from_mins(1), "the child never wrote its marker");
            std::thread::sleep(Duration::from_millis(1));
        }
        let pressed_at = Instant::now();
        assert!(signal.interrupt(), "a busy evaluator takes the press");
        pressed_at
    })
}

/// C-g during call-process's wait, once its child has written 128 KiB, all
/// of it read, and gone to sleep: the output read is in the buffer, the
/// whole of it here (callproc.c inserts only each full block it read, a
/// partial one lost to the quit: ledger VM2-CALLPROC-QUIT-OUTPUT). The call
/// must end within 100 ms of the press in a restored session.
#[test]
fn a_quit_in_call_process_keeps_the_output_read() {
    use romacs_vm::world::{arena, store};
    use std::time::{Duration, Instant};
    let (mut vm, signal, base) = busy_gnu_vm("quit");
    let marker = base.join("drained");
    let presser = press_once_drained(&signal, &marker);
    let value = vm.eval_source(&format!(r#"(progn (setq default-directory "/")
        (with-temp-buffer (let ((coding-system-for-read 'no-conversion))
          (list (condition-case nil (call-process "python3" nil t nil "-c" {QUIT_OUTPUT_CHILD:?} {:?} "131072") (quit 'quit)) (buffer-size)))))"#,
        marker.display().to_string()));
    let ended = Instant::now();
    let value = value.and_then(romacs_vm::Local::display);
    let pressed_at = presser.join().unwrap();
    std::fs::remove_dir_all(&base).unwrap();
    assert_eq!(value.as_deref(), Ok("(quit 131072)"));
    let latency = ended.saturating_duration_since(pressed_at);
    let restored = arena::restore_outcome() == arena::Restore::Mapped;
    if romacs_vm::host::one_test_process() && arena::serves_heap() && !store::disabled() {
        assert!(restored, "the latency trial requires a restored test world");
    }
    eprintln!("call-process after C-g: {latency:?} (world restored: {restored})");
    if restored {
        assert!(latency < Duration::from_millis(100), "the call ended {latency:?} after C-g");
    }
}

/// C-g during a call-process a macro's expansion runs, as `eval` compiles
/// the form that calls it, with output read: the quit is raised again as
/// C-g's once the output is inserted (`romacs--call-process-quit`), so the
/// expansion defers it to the call's reach (`quit_watched`), which raises it
/// without expanding the macro, and running its child, a second time. Lisp
/// the insertion runs may catch what it likes meanwhile, here a change hook
/// that throws to its own catch, or run a call-process of its own, or try
/// to raise a quit of its own with a forged token (a number), each of which
/// leaves the outer quit's token alone. A catch in the macro's cleanup
/// preserves the quit. An error escaping insertion replaces it, including
/// when the host is waiting for input. Only the first child writes and waits.
#[test]
fn a_quit_in_an_expansions_call_process_runs_its_child_once() {
    let (mut vm, signal, base) = busy_gnu_vm("expansion");
    let failure = r#"(lambda (&rest _) (error "insertion failed"))"#;
    let replaced = r#"(catch 'cleanup (throw 'cleanup nil)) (error "cleanup failed")"#;
    let cases = [
        ("nil", "", Ok("quit")),
        ("(lambda (&rest _) (catch 'a (throw 'a nil)))", "", Ok("quit")),
        ("(lambda (&rest _) (call-process \"true\" nil nil nil))", "", Ok("quit")),
        ("(lambda (&rest _) (dotimes (i 100) (condition-case nil (romacs--call-process-quit (1+ i)) (quit nil))))", "", Ok("quit")),
        ("nil", "(catch 'cleanup (throw 'cleanup nil))", Ok("quit")),
        (failure, "", Ok(r#"(error "insertion failed")"#)),
        (failure, "(catch 'cleanup (throw 'cleanup nil))", Err("insertion failed")),
        (failure, replaced, Ok(r#"(error "cleanup failed")"#)),
        (failure, replaced, Err("cleanup failed")),
        ("(lambda (&rest _) (romacs--call-process-retire (cons nil nil)))", "", Ok("quit")),
        ("(lambda (&rest _) (setq quit-flag t) (while t))", "", Ok("quit")),
    ];
    for (case, (hook, cleanup, expected)) in cases.into_iter().enumerate() {
        let dir = base.join(case.to_string());
        std::fs::create_dir_all(&dir).unwrap();
        let (marker, count) = (dir.join("drained"), dir.join("count"));
        let [marker_name, count_name] = [&marker, &count].map(|path| path.display().to_string());
        let call = format!(r#"(call-process "python3" nil t nil "-c" {QUIT_OUTPUT_CHILD:?} {marker_name:?} "4096" {count_name:?})"#);
        let body = if cleanup.is_empty() { call } else { format!("(unwind-protect {call} {cleanup})") };
        vm.eval_source(&format!(r#"(progn (setq default-directory "/")
            (defmacro quit-expansion-child ()
              (with-temp-buffer
                (when {hook} (add-hook 'after-change-functions {hook} nil t))
                (let ((coding-system-for-read 'no-conversion))
                  {body}))
              ''expanded))"#)).unwrap();
        let presser = press_once_drained(&signal, &marker);
        let form = "(eval '(list (quit-expansion-child)) t)";
        match expected {
            Ok(value) => {
                let result = eval_display(&mut vm, &format!("(condition-case err {form} (quit 'quit) (error err))"));
                assert_eq!(result.as_deref(), Ok(value), "hook {hook}, cleanup {cleanup}");
            }
            Err(message) => {
                assert!(vm.eval_as_wait(form).is_err_and(|e| e.contains(message)));
            }
        }
        presser.join().unwrap();
        let runs = std::fs::read_to_string(&count).unwrap();
        assert!(!vm.take_quit_key(), "hook {hook}, cleanup {cleanup}");
        assert_eq!(outstanding_quits(&mut vm).as_deref(), Ok("0"));
        assert_eq!(runs.trim(), "1", "hook {hook}, cleanup {cleanup}");
    }
    std::fs::remove_dir_all(&base).unwrap();
}

/// Without a quit, a failure inserting the child's output is an ordinary
/// expansion failure. Even retiring a look-alike token cannot change that.
#[test]
fn an_ordinary_insertion_error_retries_the_expansion() {
    let mut vm = gnu_lisp(&[]);
    vm.enter_busy();
    vm.eval_source(r#"(setq default-directory "/")
        (defvar rt-runs 0)
        (defmacro rt-insert ()
          (setq rt-runs (1+ rt-runs))
          (with-temp-buffer
            (add-hook 'after-change-functions (lambda (&rest _) (error "insertion failed")) nil t)
            (unwind-protect (call-process "printf" nil t nil "data")
              (romacs--call-process-retire (cons nil nil)))))"#).unwrap();
    let form = "(list (condition-case e (eval '(list (rt-insert)) t) (error e)) rt-runs)";
    assert_eq!(eval_display(&mut vm, form).as_deref(), Ok(r#"((error "insertion failed") 2)"#));
    // No wait issued a token, so the list was never initialized.
    let quits = vm.private_symbol("#:vm2-call-process-quits").unwrap().root();
    vm.declare_special_rooted("process-test-quits", &quits).unwrap();
    assert_eq!(eval_display(&mut vm, "(boundp process-test-quits)").as_deref(), Ok("nil"));
    assert!(!vm.take_quit_key());
}

/// Advice can return normally instead of raising the interrupted wait's
/// quit. Retiring its token must leave a subsequent ordinary error retryable.
#[test]
fn retiring_a_quit_on_normal_return_does_not_mark_a_later_error() {
    let (mut vm, signal, base) = busy_gnu_vm("normal-return");
    let (marker, count) = (base.join("drained"), base.join("count"));
    vm.eval_source(&format!(r#"(setq default-directory "/")
        (defvar rt-interrupted nil)
        (defun rt-status (result _token)
          (when (eq (car-safe (car-safe result)) 'quit) (setq rt-interrupted t))
          0)
        (advice-add 'romacs--call-process-status :override #'rt-status)
        (defmacro rt-normal ()
          (with-temp-buffer
            (call-process "python3" nil t nil "-c" {QUIT_OUTPUT_CHILD:?} {:?} "4096" {:?}))
          (error "ordinary"))"#, marker.display().to_string(), count.display().to_string())).unwrap();
    let presser = press_once_drained(&signal, &marker);
    let form = "(list (condition-case e (eval '(list (rt-normal)) t) (error e)) rt-interrupted)";
    let result = eval_display(&mut vm, form);
    presser.join().unwrap();
    assert_eq!(result.as_deref(), Ok(r#"((error "ordinary") t)"#));
    assert_eq!(std::fs::read_to_string(count).unwrap(), "2");
    assert_eq!(outstanding_quits(&mut vm).as_deref(), Ok("0"));
    assert!(!vm.take_quit_key());
    std::fs::remove_dir_all(&base).unwrap();
}

/// C-g during call-process's wait whose output then cannot be inserted (a
/// read-only buffer), a hundred times: each insertion's error ends its call,
/// and its quit's token is retired as the call ends, so none is left. No
/// later caller takes a quit's place: a macro calling
/// `romacs--call-process-quit` with no token of its own signals a plain
/// quit, which its expansion treats as any error.
#[test]
fn a_quit_whose_output_is_not_inserted_leaves_no_c_g_quit_behind() {
    let (mut vm, signal, base) = busy_gnu_vm("read-only");
    for round in 0..100 {
        let dir = base.join(round.to_string());
        std::fs::create_dir_all(&dir).unwrap();
        let marker = dir.join("drained");
        let presser = press_once_drained(&signal, &marker);
        let value = eval_display(&mut vm, &format!(r#"(progn (setq default-directory "/")
            (with-temp-buffer (setq buffer-read-only t) (let ((coding-system-for-read 'no-conversion))
              (condition-case nil (call-process "python3" nil t nil "-c" {QUIT_OUTPUT_CHILD:?} {:?} "4096") (buffer-read-only 'read-only) (quit 'quit)))))"#,
            marker.display().to_string()));
        presser.join().unwrap();
        assert_eq!(value.as_deref(), Ok("read-only"), "round {round}: the insertion's error ends the call");
    }
    std::fs::remove_dir_all(&base).unwrap();
    let left = outstanding_quits(&mut vm);
    assert_eq!(left.as_deref(), Ok("0"), "a token outlived its call");
    vm.eval_source("(defmacro quit-stale () (romacs--call-process-quit))").unwrap();
    let value = eval_display(&mut vm, "(eval '(if nil (quit-stale) 'else) t)");
    assert_eq!(value.as_deref(), Ok("else"), "the unraised quit was taken by another caller");
}

/// A quit's token is the call's own before the wait can register it: an
/// advice on `romacs--call-process-run` that throws out of a quit's result,
/// past the rest of call-process, leaves no token behind, call after call.
#[test]
fn a_throw_out_of_call_process_s_run_leaves_no_token_behind() {
    let (mut vm, signal, base) = busy_gnu_vm("thrown");
    vm.eval_source("(progn (defun quit-test-throw (result)
                             (if (eq (car-safe (car-safe result)) 'quit) (throw 'quit-test-out 'thrown) result))
                           (advice-add 'romacs--call-process-run :filter-return #'quit-test-throw))").unwrap();
    for round in 0..20 {
        let dir = base.join(round.to_string());
        std::fs::create_dir_all(&dir).unwrap();
        let marker = dir.join("drained");
        let presser = press_once_drained(&signal, &marker);
        let value = eval_display(&mut vm, &format!(r#"(progn (setq default-directory "/")
            (with-temp-buffer (let ((coding-system-for-read 'no-conversion))
              (catch 'quit-test-out (call-process "python3" nil t nil "-c" {QUIT_OUTPUT_CHILD:?} {:?} "4096")))))"#,
            marker.display().to_string()));
        presser.join().unwrap();
        assert_eq!(value.as_deref(), Ok("thrown"), "round {round}: the advice threw out of the quit's result");
    }
    std::fs::remove_dir_all(&base).unwrap();
    vm.eval_source("(advice-remove 'romacs--call-process-run #'quit-test-throw)").unwrap();
    let left = outstanding_quits(&mut vm);
    assert_eq!(left.as_deref(), Ok("0"), "a token outlived its call");
}

// A host outlives its VM: children the VM leaves, running or deleted, are
// still reaped once they exit, not left as zombies.
#[test]
fn dropped_vm_children_are_reaped() {
    let mut vm = gnu_lisp(&[]);
    let pids = eval_display(&mut vm, r#"(progn (setq default-directory "/") (list (process-id (make-process :name "live" :command (list "sleep" "10") :connection-type 'pipe :noquery t))
                                       (let ((p (make-process :name "dead" :command (list "sleep" "10") :connection-type 'pipe :noquery t))) (delete-process p) (process-id p))))"#).unwrap();
    let pids: Vec<u32> = pids.trim_matches(|c| c == '(' || c == ')').split_whitespace().map(|n| n.parse().unwrap()).collect();
    assert_eq!(pids.len(), 2);
    drop(vm);
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
    for pid in pids {
        while present(pid) {
            assert!(std::time::Instant::now() < deadline, "child {pid} was not reaped");
            std::thread::yield_now();
        }
    }
}

/// Whether PID is still a process, a zombie included: kill(2)'s signal 0.
fn present(pid: u32) -> bool {
    rustix::process::Pid::from_raw(pid.try_into().unwrap()).is_some_and(|pid| rustix::process::test_kill_process(pid).is_ok())
}

#[cfg(target_os = "linux")]
fn reaper_threads() -> usize {
    std::fs::read_dir("/proc/self/task").unwrap().flatten()
        .filter(|task| std::fs::read_to_string(task.path().join("comm")).is_ok_and(|comm| comm == "romacs-reaper\n"))
        .count()
}

// Children that outlive their VM's hangup share the host's one reaper
// thread, however many there are, and are each reaped once they exit.
// Linux's: it counts the reaper threads in /proc/self/task.
#[cfg(target_os = "linux")]
#[test]
fn dropped_vm_children_share_one_reaper() {
    use std::io::Write;
    let base = scratch("reaper");
    std::fs::create_dir_all(&base).unwrap();
    let fifo = base.join("release");
    // mkfifo(1): macOS's rustix has no mknodat.
    assert!(std::process::Command::new("mkfifo").args(["-m", "600"]).arg(&fifo).status().unwrap().success());
    // Held open for writing, so each child's open of the FIFO returns.
    let release = std::fs::OpenOptions::new().read(true).write(true).open(&fifo).unwrap();
    let mut vm = gnu_lisp(&[]);
    let script = format!("trap '' HUP; echo ready; read x < {}", fifo.display());
    let pids = eval_display(&mut vm, &format!(r#"(progn (setq default-directory "/") (let* ((out "")
            (ps (mapcar (lambda (_) (make-process :name "hup" :command (list "sh" "-c" {script:?}) :connection-type 'pipe :noquery t
                                                  :filter (lambda (_p s) (setq out (concat out s)))))
                        (number-sequence 1 8))))
       (while (< (length out) (* 8 (length "ready\n"))) (accept-process-output nil 1))
       (mapcar #'process-id ps)))"#)).unwrap();
    let pids: Vec<u32> = pids.trim_matches(|c| c == '(' || c == ')').split_whitespace().map(|n| n.parse().unwrap()).collect();
    assert_eq!(pids.len(), 8);
    drop(vm);
    for pid in &pids {
        let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).unwrap();
        assert!(!stat.contains(") Z "), "child {pid} did not survive the hangup: {stat}");
    }
    assert_eq!(reaper_threads(), 1);
    (&release).write_all(&b"\n".repeat(pids.len())).unwrap();
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
    for pid in &pids {
        while present(*pid) {
            assert!(std::time::Instant::now() < deadline, "child {pid} was not reaped: {}",
                    std::fs::read_to_string(format!("/proc/{pid}/stat")).unwrap_or_default());
            std::thread::yield_now();
        }
    }
    assert_eq!(reaper_threads(), 1);
    drop(release);
    std::fs::remove_dir_all(&base).unwrap();
}

/// A C-g pressed while a timer or a filter runs under `inhibit-quit` is
/// held in `quit-flag`; the wait it returns to quits at the top of its next
/// round, as GNU's does (process.c:5420), instead of waiting out its limit.
/// Each trial presses once, 200-400 ms into a 20 s wait, while a 25 ms
/// timer (or a stream's filter) spends most of the time in file primitives,
/// and the wait must end in a quit within 250 ms of the press. The main
/// VM's `isolate-await` must, with no timer, wake for the press itself.
/// Not in GNU: output the default filter puts in with no Lisp run spends one
/// of `romacs--process-dispatches`, the bound an owner's loop sets, as the
/// Lisp filter call does (`fast-read-process-output` nil).
#[test]
fn default_filter_output_spends_a_dispatch() {
    let mut vm = gnu_lisp(&[]);
    let mut spent = |fast: &str| eval_display(&mut vm, &format!(r#"(let* ((fast-read-process-output {fast}) (buf (generate-new-buffer "spent"))
             (p (make-process :name "spent" :buffer buf :command '("sh" "-c" "printf abc; sleep 30") :connection-type 'pipe :noquery t))
             (left (let ((romacs--process-dispatches 5))
                     (while (= romacs--process-dispatches 5) (accept-process-output p 5))
                     romacs--process-dispatches)))
        (prog1 (list left (with-current-buffer buf (buffer-string))) (delete-process p) (kill-buffer buf)))"#)).unwrap();
    assert_eq!(spent("t"), r#"(4 "abc")"#);
    assert_eq!(spent("nil"), r#"(4 "abc")"#);
}

#[cfg(target_os = "linux")] // Linux's: it waits on a worker VM, which macOS lacks.
#[test]
fn a_quit_held_by_a_timer_ends_the_wait() {
    use std::time::{Duration, Instant};
    let (mut vm, signal, base) = busy_gnu_vm("held-quit");
    let begun = base.join("begun");
    vm.eval_source(&format!(r#"(progn (setq default-directory "/")
        (defun held-quit-work () (let ((end (+ (float-time) 0.02))) (while (< (float-time) end) (file-exists-p "/held-quit/none") (file-attributes "/"))))
        (defun held-quit-begun () (write-region "" nil {:?} nil 'silent))
        (setq held-quit-child (make-process :name "held-quit" :command '("sleep" "600") :noquery t :connection-type 'pipe))
        (require 'isolate) (setq isolate-worker-program {:?}) (isolate-await (isolate-spawn 'identity 'warm) 30))"#,
        begun.display().to_string(), env!("CARGO_BIN_EXE_romacs-vm-isolate"))).unwrap();
    let waits = [
        ("isolate-await", "(isolate-await (isolate-spawn 'sleep-for 20) 25)"),
        ("accept-process-output", "(accept-process-output held-quit-child 20)"),
        ("a loop of short waits", "(dotimes (_ 200) (accept-process-output held-quit-child 0.1))"),
        ("accept-process-output, no process", "(accept-process-output nil 20)"),
        ("sleep-for", "(sleep-for 20)"),
    ];
    let busy_timer = "(run-at-time 0.025 0.025 #'held-quit-work)";
    let busy_filter = "(make-process :name \"held-quit-stream\" :command '(\"yes\") :noquery t :connection-type 'pipe :filter (lambda (&rest _) (held-quit-work)))";
    let mut failures = Vec::new();
    for (source, setup) in [("a timer", busy_timer), ("a filter", busy_filter), ("nothing", "nil")] {
        for (name, wait) in waits {
            // A stream's output ends a wait on no process, and sleep-for
            // runs no filter that GNU's would not hold to its own time.
            if source == "a filter" && (name == "sleep-for" || name.ends_with("no process") || name == "isolate-await") { continue; }
            // With no timer, the isolate wait alone: a press must wake it.
            if source == "nothing" && name != "isolate-await" { continue; }
            for trial in 0..8u64 {
                let _ = std::fs::remove_file(&begun);
                let presser = {
                    let (signal, begun) = (signal.clone(), begun.clone());
                    std::thread::spawn(move || {
                        let start = Instant::now();
                        while !begun.exists() {
                            assert!(start.elapsed() < Duration::from_secs(30), "the wait never began");
                            std::thread::sleep(Duration::from_millis(1));
                        }
                        std::thread::sleep(Duration::from_millis(200 + 29 * trial));
                        let sent_at = Instant::now();
                        assert!(signal.interrupt(), "a busy evaluator takes the press");
                        sent_at
                    })
                };
                let value = vm.eval_source(&format!(
                    "(let ((timer-list nil) (timer-idle-list nil) (source {setup}))
                       (unwind-protect (condition-case nil (progn (held-quit-begun) {wait} 'finished) (quit 'quit))
                         (cond ((timerp source) (cancel-timer source)) ((processp source) (delete-process source)))))"));
                let ended = Instant::now();
                let sent_at = presser.join().unwrap();
                let value = value.and_then(romacs_vm::Local::display);
                let latency = ended.saturating_duration_since(sent_at);
                if value.as_deref() != Ok("quit") || latency > Duration::from_millis(250) {
                    failures.push(format!("{name} under {source}, trial {trial}: {value:?} {latency:?} after C-g"));
                }
            }
        }
    }
    let _ = vm.eval_source("(delete-process held-quit-child)");
    std::fs::remove_dir_all(&base).unwrap();
    assert!(failures.is_empty(), "{}", failures.join("\n"));
}

/// How many call-process quit tokens are outstanding: the length of the
/// VM's own `#:vm2-call-process-quits`, which no Lisp name reaches.
fn outstanding_quits(vm: &mut romacs_vm::Vm) -> romacs_vm::Result<String> {
    let quits = vm.private_symbol("#:vm2-call-process-quits").expect("a call made the quit list").root();
    vm.declare_special_rooted("process-test-quits", &quits)?;
    eval_display(vm, "(length (symbol-value process-test-quits))")
}
