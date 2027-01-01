//! Why a GUI session's process ends. Every end says so in one stderr line
//! before the process exits, `romacs-exit: {"reason": R, "detail": D,
//! "status": N}`, which a launcher keeping stderr records (romacs-sessions
//! shows it). Once a session starts ([`install`]): a Rust panic on any
//! thread is reported on stderr and in a crash report, except when the
//! main thread finds that the X11 display has gone. Reports go to
//! `$XDG_STATE_HOME/romacs/crashes`, and an ERROR-level tracing event (winit's
//! lost Wayland connection, wgpu's lost device) is said on stderr as
//! `romacs-error: {"target": T, "message": M}`, the last one kept for the
//! detail of an end the display caused.
use romacs_display_runtime::render_thread::{RenderLoopError, RenderLoopExit, RenderShutdownReason};
use serde_json::json;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

#[derive(Debug, PartialEq)]
pub struct Exit {
    pub reason: &'static str,
    pub detail: String,
    pub status: i32,
}

impl Exit {
    pub fn new(reason: &'static str, detail: impl Into<String>, status: i32) -> Self {
        Self { reason, detail: detail.into(), status }
    }

    pub fn line(&self) -> String {
        format!("romacs-exit: {}", json!({"reason": self.reason, "detail": self.detail, "status": self.status}))
    }
}

/// Flush the watchdog's records, say END's line and end the process with
/// its status.
pub fn finish(end: &Exit) -> ! {
    romacs_vm_gui::watchdog::flush();
    romacs_vm_gui::stderr::line(&end.line());
    // The render thread's counters, for a harness that names a file.
    if let Some(path) = std::env::var_os("ROMACS_FRAME_STATS") {
        let _ = std::fs::write(path, format!("{:#?}\n", romacs_display_runtime::frame_metrics_snapshot()));
    }
    if end.status == 0 { romacs_documents::Engine::global().shutdown(); }
    std::process::exit(end.status)
}

/// How the render loop on the main thread ended.
pub type LoopEnd = Result<RenderLoopExit, RenderLoopError>;

/// What the evaluator thread made of the session, as the main thread finds it.
#[derive(Debug, PartialEq)]
pub enum Verdict {
    Ended(Exit),
    /// Its thread unwound without one: it panicked.
    Panicked,
    /// It has not ended.
    Running,
}

/// The session's end, from how the render loop on the main thread ended
/// (HOST) and the evaluator's VERDICT. The display's own failure is the
/// cause whatever the evaluator did during emergency shutdown. An
/// end the evaluator asked for is its own.
pub fn session(host: Result<RenderLoopExit, RenderLoopError>, verdict: Verdict) -> Exit {
    let evaluator = |otherwise: Exit| match verdict {
        Verdict::Ended(end) => end,
        Verdict::Panicked => panicked("evaluator"),
        Verdict::Running => otherwise,
    };
    match host {
        Err(RenderLoopError::EventLoop(error)) => Exit::new("display-lost", with_last_error(error), 1),
        Err(RenderLoopError::StartupInterrupted(error)) => Exit::new("display-startup-failed", with_last_error(error), 1),
        Ok(RenderLoopExit::Finished(Some(RenderShutdownReason::NativeWindowDestroyed))) =>
            Exit::new("window-destroyed", with_last_error("the native window was destroyed".into()), 1),
        Ok(RenderLoopExit::Finished(Some(RenderShutdownReason::GpuLost))) =>
            Exit::new("gpu-lost", with_last_error("the GPU device was lost and could not be rebuilt".into()), 1),
        Ok(RenderLoopExit::Finished(Some(RenderShutdownReason::StartupCancelled)) | RenderLoopExit::GpuStartupCancelled) =>
            evaluator(Exit::new("window-closed-during-startup", "", 0)),
        Ok(RenderLoopExit::Finished(Some(RenderShutdownReason::EvaluatorShutdown) | None)) =>
            evaluator(Exit::new("render-loop-ended", with_last_error("the render loop ended under a running evaluator".into()), 1)),
    }
}

