//! Native windows mirror live top-level Lisp frames. They share a GPU and command loop,
//! but never wait for each other's window creation or presentation.
use crate::fonts::residency;
use crate::render::{Frame, Paints, Shown, Wait, paint, selected_frame};
use super::{PaintSender, Vm, diagnostic_line, diagnostics, next_presentation, presentation::Presentation, prompt};
use romacs_display_runtime::paint_host::INITIAL_FRAME;
use romacs_display_runtime::thread_comm::SizeVersion;
use romacs_layout_input::FrameSnapshot;
use std::{cell::RefCell, collections::BTreeMap, rc::Rc, time::Duration};

#[derive(Default)]
struct Window {
    version: SizeVersion,
    opening: Option<crate::Opening>,
    /// Last scene while another frame is selected.
    shown: Option<Shown>,
    pending: Option<u64>,
    accepted: Option<romacs_vm::DisplayAcceptance>,
    iconified: bool,
    title: Option<String>,
}

impl Window {
    /// Reconcile only the axes asked for since the last successful send.
    fn size_request(&self, root: &romacs_vm::NativeRoot) -> Option<(SizeVersion, [Option<u32>; 2])> {
        let stamp = root.asked[0].max(root.asked[1]);
        let sent = self.version.stamp;
        if stamp <= sent { return None; }
        let axes = [(root.asked[0] > sent).then_some(root.width), (root.asked[1] > sent).then_some(root.height)];
        Some((SizeVersion { stamp, ..self.version }, axes))
    }
}

#[derive(Default)]
pub(super) struct Roots {
    /// Empty until Lisp first makes another frame.
    windows: BTreeMap<u64, Window>,
    /// Since when each frame's floating panels show what they do.
    pub panels: crate::panels::Panels,
    /// Dropping an unanswered realization asks the bridge to destroy its
    /// window. Keep its receiver until answered if we explicitly hid it,
    /// so a delayed answer cannot tear down a later incarnation.
    closing: Vec<crate::Opening>,
    initialized: bool,
}

impl Roots {
    pub fn update_title(&mut self, id: u64, title: &str) -> bool {
        let Some(window) = self.windows.get_mut(&id) else { return false };
        if window.title.as_deref() == Some(title) { return false; }
        window.title = Some(title.to_owned());
        true
    }

    pub fn snapshot(&self, id: u64) -> Option<&FrameSnapshot> {
        self.windows.get(&id)?.shown.as_ref().map(|s| &*s.frame.snapshot)
    }

    pub fn active(&self) -> bool { self.initialized }

    pub fn visible(&self, id: u64) -> bool {
        if self.initialized { self.windows.contains_key(&id) } else { id == INITIAL_FRAME }
    }

    pub fn shown<'a>(&'a self, id: u64, previous: &'a Shown) -> &'a Shown {
        self.windows.get(&id).and_then(|w| w.shown.as_ref()).unwrap_or(previous)
    }

    fn bootstrap(&mut self) {
        if !self.initialized {
            self.windows.insert(INITIAL_FRAME, Window::default());
            self.initialized = true;
        }
    }

    /// A prompt can be the first redisplay after make-frame.
    pub fn ensure(&mut self, root: &romacs_vm::NativeRoot, sender: &PaintSender) -> Result<(), String> {
        let id = root.id;
        let stamp = root.asked[0].max(root.asked[1]);
        if !self.initialized && id == INITIAL_FRAME { return Ok(()); }
        self.bootstrap();
        if let std::collections::btree_map::Entry::Vacant(slot) = self.windows.entry(id) {
            let (version, ready) = sender.realize(id, root.width, root.height, "Romacs".into(), Some(stamp))?;
            slot.insert(Window { version, opening: Some(ready), ..Window::default() });
        }
        Ok(())
    }

    pub fn hide_all(&mut self, sender: &PaintSender, images: &residency::Shared) -> Result<(), String> {
        self.reconcile(&[], sender, images)
    }

    /// As with a closing peer, retain the receiver until the bridge
    /// answers so a late success cannot destroy a replacement window.
    pub fn closing(&mut self, ready: crate::Opening) {
        self.closing.push(ready);
    }

    /// The server received the surface for this window.
    pub fn opened(&mut self, id: u64, version: SizeVersion) {
        self.initialized = true;
        self.windows.insert(id, Window { version, ..Window::default() });
    }

