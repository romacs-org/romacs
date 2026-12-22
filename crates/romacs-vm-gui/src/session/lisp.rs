//! The live Lisp startup sequence, including restored and workspace sessions.
use crate::{cli, diagnostics, echo, leave_evaluator_busy, prompt, startup, user_init, world};
use romacs_display_runtime::paint_host::PaintSender;
use romacs_vm::Vm;
use romacs_vm_gui::stderr::diagnostic_line;
use std::cell::RefCell;

pub(super) fn initialize(
    vm: &mut Vm,
    session: &super::Session<'_>,
    carry: Option<world::Carry>,
    store_problem: Option<&str>,
    size: (u32, u32),
) -> Result<(u32, u32), String> {
    let options = session.options;
    // Only an interactive prompt can take the early window from the
    // loading screen before the server chooses its landing or first file.
    if options.server.name.is_some() {
        session.host.borrow_mut().server = Some(prompt::ServerWindow {
            state: prompt::ServerState::Starting { frame: options.server.frame }, size, title: "romacs".into(),
        });
    }
    let launch = options.launch;
    let (started, font) = start(vm, launch, carry)?;
    startup::mark_phase("session-lisp");
    if let Err(error) = echo::install(vm) { diagnostic_line(&format!("romacs: echo area: {error}")); }
    // This process's command log, from before the init (lisp/session/romacs-usage-log.el).
    if launch == startup::Launch::Loadup && let Err(error) = vm.eval_source("(romacs-usage-log-start)") {
        diagnostic_line(&format!("romacs: usage log: {error}"));
    }
    let flags: Vec<_> = options.restart.flags.iter().map(|arg| startup::lisp_string(arg)).collect();
    vm.eval_source(&format!("(setq romacs--restart-flags '({}))", flags.join(" ")))?;
    match options.restart.workspace {
        cli::Workspace::Last => {}
        cli::Workspace::Given => { vm.eval_source("(setq romacs-checkpoint--start-with 'restore)")?; }
        cli::Workspace::Clean => { vm.eval_source("(setq romacs-checkpoint--start-with 'clean)")?; }
    }
    startup::before_init(vm, launch, options.init == cli::Init::Quick)?;
    // The user's settings, packages, init and what runs after it are
    // Lisp that may not end: C-g quits it, as GNU's startup lets it
    // (the evaluator is busy to the input thread until its first wait).
    // Each step goes on past a quit; Romacs's own defaults before them
    // are not quit (a C-g then waits as a key).
    vm.enter_busy();
    if options.init == cli::Init::User && launch != startup::Launch::GnuOnly {
        user_init::configure(vm);
    }
    finish(vm, session.sender, launch, &started, store_problem);
    report(&started);
    let size = launch_size(vm, &mut session.host.borrow_mut(), &options.server, size);
    geometry(vm, &session.engine, font.as_ref(), size)
}

fn start(vm: &mut Vm, launch: startup::Launch, carry: Option<world::Carry>)
    -> Result<(startup::Started, Option<world::LaunchFont>), String> {
    if launch != startup::Launch::GnuOnly && carry.is_none() {
        vm.eval_source(world::INTERPROGRAM)?;
    }
    // The launch font's face, as source: declared BEFORE GNU's Lisp, so
    // GNU's own `defface' (custom.el) leaves the declared face alone, and
    // after the workspace's own faces otherwise, exactly as before. A
    // restored session sets it first, as no world holds it.
    let font = world::LaunchFont::from_env()?;
    let started = if launch == startup::Launch::Workspace {
        let started = startup::initialize(vm)?;
        if let Some(font) = &font { vm.eval_source(&font.declaration())?; }
        started
    } else if let Some(carry) = carry {
        if let Some(font) = &font { vm.eval_source(&font.restored())?; }
        // As a fresh process takes the per-process startup steps.
        vm.eval_source("(romacs-world-restart)")?;
        startup::mark_phase("world-restart");
        startup::resume_loadup(vm, launch, carry.loadup)?
    } else {
        startup::initialize_loadup(vm, launch, font.as_ref().map(world::LaunchFont::declaration).as_deref())?
    };
    Ok((started, font))
}

fn finish(vm: &mut Vm, sender: &PaintSender, launch: startup::Launch, started: &startup::Started, store_problem: Option<&str>) {
    startup::mark_phase("user-init");
    if let Some(reason) = store_problem && let Err(error) = vm.eval_source(&world::store_warning_form(reason)) {
        diagnostic_line(&format!("romacs: world store warning: {error}"));
    }
    // Romacs's own Lisp that failed to load, which the launch went on without.
    if let Err(error) = startup::report_lisp_errors(vm) {
        diagnostic_line(&format!("romacs: Lisp errors: {error}"));
    }
    let finished = match launch {
        startup::Launch::Loadup => startup::finish_loadup(vm, started),
        startup::Launch::Workspace => startup::finish_workspace(vm, started),
        startup::Launch::GnuOnly => Ok(()),
    };
    // The startup Lisp a C-g could quit has run: one typed late waits
    // for the first read.
    leave_evaluator_busy(vm, sender);
    // As GNU's command loop reports an error that ends `command-line-1';
    // else startup's own message is shown, as GNU's first redisplay
    // shows it before the command loop's first timer runs.
    match finished {
        Err(error) => {
            diagnostic_line(&format!("romacs: startup after init failed: {error}"));
            // Shown with the first Lisp error startup went past, often its cause.
            let shown = startup::first_noted_lisp_error().map_or_else(|| error.clone(),
                |first| format!("Romacs Lisp failed: {first}; then: {error}"));
            let _ = echo::show(vm, &shown);
        }
        Ok(()) => {
            // A session that came up degraded says why first.
            if let Some(first) = startup::first_noted_lisp_error() {
                let _ = echo::show(vm, &format!("Romacs Lisp failed: {first}"));
            // Not fatal: a quit typed late (`quit-flag') may end it.
            } else if let Err(error) = echo::show_current_message(vm) {
                diagnostic_line(&format!("romacs: startup message: {error}"));
            }
        }
    }
    startup::mark_phase("finish-loadup");
}