/// Native startup can fail with the evaluator blocked in stdin. Only
/// a running display's failure gives the evaluator time to save its work.
pub fn display_failed(host: &Result<RenderLoopExit, RenderLoopError>) -> bool {
    matches!(host, Err(RenderLoopError::EventLoop(_))
        | Ok(RenderLoopExit::Finished(Some(RenderShutdownReason::NativeWindowDestroyed | RenderShutdownReason::GpuLost))))
}

/// The evaluator sends its verdict before it lets the loop end.
pub fn evaluator_ended(host: &Result<RenderLoopExit, RenderLoopError>) -> bool {
    matches!(host, Ok(RenderLoopExit::Finished(Some(RenderShutdownReason::EvaluatorShutdown) | None)))
}

static INSTALLED: AtomicBool = AtomicBool::new(false);
static LAST_PANIC: Mutex<Option<String>> = Mutex::new(None);
static LAST_ERROR: Mutex<Option<String>> = Mutex::new(None);
/// ERROR events said on stderr; later ones are kept, not said.
static ERRORS_SAID: AtomicUsize = AtomicUsize::new(0);
const ERRORS_TO_SAY: usize = 200;

/// Whether a session has started, so that its error ends say why.
pub fn installed() -> bool { INSTALLED.load(Ordering::Relaxed) }

/// The session's panic report and ERROR events, from here on.
pub fn install() {
    use tracing_subscriber::layer::SubscriberExt;
    use tracing_subscriber::util::SubscriberInitExt;
    use tracing_subscriber::Layer;
    if INSTALLED.swap(true, Ordering::Relaxed) { return; }
    let default = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        #[cfg(target_os = "linux")]
        crate::display_loss::on_panic(info);
        default(info);
        let thread = std::thread::current().name().unwrap_or("unnamed").to_owned();
        let site = info.location().map(|l| format!("{}:{}", l.file(), l.line())).unwrap_or_default();
        let payload = info.payload().downcast_ref::<&str>().map(ToString::to_string)
            .or_else(|| info.payload().downcast_ref::<String>().cloned()).unwrap_or_default();
        let report = write_report(&thread, &site, &std::backtrace::Backtrace::force_capture().to_string());
        romacs_vm::host::event_line("romacs-panic", &json!({"thread": thread, "site": site,
            "report": report.as_ref().map_or_else(|e| format!("not written: {e}"), |p| p.display().to_string())}));
        *LAST_PANIC.lock().unwrap_or_else(std::sync::PoisonError::into_inner) =
            Some(format!("thread {thread} panicked at {site}: {}", truncate(&payload, 300)));
    }));
    // The root glyph pass's GPU durations, which ROMACS_GPU_FRAME_TIMING asks for.
    let gpu_timing = (std::env::var_os("ROMACS_GPU_FRAME_TIMING").as_deref() == Some(std::ffi::OsStr::new("1"))).then(|| {
        tracing_subscriber::fmt::layer().with_writer(std::io::stderr).with_ansi(false)
            .with_filter(tracing_subscriber::filter::Targets::new().with_target("romacs_gpu_frame_timing", tracing::Level::WARN))
    });
    let options = tracing_subscriber::filter::Targets::new().with_target("romacs_options", tracing::Level::WARN);
    let _ = tracing_subscriber::registry()
        .with(ErrorLines.with_filter(tracing_subscriber::filter::LevelFilter::ERROR))
        .with(gpu_timing)
        .with(OptionLines.with_filter(options))
        .try_init();
}

/// The end a panic on WHOSE thread made, from the last panic said.
pub fn panicked(whose: &str) -> Exit {
    let panic = LAST_PANIC.lock().unwrap_or_else(std::sync::PoisonError::into_inner).clone();
    Exit::new("panic", format!("{whose}: {}", panic.as_deref().unwrap_or("no panic report")), 101)
}