    pub fn incarnation(&self, id: u64) -> Option<u64> {
        if !self.initialized { return (id == INITIAL_FRAME).then_some(0); }
        self.windows.get(&id).map(|w| w.version.window)
    }

    pub fn independent(&self) -> bool { self.windows.len() > 1 }

    pub fn reconcile(&mut self, roots: &[romacs_vm::NativeRoot], sender: &PaintSender, images: &residency::Shared) -> Result<(), String> {
        self.bootstrap();
        let visible: std::collections::BTreeSet<_> = roots.iter().filter(|r| r.visible).map(|r| r.id).collect();
        for gone in self.windows.keys().filter(|id| !visible.contains(id)).copied().collect::<Vec<_>>() {
            sender.hide(gone)?;
            images.borrow_mut().forget(gone);
            if let Some(ready) = self.windows.remove(&gone).and_then(|w| w.opening) {
                self.closing.push(ready);
            }
        }
        for root in roots.iter().filter(|r| r.visible) {
            self.ensure(root, sender)?;
            let Some(window) = self.windows.get_mut(&root.id) else { continue };
            if let Some((version, [width, height])) = window.size_request(root) {
                sender.set_frame_size(root.id, version, width, height)?;
                window.version = version;
            }
            if window.iconified != root.iconified {
                sender.set_minimized(root.id, root.iconified)?;
                window.iconified = root.iconified;
            }
        }
        Ok(())
    }

    /// The selected scene supersedes the last inactive view of this root.
    pub fn clear_peer(&mut self, id: u64) {
        if let Some(window) = self.windows.get_mut(&id) {
            window.shown = None;
            window.accepted = None;
        }
    }

    pub fn peer_scene(&self, id: u64) -> romacs_vm::PeerScene {
        let Some(Window { shown: Some(shown), accepted: Some(accepted), .. }) = self.windows.get(&id)
            else { return romacs_vm::PeerScene::Missing };
        romacs_vm::PeerScene::Shown(Rc::clone(&shown.frame.snapshot), accepted.clone(), Rc::clone(&shown.ends))
    }

    /// Like the selected frame, a peer can lose its window ends without
    /// changing the paint. NEXT is absent when the trigger found it current.
    fn keep_peer(&mut self, vm: &mut Vm, id: u64, next: Option<&Frame>) -> Result<bool, String> {
        let Some(shown) = self.windows.get_mut(&id).and_then(|w| w.shown.as_mut()) else { return Ok(false) };
        if let Some(frame) = next {
            if *frame != shown.frame { return Ok(false); }
            vm.display_apply_kept_layout(&frame.snapshot, &shown.ends)?;
            frame.snapshot.bind_ends(Rc::make_mut(&mut shown.ends));
            shown.frame.snapshot = Rc::clone(&frame.snapshot);
        } else {
            vm.display_apply_layout(&shown.ends)?;
        }
        crate::render::report_display_diagnostics(vm, shown.presentation);
        Ok(true)
    }

    /// Share the layout with the read that applies it and later reads that keep it.
    pub fn prompt_peer(&mut self, snapshot: Rc<FrameSnapshot>, presentation: u64, ends: Vec<romacs_vm::WindowEnd>,
                       tab_bar: Vec<(f32, f32)>, accepted: romacs_vm::DisplayAcceptance) -> Rc<[romacs_vm::WindowEnd]> {
        let ends = Rc::from(ends);
        if let Some(window) = self.windows.get_mut(&snapshot.id) {
            window.accepted = Some(accepted);
            let frame = Frame { snapshot, selected: None };
            window.pending = Some(presentation);
            window.shown = Some(Shown { frame, ends: Rc::clone(&ends), presentation, tab_bar });
        }
        ends
    }

    pub fn retire_closing(&mut self) {
        self.closing.retain(|ready| matches!(ready.try_recv(), Err(crossbeam_channel::TryRecvError::Empty)));
    }

