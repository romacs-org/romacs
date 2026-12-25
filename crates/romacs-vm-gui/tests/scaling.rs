//! The batch scaling probes (harness/scaling/probes.el, run by
//! `harness/scaling_live.py`) against this build: every subsystem probe's
//! empirical exponent, its work at K*N against its work at N in fresh
//! sessions, within its budget, or reported as known, ticketed debt. A
//! per-item derivation over a growing collection fails here, with the
//! probe and its exponent, instead of surfacing as a slow session. The
//! harness's pure parts (exponents, verdicts, overrides) run first.
use std::path::Path;
use std::process::Command;

// Linux's: the harness bounds each session under prlimit(1), util-linux's, which macOS lacks.
#[cfg(target_os = "linux")]
#[test]
fn scaling_harness_verdicts() {
    let output = Command::new("python3")
        .args(["-m", "unittest", "-v", "test_scaling_live"])
        .current_dir(Path::new(env!("CARGO_MANIFEST_DIR")).join("harness"))
        .env("PYTHONDONTWRITEBYTECODE", "1")
        .output()
        .unwrap();
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(output.status.success() && !stderr.contains("skipped"), "SCALING_VERDICTS: {stderr}");
}

/// A run's homes and report, deleted however the test ends: they are in memory.
#[cfg(target_os = "linux")]
struct Scratch(std::path::PathBuf);

#[cfg(target_os = "linux")]
impl Drop for Scratch {
    fn drop(&mut self) { let _ = std::fs::remove_dir_all(&self.0); }
}

/// Where a run's homes go, wherever TMPDIR is: mostly a tmpfs. Setups make
/// thousands of small files, and sessions side by side waited for a busy btrfs
/// up to ten times as long as they worked. Not /dev/shm: a session image
/// leaves files there out (romacs-ram-files.el), and its probe measured nothing.
#[cfg(target_os = "linux")]
const SCRATCH_ROOT: &str = "/tmp";

/// One of SHARDS shards of the batch probes, each its own test: they run side
/// by side and share one world store, which the first to come fills. A
/// failure's message holds the whole report table.
#[cfg(target_os = "linux")]
fn batch_probes_pass(shard: u32) {
    const SHARDS: u32 = 4;
    let out = Scratch(Path::new(SCRATCH_ROOT).join(format!("romacs-scaling-{}-{shard}", std::process::id())));
    let output = Command::new("python3")
        .arg("-B")
        .arg(Path::new(env!("CARGO_MANIFEST_DIR")).join("harness/scaling_live.py"))
        .args(["--binary", env!("CARGO_BIN_EXE_romacs-vm-gui"), "--mode", "batch", "--jobs", "2"])
        .args(["--shard", &format!("{shard}/{SHARDS}"), "--world-store"])
        .arg(Path::new(env!("CARGO_TARGET_TMPDIR")).join("romacs-scaling-worlds"))
        .arg("--output")
        .arg(&out.0)
        .env_remove("WAYLAND_DISPLAY")
        .env_remove("DISPLAY")
        .output()
        .unwrap();
    let stdout = String::from_utf8_lossy(&output.stdout);
    assert!(output.status.success() && stdout.contains("PASS in"),
        "SCALING_PROBES:\n{stdout}{}", String::from_utf8_lossy(&output.stderr));
}

/// The shards, by name: .config/nextest.toml, tools/gate and
/// `tools/lib/nonincremental_tests.txt` name them too.
#[cfg(target_os = "linux")]
#[test]
fn batch_probes_scale_within_their_budgets_0() { batch_probes_pass(0); }
#[cfg(target_os = "linux")]
#[test]
fn batch_probes_scale_within_their_budgets_1() { batch_probes_pass(1); }
#[cfg(target_os = "linux")]
#[test]
fn batch_probes_scale_within_their_budgets_2() { batch_probes_pass(2); }
#[cfg(target_os = "linux")]
#[test]
fn batch_probes_scale_within_their_budgets_3() { batch_probes_pass(3); }