fn report(started: &startup::Started) {
    diagnostic_line(&format!("romacs: {}", started.status()));
    if let Some(loadup) = started.loadup.as_ref().filter(|_| diagnostics()) {
        for line in loadup.table().lines() { diagnostic_line(&format!("romacs-loadup: {line}")); }
    }
    // Per journey key: whose command it runs. The journey judge reads these
    // so a reply can never pass a stand-in off as GNU's command.
    for (key, gnu, romacs) in startup::STAND_INS.into_iter().filter(|_| diagnostics()) {
        if let Some(b) = started.bindings.iter().find(|b| b.key == key) {
            diagnostic_line(&format!("romacs-binding: {key}\t{gnu}\t{}", if b.gnu_defined { gnu } else { romacs }));
        }
    }
}

/// An init read may have consumed the server window's configure before
/// the command loop could see it. Use the VM's size for the selected root,
/// never dimensions borrowed from a prompt on a different frame.
fn launch_size(vm: &Vm, host: &mut prompt::Shared, server: &cli::Server, requested: (u32, u32)) -> (u32, u32) {
    let configured = server.frame && host.size.take().is_some();
    let root = vm.selected_root_id();
    if configured || root != romacs_display_runtime::paint_host::INITIAL_FRAME {
        vm.root_size(root).unwrap_or(requested)
    } else {
        requested
    }
}

fn geometry(vm: &mut Vm, engine: &RefCell<romacs_layout::LayoutEngine>, font: Option<&world::LaunchFont>,
            size: (u32, u32)) -> Result<(u32, u32), String> {
    let face = vm.display_default_face()?;
    if let Some(font) = font {
        diagnostic_line(&format!("romacs: font family={} points={} pixels={}", face.family, font.points, face.pixel_size));
    } else {
        diagnostic_line(&format!("romacs: font family={} pixels={}", face.family, face.pixel_size));
    }
    let (lh, cw) = engine.borrow_mut().frame_metrics(&face)?;
    vm.set_frame_geometry(size.0, size.1, lh, cw)?;
    Ok(size)
}

/// A server listens before its first window, which a client asks for
/// (lisp/session/romacs-server.el); one that cannot listen ends here.
pub(super) fn listen(vm: &mut Vm, host: &RefCell<prompt::Shared>, server: &cli::Server, size: (u32, u32)) -> Result<(), String> {
    let Some(name) = &server.name else { return Ok(()) };
    if let Some(window) = &mut host.borrow_mut().server {
        window.size = size;
        window.state = prompt::ServerState::Hidden;
    }
    vm.eval_source(&format!("(progn (require 'romacs-server) (romacs-server-start {}))", startup::lisp_string(name)))
        .map_err(|error| format!("server {name}: {error}"))?;
    // `daemonp' kept startup from showing the screen, and the window
    // paints before the client that asked for it is served.
    if server.landing && let Err(error) = vm.eval_source("(romacs-server--landing)") {
        diagnostic_line(&format!("romacs: landing: {error}"));
    }
    startup::mark_phase("server");
    Ok(())
}

#[test]
fn startup_read_resize_belongs_to_its_root() {
    use romacs_vm::{CommandEvent, HostEvent, HostFrame, HostInput, WindowEnd};
    struct Reader(Option<HostEvent>);
    impl HostInput for Reader {
        fn top_level_frames(&mut self) -> bool { true }
        fn input_pending(&mut self) -> bool { false }
        fn redisplay(&mut self, _: HostFrame<'_>) -> Result<Vec<WindowEnd>, String> { Ok(Vec::new()) }
        fn next_event(&mut self, _: Option<std::time::Duration>) -> Result<HostEvent, String> {
            Ok(self.0.take().unwrap_or(HostEvent::Key(CommandEvent::Character(120))))
        }
    }
    let mut vm = Vm::new();
    vm.install_lisp_prelude().unwrap();
    let requested = (1280, 900);
    let server = cli::Server { frame: true, ..cli::Server::default() };
    let mut host = prompt::Shared::default();
    vm.set_frame_geometry(requested.0, requested.1, 20, 10).unwrap();
    vm.set_host_input(Some(Box::new(Reader(Some(HostEvent::Resize { width: 480, height: 360, scale: 1.0 })))));
    assert_eq!(launch_size(&vm, &mut host, &server, requested), requested);
    vm.eval_source("(read-event)").unwrap();
    host.size = Some((480, 360));
    assert_eq!(launch_size(&vm, &mut host, &server, requested), (480, 360));
    assert_eq!(host.size, None);

    vm.eval_source("(set-buffer (window-buffer)) (select-frame (romacs--create-frame nil))").unwrap();
    assert_ne!(vm.selected_root_id(), romacs_display_runtime::paint_host::INITIAL_FRAME);
    vm.set_frame_geometry(640, 400, 20, 10).unwrap();
    host.size = Some((480, 360));
    assert_eq!(launch_size(&vm, &mut host, &server, requested), (640, 400));
    assert_eq!(host.size, None);
}