    /// Retire each presentation against its own native window. A hidden
    /// window may receive no callbacks for the rest of the session.
    pub fn retire(&mut self, sender: &PaintSender) -> Result<(), String> {
        for (&id, window) in &mut self.windows {
            if let Some(ready) = &window.opening {
                match ready.try_recv() {
                    Ok(result) => {
                        window.opening = None;
                        if let Err(error) = result {
                            // The render thread also queues a window-failed event.
                            romacs_vm_gui::stderr::diagnostic_line(&format!("romacs: {error}"));
                            window.pending = None;
                            continue;
                        }
                    }
                    Err(crossbeam_channel::TryRecvError::Empty) => continue,
                    Err(error) => return Err(error.to_string()),
                }
            }
            if let Some(p) = window.pending
                && let Ok(rendered) = sender.wait_for_render(id, p, Duration::ZERO) {
                window.pending = None;
                if diagnostics() {
                    diagnostic_line(&serde_json::json!({"diagnostic":"paint","frame":id,
                        "presentation":rendered.presentation,"unresolved_face_text_total":rendered.unresolved_face_text_total}));
                }
            }
        }
        Ok(())
    }
}

type Host = Rc<RefCell<prompt::Shared>>;

/// Retiring the selected presentation releases idle auto-save, even
/// when a timer has already requested the next one.
pub(super) fn retire_selected(paints: Paints<'_>, live: &mut Presentation, previous: &Shown) -> bool {
    let mut retired = false;
    if let Some((in_flight, submitted)) = live.in_flight() {
        let root = paints.host.borrow().painted_id();
        if let Ok(diagnostic) = paints.sender.wait_for_render(root, in_flight, Duration::ZERO) {
            live.completed(in_flight);
            if diagnostics() { crate::diagnostic_line(&serde_json::json!({"diagnostic":"paint","frame":root,"presentation":diagnostic.presentation,
                "buffer_versions":previous.frame.snapshot.windows.iter().map(|w|w.snapshot.buffer_version).collect::<Vec<_>>(),
                "unresolved_face_text_total":diagnostic.unresolved_face_text_total})); }
            if crate::tracing() {
                crate::diagnostic_line(&serde_json::json!({"diagnostic":"latency-render","presentation":in_flight,
                    "units":"ns","submit_to_render_observed_ns":submitted.elapsed().as_nanos(),
                    "render_semantics":"renderer-successful-submit-not-compositor-present"}));
            }
            retired = true;
        } else if let Some((undrawn, waited)) = live.stall_warning(crate::presentation::render_stall(), std::time::Instant::now()) {
            // A window the compositor does not draw (another workspace,
            // minimized) gets no frame callbacks; its paint renders when
            // it shows. Editing goes on, its paints coalesced meanwhile.
            warn_undrawn(undrawn, waited);
        }
    }
    retired
}

fn warn_undrawn(undrawn: u64, waited: Duration) {
    romacs_vm_gui::stderr::diagnostic_line(&format!(
        "romacs: render stalled: presentation {undrawn} undrawn for {:.1}s \
         (window hidden?); editing continues and repaints when it shows", waited.as_secs_f64()));
}

/// Run change hooks once, as a parkable turn for this cycle's selected frame.
pub(super) fn prepare(vm: &mut Vm, waits: &mut romacs_vm_gui::turn_waits::TurnWaits) -> Result<bool, String> {
    vm.redisplay_begin();
    vm.defer_parse()?;
    let id = waits.next_id();
    let (prepared, wait) = vm.prepare_redisplay_turn(id)?;
    if let Some(wait) = wait { waits.park_lisp(id, wait); }
    Ok(prepared)
}

/// A selection change transfers an outstanding paint to its own window.
/// The incoming frame may submit immediately even if the old one is hidden.
pub(super) fn synchronize(vm: &mut Vm, paints: Paints<'_>, live: &mut Presentation) -> Result<(), String> {
    let Paints { host, sender, images, .. } = paints;
    if host.borrow_mut().poll_server() { live.changed(); }
    let results = std::mem::take(&mut host.borrow_mut().window_results);
    for (id, result) in results {
        let failure = result.err().map_or_else(|| "nil".to_owned(), |message| crate::startup::lisp_string(&message));
        if let Err(error) = vm.eval_source(&format!("(romacs-server--window-result {id} {failure})")) {
            romacs_vm_gui::stderr::diagnostic_line(&format!("romacs: answering server window requests: {error}"));
        }
    }
    // A hidden server can still have replies to cancelled requests.
    if !host.borrow().can_paint() { return host.borrow_mut().roots.retire(sender); }
    if !host.borrow().roots.active() && vm.initial_root_only() { return Ok(()); }
    let frames = vm.native_roots();
    let selected = vm.selected_root_id();
    let mut shared = host.borrow_mut();
    let old = shared.painted_id();
    let count = shared.roots.windows.len();
    shared.roots.reconcile(&frames, sender, images)?;
    if old != selected || count != shared.roots.windows.len() { live.changed(); }
    if old != selected || !shared.roots.visible(old) {
        if !shared.roots.visible(old) { shared.painted = None; }
        if let Some((id, _)) = live.in_flight() {
            if let Some(window) = shared.roots.windows.get_mut(&old) { window.pending = Some(id); }
            live.completed(id);
        }
        shared.title = crate::title::Title::default();
    }
    shared.roots.retire(sender)
}