/// A GUI probe whose setup signals ends its session at once, exit 1 with
/// the error written where the count would go, rather than the timer that
/// ran it logging the error and the session waiting for the harness's
/// time-out. The setup's idle timer fires through `timer-event-handler`,
/// which logs and swallows a timer's error.
#[test]
fn a_gui_probe_error_ends_its_session_at_once() {
    let dir = Path::new(env!("CARGO_TARGET_TMPDIR")).join(format!("scaling-error-{}", std::process::id()));
    std::fs::create_dir_all(dir.join("probes")).unwrap();
    std::fs::write(dir.join("probes/broken.el"), "(scaling-probe broken :gui t :n 1 :setup (error \"Setup broke at %s\" n) :body nil)\n").unwrap();
    let out = dir.join("out.json");
    let form = format!("(let ((scaling--probe-directory {:?})) (timer-event-handler (scaling-gui-start 'broken 3 {:?})))",
                       dir.join("probes"), out);
    let output = Command::new(env!("CARGO_BIN_EXE_romacs-vm-gui"))
        .arg("-Q").arg("--batch")
        .arg("-l").arg(Path::new(env!("CARGO_MANIFEST_DIR")).join("harness/scaling/probes.el"))
        .args(["--eval", &form, "--eval", "(princ \"SURVIVED\")"])
        .env_remove("WAYLAND_DISPLAY")
        .env_remove("DISPLAY")
        .output()
        .unwrap();
    let written = std::fs::read_to_string(&out).unwrap_or_default();
    let _ = std::fs::remove_dir_all(&dir);
    assert_eq!((output.status.code(), written.as_str()), (Some(1), r#"{"error":"Setup broke at 3"}"#),
        "{}{}", String::from_utf8_lossy(&output.stdout), String::from_utf8_lossy(&output.stderr));
}

/// A GUI probe with `:setup-ready` waits for its setup redisplay and
/// predicate to settle before marking start or running step 0.
#[test]
fn a_gui_probe_waits_for_setup_ready_before_starting_steps() {
    let dir = Path::new(env!("CARGO_TARGET_TMPDIR")).join(format!("scaling-setup-ready-{}", std::process::id()));
    std::fs::create_dir_all(dir.join("probes")).unwrap();
    std::fs::write(
        dir.join("probes/gated.el"),
        "(defvar scaling--gate-polls 0)\n\
         (defvar scaling--gate-ran nil)\n\
         (scaling-probe gated :gui t :n 1 :steps 1\n\
           :setup (setq scaling--gate-polls 0 scaling--gate-ran nil)\n\
           :setup-ready (progn (setq scaling--gate-polls (1+ scaling--gate-polls))\n\
                               (>= scaling--gate-polls 3))\n\
           :body (setq scaling--gate-ran scaling--gate-polls))\n",
    ).unwrap();
    let out = dir.join("out.json");
    let form = format!(
        "(let ((scaling--probe-directory {:?}) (marks 0) (next nil))\n\
           (cl-letf (((symbol-function 'romacs--redisplay-since-mark)\n\
                      (lambda (&optional mark) (if mark (progn (setq marks (1+ marks)) nil) (> marks 0))))\n\
                     ((symbol-function 'run-with-timer)\n\
                      (lambda (_secs _rep fn &rest args) (setq next (cons fn args))))\n\
                     ((symbol-function 'kill-emacs)\n\
                      (lambda (&optional code) (princ (format \"CODE=%s POLLS=%s RAN=%s\" code scaling--gate-polls scaling--gate-ran)))))\n\
             (timer-event-handler (scaling-gui-start 'gated 1 {:?}))\n\
             (dotimes (_ 8)\n\
               (when next\n\
                 (let ((cur next)) (setq next nil) (apply (car cur) (cdr cur)))))))",
        dir.join("probes"),
        out
    );
    let output = Command::new(env!("CARGO_BIN_EXE_romacs-vm-gui"))
        .arg("-Q").arg("--batch")
        .arg("-l").arg(Path::new(env!("CARGO_MANIFEST_DIR")).join("harness/scaling/probes.el"))
        .args(["--eval", &form])
        .env_remove("WAYLAND_DISPLAY")
        .env_remove("DISPLAY")
        .output()
        .unwrap();
    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    let _ = std::fs::remove_dir_all(&dir);
    assert!(output.status.success(), "{stdout}{stderr}");
    assert!(stdout.contains("CODE=0 POLLS=3 RAN=3"), "stdout={stdout}\nstderr={stderr}");
}

/// Every GUI probe waits for its setup's redisplay to settle before marking
/// start or running step 0, even without `:setup-ready`: under parallel load,
/// a slow initial paint would otherwise bill setup layout into step 0.
#[test]
fn a_gui_probe_without_setup_ready_waits_for_setup_redisplay() {
    let dir = Path::new(env!("CARGO_TARGET_TMPDIR")).join(format!("scaling-setup-redisplay-{}", std::process::id()));
    std::fs::create_dir_all(dir.join("probes")).unwrap();
    std::fs::write(
        dir.join("probes/plain.el"),
        "(defvar scaling--plain-ran nil)\n\
         (scaling-probe plain :gui t :n 1 :steps 1\n\
           :setup (setq scaling--plain-ran nil)\n\
           :body (setq scaling--plain-ran t))\n",
    ).unwrap();
    let out = dir.join("out.json");
    let form = format!(
        "(let ((scaling--probe-directory {:?}) (marks 0) (reads 0) (ran-at nil) (next nil))\n\
           (cl-letf (((symbol-function 'romacs--redisplay-since-mark)\n\
                      (lambda (&optional mark)\n\
                        (if mark (progn (setq marks (1+ marks)) nil)\n\
                          (setq reads (1+ reads))\n\
                          (when (>= reads 3) 0))))\n\
                     ((symbol-function 'run-with-timer)\n\
                      (lambda (_secs _rep fn &rest args) (setq next (cons fn args))))\n\
                     ((symbol-function 'kill-emacs)\n\
                      (lambda (&optional code)\n\
                        (princ (format \"CODE=%s MARKS=%s READS=%s RAN=%s\" code marks reads ran-at)))))\n\
             (timer-event-handler (scaling-gui-start 'plain 1 {:?}))\n\
             (dotimes (_ 10)\n\
               (when next\n\
                 (let ((cur next)) (setq next nil) (apply (car cur) (cdr cur)))\n\
                 (when (and scaling--plain-ran (null ran-at)) (setq ran-at reads))))))",
        dir.join("probes"),
        out
    );
    let output = Command::new(env!("CARGO_BIN_EXE_romacs-vm-gui"))
        .arg("-Q").arg("--batch")
        .arg("-l").arg(Path::new(env!("CARGO_MANIFEST_DIR")).join("harness/scaling/probes.el"))
        .args(["--eval", &form])
        .env_remove("WAYLAND_DISPLAY")
        .env_remove("DISPLAY")
        .output()
        .unwrap();
    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    let _ = std::fs::remove_dir_all(&dir);
    assert!(output.status.success(), "{stdout}{stderr}");
    assert!(stdout.contains("CODE=0 MARKS=2 READS=4 RAN=3"), "stdout={stdout}\nstderr={stderr}");
}

/// The instructions a `:work-only` probe reports when its step, the timer
/// the step sets off and the runner's wait each run the given number of loops.
fn work_only_count(step: u32, timer: u32, wait: u32) -> u64 {
    let dir = Path::new(env!("CARGO_TARGET_TMPDIR")).join(format!("scaling-work-only-{}-{step}-{timer}-{wait}", std::process::id()));
    std::fs::create_dir_all(dir.join("probes")).unwrap();
    std::fs::write(dir.join("probes/work.el"), format!(
        "(defun scaling--burn (loops) (let ((x 0)) (dotimes (_ loops) (setq x (1+ x)))))\n\
         (scaling-probe work :gui t :work-only t :n 1 :steps 2 :setup nil\n\
           :body (progn (scaling--burn {step}) (run-with-timer 0 nil #'scaling--burn {timer}))\n\
           :ready (progn (scaling--burn {wait}) t))\n")).unwrap();
    let out = dir.join("out.json");
    let form = format!(
        "(let ((scaling--probe-directory \"{}\") (later (symbol-function 'run-with-timer)) (queue nil) (done nil))\n\
           (cl-letf (((symbol-function 'romacs--redisplay-since-mark) (lambda (&optional mark) (not mark)))\n\
                     ((symbol-function 'run-with-timer)\n\
                      (lambda (_secs _rep fn &rest args)\n\
                        (setq queue (append queue (list (apply later 1000 nil fn args))))))\n\
                     ((symbol-function 'kill-emacs) (lambda (&rest _) (setq done t))))\n\
             (timer-event-handler (scaling-gui-start 'work 1 \"{}\"))\n\
             (while (and queue (not done)) (timer-event-handler (pop queue)))))",
        dir.join("probes").display(), out.display());
    let output = Command::new(env!("CARGO_BIN_EXE_romacs-vm-gui"))
        .arg("-Q").arg("--batch")
        .arg("-l").arg(Path::new(env!("CARGO_MANIFEST_DIR")).join("harness/scaling/probes.el"))
        .args(["--eval", &form])
        .env_remove("WAYLAND_DISPLAY")
        .env_remove("DISPLAY")
        .output()
        .unwrap();
    let written = std::fs::read_to_string(&out).unwrap_or_default();
    let _ = std::fs::remove_dir_all(&dir);
    written.split("\"instructions\":").nth(1).and_then(|rest| rest.trim_end_matches('}').parse().ok())
        .unwrap_or_else(|| panic!("{written}\n{}", String::from_utf8_lossy(&output.stderr)))
}

/// A `:work-only` probe counts its steps and the timers they set off, and
/// not what the runner does while it waits for a paint.
#[test]
fn a_work_only_probe_counts_steps_and_their_timers_but_no_waiting() {
    const LOOPS: u32 = 200_000;
    let least = u64::from(LOOPS);
    let quiet = work_only_count(0, 0, 0);
    assert!(work_only_count(0, 0, LOOPS) < quiet + least, "the wait was counted");
    assert!(work_only_count(LOOPS, 0, 0) > quiet + 2 * least, "a step was missed");
    assert!(work_only_count(0, LOOPS, 0) > quiet + 2 * least, "a step's timer was missed");
}