fn with_last_error(detail: String) -> String {
    match LAST_ERROR.lock().unwrap_or_else(std::sync::PoisonError::into_inner).as_deref() {
        Some(error) => format!("{detail}; last error: {error}"),
        None => detail,
    }
}

fn truncate(text: &str, chars: usize) -> String {
    text.chars().take(chars).collect()
}

/// The crash report romacs-sessions lists: `$XDG_STATE_HOME/romacs/crashes/`
/// panic-UNIXNS-PID.txt. The payload stays on stderr only.
fn write_report(thread: &str, site: &str, backtrace: &str) -> std::io::Result<std::path::PathBuf> {
    let state = std::env::var_os("XDG_STATE_HOME").map(std::path::PathBuf::from)
        .filter(|p| p.is_absolute())
        .or_else(|| std::env::var_os("HOME").map(|home| std::path::Path::new(&home).join(".local/state")))
        .ok_or_else(|| std::io::Error::other("no XDG_STATE_HOME or HOME"))?;
    let dir = state.join("romacs/crashes");
    std::fs::create_dir_all(&dir)?;
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_nanos());
    let path = dir.join(format!("panic-{now}-{}.txt", std::process::id()));
    std::fs::write(&path, report_text(thread, site, backtrace, now))?;
    Ok(path)
}

fn report_text(thread: &str, site: &str, backtrace: &str, now: u128) -> String {
    format!("Romacs native panic report v1\npid: {}\nlogging-target: romacs-vm-gui\nversion: {}\nexecutable: {:?}\n\n\
             === PANIC ===\nunix-ns: {now}\nthread: {thread}\nsite: {site}\npayload: [on stderr only]\nbacktrace:\n{backtrace}\n",
            std::process::id(), env!("CARGO_PKG_VERSION"), std::env::current_exe().ok())
}

/// ERROR events on stderr, the last kept (`with_last_error`).
struct ErrorLines;

impl<S: tracing::Subscriber> tracing_subscriber::Layer<S> for ErrorLines {
    fn on_event(&self, event: &tracing::Event<'_>, _: tracing_subscriber::layer::Context<'_, S>) {
        let mut message = Fields(String::new());
        event.record(&mut message);
        let target = event.metadata().target();
        if ERRORS_SAID.fetch_add(1, Ordering::Relaxed) < ERRORS_TO_SAY {
            let error = json!({"target": target, "message": message.0});
            romacs_vm_gui::stderr::diagnostic_line(&format!("romacs-error: {error}"));
        }
        *LAST_ERROR.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = Some(format!("{target}: {}", truncate(&message.0, 500)));
    }
}

/// Display options ignored, on stderr: no error an end could name.
struct OptionLines;

impl<S: tracing::Subscriber> tracing_subscriber::Layer<S> for OptionLines {
    fn on_event(&self, event: &tracing::Event<'_>, _: tracing_subscriber::layer::Context<'_, S>) {
        let mut message = Fields(String::new());
        event.record(&mut message);
        romacs_vm_gui::stderr::diagnostic_line(&format!("romacs: {}", message.0));
    }
}

/// An event's fields as text: its message, then NAME=VALUE for the rest.
struct Fields(String);