/// Take a snapshot reference out of the host before consulting Lisp.
fn stale(vm: &mut Vm, host: &RefCell<prompt::Shared>, id: u64) -> bool {
    let scene = host.borrow().roots.peer_scene(id);
    vm.peer_stale(&scene).unwrap_or(true)
}

pub(super) fn peers_changed(vm: &mut Vm, host: &RefCell<prompt::Shared>) -> bool {
    if !host.borrow().roots.active() { return false; }
    let selected = vm.selected_root_id();
    vm.native_roots().iter().any(|r| r.visible && r.id != selected && stale(vm, host, r.id))
}

/// Lisp formatting a caption can delete, leave or resize the selected
/// frame ID. None then, and the caller restarts from the new selection.
pub(super) fn selected(vm: &mut Vm, id: u64, hooks_prepared: bool, consider_title: impl FnOnce(&mut Vm)) -> Result<Option<Frame>, String> {
    let host = vm.host_size(id);
    let current = |vm: &Vm| vm.selected_root_id() == id && vm.host_size(id) == host;
    if !current(vm) { return Ok(None); }
    let Some((width, height)) = host else { return Ok(None) };
    let snapshot = vm.frame_snapshot_once(width, height, hooks_prepared);
    if !current(vm) { return Ok(None); }
    let next = selected_frame(vm, snapshot?)?;
    consider_title(vm);
    Ok(current(vm).then_some(next))
}

/// Freeze nonselected frames before the selected one, so the active frame's
/// metrics and input wishes are the ones the next command sees.
pub(super) fn peers(vm: &mut Vm, host: &Host, engine: &RefCell<romacs_layout::LayoutEngine>,
                    paints: Paints<'_>) -> Result<(), String> {
    if !host.borrow().roots.active() { return Ok(()); }
    let selected = vm.selected_root_id();
    for root in vm.native_roots().into_iter().filter(|r| r.visible) {
        let id = root.id;
        if id == selected { continue; }
        romacs_layout_input::cancel::check()?;
        let lost = paints.images.borrow().must_repaint(paints.sender, id);
        let current = !lost && !stale(vm, host, id);
        if vm.root_size(id).is_none() { continue; }
        if current && host.borrow_mut().roots.keep_peer(vm, id, None)? { continue; }
        // Titles, tab captions and mode lines can delete their own frame, and
        // a title that waits reads its new size.
        crate::title::peer(vm, paints.sender, host, id);
        let Some((width, height)) = vm.host_size(id) else { continue };
        let result = vm.frame_snapshot_of(id, width, height);
        if vm.root_size(id).is_none() { continue; }
        let snapshot = result?;
        let frame = Frame { snapshot: Rc::new(snapshot), selected: None };
        let accepted = vm.display_acceptance()?;
        if !lost && host.borrow_mut().roots.keep_peer(vm, id, Some(&frame))? {
            if let Some(w) = host.borrow_mut().roots.windows.get_mut(&id) { w.accepted = Some(accepted); }
            continue;
        }
        let p = next_presentation(host)?;
        let shown = paint(&mut engine.borrow_mut(), vm, paints, p, frame, Wait::Peer, &mut None)?;
        host.borrow_mut().roots.panels.painted(&shown.frame.snapshot, p);
        if let Some(w) = host.borrow_mut().roots.windows.get_mut(&id) {
            w.accepted = Some(accepted);
            w.pending = Some(p);
            w.shown = Some(shown);
        }
    }
    Ok(())
}

/// Ignore events already queued when Lisp deleted their frame.
pub(super) fn close(vm: &mut Vm, root: u64) -> Result<bool, String> {
    if !vm.native_roots().iter().any(|r| r.id == root) { return Ok(true); }
    vm.close_root(root)
}

pub(super) fn handles_window_event(event: &crate::InputEvent) -> bool {
    matches!(
        event,
        crate::InputEvent::WindowFailed { .. }
            | crate::InputEvent::WindowResize { .. }
            | crate::InputEvent::WindowFocus { .. }
    )
}