impl tracing::field::Visit for Fields {
    fn record_debug(&mut self, field: &tracing::field::Field, value: &dyn std::fmt::Debug) {
        use std::fmt::Write;
        let gap = if self.0.is_empty() { "" } else { " " };
        let _ = if field.name() == "message" { write!(self.0, "{gap}{value:?}") } else { write!(self.0, "{gap}{}={value:?}", field.name()) };
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ended(reason: &'static str, status: i32) -> Verdict { Verdict::Ended(Exit::new(reason, "", status)) }

    #[test]
    fn the_line_is_one_json_object() {
        let line = Exit::new("kill-emacs", "a \"quoted\"\nline", 3).line();
        assert!(!line.contains('\n'));
        let value: serde_json::Value = serde_json::from_str(line.strip_prefix("romacs-exit: ").unwrap()).unwrap();
        assert_eq!(value, json!({"reason": "kill-emacs", "detail": "a \"quoted\"\nline", "status": 3}));
    }

    #[test]
    fn only_fatal_loss_of_a_running_display_requests_saving() {
        let finished = |reason| Ok(RenderLoopExit::Finished(Some(reason)));
        assert!(display_failed(&Err(RenderLoopError::EventLoop("broken pipe".into()))));
        assert!(display_failed(&finished(RenderShutdownReason::GpuLost)));
        assert!(display_failed(&finished(RenderShutdownReason::NativeWindowDestroyed)));
        for startup in [Err(RenderLoopError::StartupInterrupted("no display".into())),
                        Ok(RenderLoopExit::GpuStartupCancelled), finished(RenderShutdownReason::StartupCancelled)] {
            assert!(!display_failed(&startup) && !evaluator_ended(&startup));
        }
        assert!(!display_failed(&finished(RenderShutdownReason::EvaluatorShutdown)));
    }

    /// The display failure wins even when the evaluator ended cleanly.
    #[test]
    fn a_lost_display_wins_over_the_evaluators_end() {
        let end = session(Err(RenderLoopError::EventLoop("Exit Failure: 71".into())), ended("window-close", 0));
        assert_eq!((end.reason, end.status), ("display-lost", 1));
        assert!(end.detail.starts_with("Exit Failure: 71"), "{}", end.detail);
        let end = session(Ok(RenderLoopExit::Finished(Some(RenderShutdownReason::NativeWindowDestroyed))), ended("kill-emacs", 0));
        assert_eq!((end.reason, end.status), ("window-destroyed", 1));
        let end = session(Ok(RenderLoopExit::Finished(Some(RenderShutdownReason::GpuLost))), ended("kill-emacs", 0));
        assert_eq!((end.reason, end.status), ("gpu-lost", 1));
    }

    #[test]
    fn an_evaluator_end_is_its_own() {
        let host = || Ok(RenderLoopExit::Finished(Some(RenderShutdownReason::EvaluatorShutdown)));
        assert_eq!(session(host(), ended("kill-emacs", 3)), Exit::new("kill-emacs", "", 3));
        assert_eq!(session(host(), Verdict::Panicked).reason, "panic");
        assert_eq!(session(host(), Verdict::Panicked).status, 101);
        let silent = session(host(), Verdict::Running);
        assert_eq!((silent.reason, silent.status), ("render-loop-ended", 1), "never a silent 0");
        assert_eq!(session(Ok(RenderLoopExit::Finished(None)), Verdict::Running).status, 1);
    }

    #[test]
    fn a_close_during_startup_is_a_clean_end() {
        assert_eq!(session(Ok(RenderLoopExit::GpuStartupCancelled), Verdict::Running),
                   Exit::new("window-closed-during-startup", "", 0));
    }

    /// In a child process of this test binary, whose hook is the session's:
    /// a helper thread's panic is said on stderr and written to a report.
    #[test]
    fn a_panic_on_any_thread_reaches_stderr_and_a_report() {
        const CHILD: &str = "ROMACS_EXIT_TEST_CHILD";
        if std::env::var_os(CHILD).is_some() {
            install();
            let _ = std::thread::Builder::new().name("helper".into()).spawn(|| panic!("helper failed")).unwrap().join();
            return;
        }
        let state = std::env::temp_dir().join(format!("romacs-exit-test-{}", std::process::id()));
        let output = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "exit::tests::a_panic_on_any_thread_reaches_stderr_and_a_report", "--nocapture"])
            .env(CHILD, "1").env("XDG_STATE_HOME", &state).output().unwrap();
        let stderr = String::from_utf8_lossy(&output.stderr);
        let reports: Vec<_> = std::fs::read_dir(state.join("romacs/crashes")).map(|d| d.flatten().map(|e| e.path()).collect()).unwrap_or_default();
        let report = reports.first().map(|p| std::fs::read_to_string(p).unwrap()).unwrap_or_default();
        let _ = std::fs::remove_dir_all(&state);
        assert!(stderr.contains("thread 'helper'") && stderr.contains("helper failed"), "{stderr}");
        assert!(stderr.contains("romacs-panic: {\"report\":"), "{stderr}");
        assert_eq!(reports.len(), 1, "{stderr}");
        assert!(report.contains("thread: helper\n") && !report.contains("helper failed"), "{report}");
    }