pub(super) fn window_event(
    vm: &mut Vm,
    event: &crate::InputEvent,
    root: u64,
    host: &RefCell<prompt::Shared>,
) -> Result<(), String> {
    use crate::InputEvent;
    if !host.borrow().current_window(event) { return Ok(()); }
    if matches!(event, InputEvent::WindowFailed { .. }) {
        return vm.window_failed(root);
    }
    if vm.host_size(root).is_none() { return Ok(()); }
    match *event {
        InputEvent::WindowFocus { focused, .. } => vm.focus_root(root, focused),
        InputEvent::WindowResize { version, width, height, scale_factor, .. } if width > 0 && height > 0
            && vm.admit_resize(root, prompt::device_scale(scale_factor), version.stamp) => {
            vm.resize_root(root, width, height)
        }
        _ => Ok(()),
    }
}

#[cfg(test)]
mod resize_tests;

#[cfg(test)]
mod tests {
    use super::*;
    use romacs_vm::{CommandEvent, DisplayAcceptance, HostEvent, HostFrame, HostInput, PeerScene, WindowEnd};
    use romacs_vm_gui::turn_waits::TurnWaits;

    fn counting_hooks() -> Vm {
        let mut vm = crate::test_world::editor(crate::test_world::Boot::LOADUP.frame, "redisplay-hooks");
        vm.eval_source("(setq hook-count 0 pre-redisplay-function
            (lambda (_) (setq hook-count (1+ hook-count))))").unwrap();
        vm
    }

    #[test]
    fn selected_runs_hooks_once_even_when_inhibition_ends_after_prepare() {
        let mut vm = counting_hooks();
        let mut waits = TurnWaits::default();
        for (inhibit, before) in [("nil", 1), ("t", 0)] {
            vm.eval_source(&format!("(setq hook-count 0 inhibit-redisplay {inhibit})")).unwrap();
            let prepared = prepare(&mut vm, &mut waits).unwrap();
            assert_eq!(vm.eval_source("hook-count").unwrap().as_integer().unwrap(), before);
            vm.eval_source("(setq inhibit-redisplay nil)").unwrap();
            let root = vm.selected_root_id();
            selected(&mut vm, root, prepared, |_| {}).unwrap().unwrap();
            assert_eq!(vm.eval_source("hook-count").unwrap().as_integer().unwrap(), 1);
        }
    }

    #[test]
    fn a_hidden_selected_root_leaves_the_next_read_its_hooks() {
        let mut vm = counting_hooks();
        let roots = Roots { initialized: true, ..Roots::default() };
        assert!(prepare(&mut vm, &mut TurnWaits::default()).unwrap());
        assert!(!roots.visible(vm.selected_root_id()));
        assert_eq!(vm.eval_source("hook-count").unwrap().as_integer().unwrap(), 1);
        vm.frame_snapshot(1200, 800).unwrap();
        assert_eq!(vm.eval_source("hook-count").unwrap().as_integer().unwrap(), 2);
    }