    /// In a child process, as above: each display option that is ignored is
    /// said once, also when the display starts again, and is no error an end
    /// could name.
    #[test]
    fn an_ignored_display_option_is_said_once() {
        if std::env::var_os(OPTION_CHILD).is_some() {
            install();
            ignored_options();
            tracing::warn!("another warning");
            assert_eq!(with_last_error("end".into()), "end");
            return;
        }
        let output = option_child("an_ignored_display_option_is_said_once").output().unwrap();
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert!(output.status.success(), "{stderr}");
        for said in ["ROMACS_PRESENT_TRACE requires an absolute path", "romacs: ROMACS_GPU=fast: unrecognized"] {
            assert_eq!(stderr.matches(said).count(), 1, "{stderr}");
        }
        assert!(!stderr.contains("another warning"), "{stderr}");
    }

    /// The same child with its stderr a full pipe that nobody reads: the
    /// lines are lost and the display goes on.
    #[cfg(target_os = "linux")]
    #[test]
    fn an_ignored_display_option_never_waits_for_a_full_pipe() {
        if std::env::var_os(OPTION_CHILD).is_some() {
            romacs_vm_gui::stderr::prepare_diagnostics();
            install();
            for _ in 0..512 { romacs_vm_gui::stderr::diagnostic(&[b'.'; 4096]); }
            ignored_options();
            return;
        }
        let mut child = option_child("an_ignored_display_option_never_waits_for_a_full_pipe")
            .stdout(std::process::Stdio::null()).stderr(std::process::Stdio::piped()).spawn().unwrap();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(20);
        let status = loop {
            if let Some(status) = child.try_wait().unwrap() { break Some(status); }
            if std::time::Instant::now() > deadline { break None; }
            std::thread::sleep(std::time::Duration::from_millis(10));
        };
        let _ = child.kill();
        let _ = child.wait();
        assert!(status.is_some_and(|status| status.success()), "{status:?}");
    }

    const OPTION_CHILD: &str = "ROMACS_EXIT_TEST_OPTION_CHILD";

    fn option_child(test: &str) -> std::process::Command {
        let mut command = std::process::Command::new(std::env::current_exe().unwrap());
        command.args(["--exact", &format!("exit::tests::{test}"), "--nocapture"])
            .env(OPTION_CHILD, "1").env("ROMACS_PRESENT_TRACE", "relative.jsonl").env("ROMACS_GPU", "fast");
        command
    }

    /// What reads the two options, twice each, as a rebuilt display does.
    fn ignored_options() {
        for _ in 0..2 {
            assert!(!romacs_display_protocol::present_trace::enabled());
            assert!(romacs_renderer_wgpu::choose_adapter(vec![], None).is_none());
        }
    }

    #[test]
    fn the_report_names_its_thread_and_site_but_not_the_payload() {
        let text = report_text("romacs-evaluator", "src/main.rs:1", "0: frame", 7);
        assert!(text.starts_with("Romacs native panic report v1\n"));
        assert!(text.contains("thread: romacs-evaluator\nsite: src/main.rs:1\n"));
        assert!(text.contains("payload: [on stderr only]"));
    }
}