    #[test]
    fn a_fresh_quit_before_selection_leaves_the_next_read_its_hooks() {
        use romacs_layout_input::cancel;
        let mut vm = counting_hooks();
        let stopped = cancel::with_probe(vm.redisplay_probe(), || {
            let prepared = prepare(&mut vm, &mut TurnWaits::default())?;
            let root = vm.selected_root_id();
            let signal = vm.quit_signal();
            signal.set_busy(false);
            assert!(!signal.interrupt());
            cancel::check()?;
            selected(&mut vm, root, prepared, |_| {}).map(|_| ())
        });
        assert_eq!(stopped.unwrap_err(), cancel::STOPPED);
        assert_eq!(vm.eval_source("hook-count").unwrap().as_integer().unwrap(), 1);
        vm.frame_snapshot(1200, 800).unwrap();
        assert_eq!(vm.eval_source("hook-count").unwrap().as_integer().unwrap(), 2);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn window_warnings_do_not_wait_for_stderr() {
        use rustix::fs::{Mode, OFlags, open};
        use std::{os::fd::AsRawFd, process::Command};

        // Use the child's own stderr, prepared as in configure_trace, without
        // changing the descriptor or process-wide sink of parallel tests.
        const CHILD: &str = "ROMACS_WINDOW_WARNING_CHILD";
        if std::env::var_os(CHILD).is_some() {
            romacs_vm_gui::stderr::prepare_diagnostics();
            window_warnings();
            return;
        }
        let mut command = Command::new(std::env::current_exe().unwrap());
        command.args(["--exact", "roots::tests::window_warnings_do_not_wait_for_stderr", "--nocapture"]).env(CHILD, "1");
        let healthy = command.output().unwrap();
        let log = String::from_utf8_lossy(&healthy.stderr);
        assert!(healthy.status.success() && log.contains("romacs: server window: rejected\n"), "{log}");
        assert!(log.contains("romacs: render stalled: presentation 7 undrawn for 2.5s"), "{log}");

        let (reader, writer) = std::io::pipe().unwrap();
        let path = format!("/proc/self/fd/{}", writer.as_raw_fd());
        let fill = open(path, OFlags::WRONLY | OFlags::NONBLOCK, Mode::empty()).unwrap();
        while rustix::io::write(&fill, &[0; 4096]).is_ok() {}
        assert_eq!(rustix::io::write(&fill, &[0]), Err(rustix::io::Errno::AGAIN));
        let mut child = command.stderr(writer).stdout(std::process::Stdio::piped()).spawn().unwrap();
        let deadline = std::time::Instant::now() + Duration::from_secs(5);
        while child.try_wait().unwrap().is_none() && std::time::Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(10));
        }
        if child.try_wait().unwrap().is_none() {
            let _ = child.kill();
            child.wait().unwrap();
            panic!("window warning blocked on stderr");
        }
        drop(reader);
        let output = child.wait_with_output().unwrap();
        assert!(output.status.success() && String::from_utf8_lossy(&output.stdout).contains("1 passed"));
    }

    #[cfg(target_os = "linux")]
    fn window_warnings() {
        let (tx, ready) = crossbeam_channel::bounded(1);
        let server = prompt::ServerWindow {
            state: prompt::ServerState::Opening { version: SizeVersion::default(), root: INITIAL_FRAME, ready, watched: true },
            title: "Romacs".into(),
        };
        let mut shared = prompt::Shared { server: Some(server), opening_id: 1, ..prompt::Shared::default() };
        tx.send(Err("rejected".into())).unwrap();
        assert!(!shared.poll_server());
        assert_eq!(shared.window_results, [(1, Err("Server window failed: rejected".into()))]);
        warn_undrawn(7, Duration::from_millis(2500));
    }

    #[test]
    fn cancelled_initial_window_replies_retire_without_activating_peer_tracking() {
        let mut shared = prompt::Shared {
            server: Some(prompt::ServerWindow { state: prompt::ServerState::Hidden, title: "romacs".into() }),
            ..prompt::Shared::default()
        };
        let (old, cancelled) = crossbeam_channel::bounded(1);
        let (new, ready) = crossbeam_channel::bounded(1);
        shared.roots.closing(cancelled);
        shared.open_server(INITIAL_FRAME, ready, SizeVersion::default());
        new.send(Ok(())).unwrap();
        assert!(shared.poll_server());
        assert_eq!(shared.roots.closing.len(), 1);
        old.send(Ok(())).unwrap();
        assert!(!shared.poll_server());
        assert!(shared.roots.closing.is_empty());
        assert!(!shared.roots.active());
        assert!(shared.can_paint());
    }

    struct Reader(Roots);

    impl HostInput for Reader {
        fn top_level_frames(&mut self) -> bool { true }
        fn input_pending(&mut self) -> bool { false }
        fn next_event(&mut self, _: Option<Duration>) -> Result<HostEvent, String> {
            Ok(HostEvent::Key(CommandEvent::Character(120)))
        }
        fn redisplay(&mut self, _: HostFrame) -> Result<Vec<WindowEnd>, String> { Ok(vec![]) }
        fn peer_scene(&mut self, id: u64) -> PeerScene { self.0.peer_scene(id) }
        fn redisplay_peer(&mut self, _: romacs_vm::NativeRoot, frame: FrameSnapshot, _: Option<String>, accepted: DisplayAcceptance) -> Result<Rc<[WindowEnd]>, String> {
            assert!(self.0.snapshot(frame.id).is_none(), "the second read should reuse the peer");
            let frame = Rc::new(frame);
            let (_, ends) = romacs_layout::LayoutEngine::new()?.layout_frame(&frame, 1, None)?;
            self.0.opened(frame.id, SizeVersion::default());
            Ok(self.0.prompt_peer(frame, 1, ends, vec![], accepted))
        }
    }

    #[test]
    fn a_read_restores_a_current_peers_window_end_without_repainting() {
        let mut vm = Vm::new();
        vm.install_lisp_prelude().unwrap();
        vm.set_frame_geometry(800, 400, 20, 10).unwrap();
        vm.set_host_input(Some(Box::new(Reader(Roots::default()))));
        // The first hosted layout and a collection both invalidate snapshot keys.
        vm.display_apply_layout(&[]).unwrap();
        vm.set_collection_floor(usize::MAX);
        // A new frame inherits the current buffer, still nil in a bare VM.
        vm.eval_source(r#"(set-buffer (window-buffer))
            (setq peer (frame-selected-window (romacs--create-frame '((height . 10)))))
            (with-current-buffer (get-buffer-create "peer")
              (setq mode-line-format nil)
              (let ((i 0)) (while (< i 100) (insert "a line\n") (setq i (1+ i))))
              (goto-char 1)
              (set-window-buffer peer (current-buffer)))
            (read-event)"#).unwrap();
        assert_eq!(vm.eval_source("(eq (window-frame peer) (selected-frame))").unwrap(), romacs_vm::Fixed::NIL);
        let end = |vm: &mut Vm| vm.eval_source("(window-end peer)").unwrap().as_integer().unwrap();
        let painted = end(&mut vm);
        let limit = vm.eval_source("(with-current-buffer (window-buffer peer) (point-max))").unwrap().as_integer().unwrap();
        assert!(1 < painted && painted < limit);
        vm.eval_source("(set-window-buffer peer (window-buffer peer))").unwrap();
        assert_eq!(end(&mut vm), limit);
        vm.eval_source("(read-event)").unwrap();
        assert_eq!(end(&mut vm), painted);
    }

    fn peer_with_band_buttons() -> (Vm, romacs_vm::NativeRoot) {
        let mut vm = Vm::new();
        vm.install_lisp_prelude().unwrap();
        vm.set_frame_geometry(800, 400, 20, 10).unwrap();
        vm.set_host_input(Some(Box::new(Reader(Roots::default()))));
        vm.display_apply_layout(&[]).unwrap();
        vm.set_collection_floor(usize::MAX);
        vm.eval_source(r#"(set-buffer (window-buffer))
            (setq peer (frame-selected-window (romacs--create-frame '((height . 10)))))
            (with-current-buffer (get-buffer-create "A")
              (insert "one")
              (setq mode-line-format (propertize "Z" 'help-echo "A"
                    'local-map '(keymap (mode-line . (keymap (mouse-1 . click-a))))))
              (set-window-buffer peer (current-buffer)))
            (with-current-buffer (get-buffer-create "B")
              (insert "two")
              (setq mode-line-format (propertize "Z" 'help-echo "B"
                    'local-map '(keymap (mode-line . (keymap (mouse-1 . click-b)))))))"#).unwrap();
        let root = vm.native_roots().into_iter().find(|r| r.id != vm.selected_root_id()).unwrap();
        (vm, root)
    }

    #[test]
    fn skipped_peer_layout_cannot_publish_replacement_band_bindings() {
        use romacs_layout_input::cancel;
        let (mut vm, root) = peer_with_band_buttons();
        let snapshot = |vm: &mut Vm| Rc::new(vm.frame_snapshot_of(root.id, root.width, root.height).unwrap());
        let hit = |vm: &mut Vm| vm.eval_source("(let ((p (romacs--window-line-string-at peer nil 2)))
            (and p (list (get-text-property (cdr p) 'help-echo (car p))
                         (lookup-key (get-text-property (cdr p) 'local-map (car p)) [mode-line mouse-1]))))").unwrap().display().unwrap();
        let mut engine = romacs_layout::LayoutEngine::new().unwrap();
        let mut roots = Roots::default();
        roots.opened(root.id, SizeVersion::default());
        let first = snapshot(&mut vm);
        let (_, ends) = engine.layout_frame(&first, 1, None).unwrap();
        vm.display_apply_layout(&ends).unwrap();
        roots.prompt_peer(first, 1, ends, vec![], vm.display_acceptance().unwrap());
        let scene = roots.peer_scene(root.id);
        assert_eq!(hit(&mut vm), r#"("A" click-a)"#);
        assert!(!vm.peer_stale(&scene).unwrap());

        vm.eval_source(r#"(set-window-buffer peer (get-buffer "B"))"#).unwrap();
        let stopped = snapshot(&mut vm);
        let result = cancel::with_probe(|| true, || engine.layout_frame(&stopped, 2, None));
        assert_eq!(result.err().as_deref(), Some(cancel::STOPPED));
        assert_eq!(hit(&mut vm), "nil");
        // Even replaying A's ends cannot accept the interrupted publication.
        assert!(roots.keep_peer(&mut vm, root.id, None).unwrap());
        assert_eq!(hit(&mut vm), "nil");
        assert!(vm.peer_stale(&scene).unwrap());

        let retry = Frame { snapshot: snapshot(&mut vm), selected: None };
        assert!(!roots.keep_peer(&mut vm, root.id, Some(&retry)).unwrap());
        let (_, next_ends) = engine.layout_frame(&retry.snapshot, 3, None).unwrap();
        assert_eq!(hit(&mut vm), "nil");
        vm.display_apply_layout(&next_ends).unwrap();
        assert_eq!(hit(&mut vm), r#"("B" click-b)"#);

        roots.prompt_peer(retry.snapshot, 3, next_ends, vec![], vm.display_acceptance().unwrap());
        let equal = Frame { snapshot: snapshot(&mut vm), selected: None };
        assert!(roots.keep_peer(&mut vm, root.id, Some(&equal)).unwrap());
        assert!(!vm.peer_stale(&roots.peer_scene(root.id)).unwrap());
    }

    #[test]
    fn a_kept_peer_restores_its_window_ends() {
        let mut vm = Vm::new();
        vm.set_frame_geometry(800, 400, 20, 10).unwrap();
        vm.eval_source(r#"(set-buffer (get-buffer-create "peer"))
            (setq mode-line-format nil)
            (let ((i 0)) (while (< i 100) (insert "a line\n") (setq i (1+ i))))
            (goto-char 1) (set-window-buffer nil (current-buffer))"#).unwrap();
        let id = vm.selected_root_id();
        let snapshot = |vm: &mut Vm| Rc::new(vm.frame_snapshot_of(id, 800, 400).unwrap());
        let painted = snapshot(&mut vm);
        let (_, ends) = romacs_layout::LayoutEngine::new().unwrap().layout_frame(&painted, 1, None).unwrap();
        vm.display_apply_layout(&ends).unwrap();
        let end = |vm: &mut Vm| vm.eval_source("(window-end)").unwrap().as_integer().unwrap();
        let painted_end = end(&mut vm);
        let limit = vm.eval_source("(point-max)").unwrap().as_integer().unwrap();
        assert!(painted_end < limit);
        let mut roots = Roots::default();
        roots.opened(id, SizeVersion::default());
        roots.prompt_peer(painted, 1, ends, vec![], vm.display_acceptance().unwrap());

        let frame = |vm: &mut Vm| Frame { snapshot: snapshot(vm), selected: None };
        for rebuild in [false, true] {
            vm.eval_source("(set-window-buffer nil (current-buffer))").unwrap();
            assert_eq!(end(&mut vm), limit, "the reset must discard the painted end");
            let next = rebuild.then(|| frame(&mut vm));
            assert!(roots.keep_peer(&mut vm, id, next.as_ref()).unwrap());
            assert_eq!(end(&mut vm), painted_end);
        }
        vm.eval_source("(erase-buffer)").unwrap();
        let changed = frame(&mut vm);
        assert!(!roots.keep_peer(&mut vm, id, Some(&changed)).unwrap());
    }

    #[test]
    fn a_kept_peer_delivers_display_diagnostics() {
        let mut vm = Vm::new();
        vm.eval_source(r#"(insert "text") (goto-char 1)"#).unwrap();
        let painted = Rc::new(vm.frame_snapshot(640, 480).unwrap());
        let id = painted.id;
        let mut roots = Roots::default();
        roots.opened(id, SizeVersion::default());
        roots.prompt_peer(painted, 1, vec![], vec![], vm.display_acceptance().unwrap());
        vm.eval_source(r#"(overlay-put (make-overlay 1 2) 'display '(when (identity t) . "ignored")) (force-window-update)"#).unwrap();
        let next = Frame { snapshot: Rc::new(vm.frame_snapshot(640, 480).unwrap()), selected: None };
        assert!(roots.keep_peer(&mut vm, id, Some(&next)).unwrap());
        assert!(vm.take_display_diagnostics().is_empty(), "a kept peer must deliver the overlay warning");
    }
}
