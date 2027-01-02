//! End-of-pass redisplay and wait policy for a live session.
use super::{CommandLoop, retry::Redisplay};
use crate::{cycle_ended, echo, exit, host_wait, next_presentation, pass_done, presentation, prompt, queue,
            quit, roots, run_non_command, service_unread_yield, shutdown_editor, timers};
use crate::render::{Wait, changed_frame, paint};
use romacs_display_protocol::frame_time::observe_platform_now;
use romacs_vm::Vm;
use romacs_vm_gui::live_image;
use std::time::{Duration, Instant};

/// Say why a shown text's dictionaries newly failed to load, as an error of
/// a timer is said: the idle pass shows it.
fn tell_spell_problems(vm: &mut Vm) {
    for problem in vm.take_spell_notices() {
        let _ = echo::say(vm, &format!("Flyspell: {problem}"));
    }
}

impl CommandLoop<'_> {
    pub(super) fn after_batch(&mut self, vm: &mut Vm, unread_budget: usize) -> Result<Option<exit::Exit>, String> {
        let host = self.session.host;
        let sender = self.session.sender;
        let paints = self.session.paints();
        // A paint retired this pass lets the idle auto-save in, though a
        // repainting timer has already submitted the next.
        roots::synchronize(vm, paints, &mut self.view.presentation)?;
        let retired = roots::retire_selected(paints, &mut self.view.presentation, &self.previous);
        if retired { host.borrow_mut().first_paint(); }
        host.borrow_mut().question_drawn((self.view.presentation.in_flight().is_none(), self.view.presentation.pending()));
        self.settle_layout(vm)?;
        host.borrow_mut().finish_launch(sender.input())?;
        // Pixels landed, a parse a window waits on did, a spell check
        // changed what a window marks, a publication left images to
        // send, or the renderer lost its images (a device reset woke
        // this wait): paint again. Each lands whatever the others did.
        let (images, parsed, spelled) = (vm.land_images()?, vm.land_treesit(), vm.land_spell());
        if images || parsed || spelled || self.session.images.borrow().behind(sender.as_ref()) { self.view.presentation.changed(); }
        tell_spell_problems(vm);
        let redraw = self.view.presentation.after_batch(host.borrow().roots.independent()) && host.borrow().can_paint();
        if redraw {
            let ended = self.redisplay(vm)?;
            if self.retries.at_once(ended) { return Ok(None); }
        }
        pass_done(vm, &mut host.borrow_mut().trace);
        // A frame left work for the next: built at once when nothing in
        // flight will wake the loop (a kept frame that matched the last).
        if vm.deferred_parse_done() && self.view.presentation.owe() && !self.retries.exhausted() { return Ok(None); }
        if !self.view.presentation.due() || self.retries.exhausted() { self.finger.release(&mut queue(host), false); }
        if queue(host).is_empty() && sender.input().is_empty() && !vm.unread_pending() {
            return self.idle(vm, retired);
        }
        if (unread_budget == 0 && vm.unread_pending()) || vm.host_key_pending() || self.retries.exhausted() {
            // An unread batch spent its budget, or keys came during this
            // one and may never stop, as may the events of frames that
            // Lisp makes at each redisplay: service ready process output
            // and ripe non-idle timers without entering idle mode.
            let lent = self.view.lend();
            if let Some(end) = service_unread_yield(vm, host, lent, &mut self.waits, &mut self.trigger, &self.previous, sender)? {
                return shutdown_editor(vm, sender, end).map(Some);
            }
            self.retries.renew();
        }
        Ok(None)
    }

    /// Whether a planned restart's layout is on screen (prompt/discard.rs):
    /// the launch screen gives way to it, and typing acts again.
    fn settle_layout(&mut self, vm: &mut Vm) -> Result<(), String> {
        let host = self.session.host;
        if !host.borrow().discards() { return Ok(()); }
        let sender = self.session.sender;
        prompt::take_arrivals(&mut host.borrow_mut(), sender.input(), Some(sender.input_cutoff()));
        let awaited = vm.variable_non_nil("warm-restart-windows-awaited") == Some(true);
        let now = observe_platform_now();
        if host.borrow_mut().layout_awaited(awaited, now) { self.view.presentation.changed(); }
        // The steps the launch screen showed go on in the card.
        if host.borrow_mut().screen_gone() {
            vm.eval_source("(if (fboundp 'romacs-gui-loadup--progress-view) (romacs-gui-loadup--progress-view nil))")?;
        }
        let paint = (self.view.presentation.in_flight().is_none(), self.view.presentation.pending());
        let dropped = host.borrow_mut().layout_shown(paint, now).unwrap_or(0);
        if dropped > 0 {
            vm.eval_source(&format!("(if (fboundp 'warm-restart-typed-dropped) (warm-restart-typed-dropped {dropped}))"))?;
        }
        Ok(())
    }

    /// A vanished root or a new C-g leaves the last paint in place and the
    /// frame still to paint, without settling pending typing.
    fn redisplay(&mut self, vm: &mut Vm) -> Result<Redisplay, String> {
        let probe = vm.redisplay_probe();
        match romacs_layout_input::cancel::with_probe(probe, || self.redisplay_cycle(vm)) {
            Err(error) if error == romacs_layout_input::cancel::STOPPED => {
                vm.deferred_parse_done();
                self.view.presentation.changed();
                Ok(Redisplay::Stopped)
            }
            result => result,
        }
    }

    fn redisplay_cycle(&mut self, vm: &mut Vm) -> Result<Redisplay, String> {
        let host = self.session.host;
        let sender = self.session.sender;
        let paints = self.session.paints();
        let snapshot_start = Instant::now();
        let prepared = roots::prepare(vm, &mut self.waits)?;
        // Hooks may have changed the set of frames before the first snapshot.
        roots::synchronize(vm, paints, &mut self.view.presentation)?;
        let root = vm.selected_root_id();
        roots::peers(vm, host, &self.session.engine, paints)?;
        let result = if host.borrow().roots.visible(root) {
            let Some(next) = roots::selected(vm, root, prepared, |vm| crate::title::consider(vm, sender, host))? else {
                vm.redisplay_done(snapshot_start.elapsed());
                self.view.presentation.changed();
                return Ok(Redisplay::Spoiled);
            };
            romacs_layout_input::cancel::check()?;
            let snapshot_ns = snapshot_start.elapsed().as_nanos();
            let lost = self.session.images.borrow().must_repaint(sender.as_ref(), next.snapshot.id);
            let painted_id = host.borrow().painted.as_ref().map_or(0, |p| p.2);
            if let Some(next) = changed_frame(vm, &self.previous, next, painted_id, lost)? {
                self.trigger.changed(vm, &self.view.presentation);
                let presentation = next_presentation(host)?;
                self.previous = paint(&mut self.session.engine.borrow_mut(), vm, paints, presentation, next, Wait::No, &mut self.paint_timings)?;
                Some((snapshot_start, snapshot_ns, presentation))
            } else { None }
        } else { None };
        // Once a scene was submitted its receipt belongs to this cycle.
        if result.is_none() { romacs_layout_input::cancel::check()?; }
        host.borrow_mut().roots.clear_peer(root);
        self.trigger.accept(vm)?;
        // The evaluator's part: the frame's snapshot, layout and
        // submission; the render thread draws it meanwhile.
        vm.redisplay_done(snapshot_start.elapsed());
        cycle_ended(result, &mut self.view.presentation, vm, host, &mut self.paint_timings);
        Ok(Redisplay::Done)
    }

    fn idle(&mut self, vm: &mut Vm, retired: bool) -> Result<Option<exit::Exit>, String> {
        let host = self.session.host;
        let sender = self.session.sender;
        // It came during the redisplay: the loop's top runs it.
        if vm.debug_event_waiting() { return Ok(None); }
        // read_char: with no key to read, idle and run ripe timers;
        // after any ran, check again before blocking, redisplaying
        // if it left the frame stale (trigger.rs).
        // A timer may read input (`read-event' with a timeout, a
        // prompt) as a command may, so it gets the same handoff.
        let auto_save = retired || self.view.presentation.in_flight().is_none()
            || self.view.presentation.stalled(presentation::render_stall(), Instant::now());
        let seen = self.looks.seen(sender, &host.borrow());
        let lent = self.view.lend();
        // Timers run non-command Lisp: the first C-g queues as an
        // ordinary key (like GNU's inhibit-quit), and a second C-g
        // while the same pass is still running force-quits it.
        let Some(idle) = run_non_command(vm, host, lent, sender, |vm| {
            let mut idle = timers::idle_turns(vm, &mut self.waits, auto_save)?;
            let (changed, next) = self.looks.turn(vm, &mut self.waits, seen, Instant::now())?;
            idle.ran |= changed;
            idle.delay = timers::sooner(idle.delay, next);
            Ok(idle)
        })? else {
            return shutdown_editor(vm, sender, exit::Exit::new("window-close", "", 0)).map(Some);
        };
        let idle = idle.unwrap_or_else(|error| {
            let _ = echo::say(vm, &format!("Timer: {error}"));
            timers::Idle { ran: true, message: true, delay: None }
        });
        self.retries.renew();
        // After any ran, check again before blocking.
        if idle.ran || idle.message {
            if idle.message { echo::sync_current_message(vm)?; }
            // What the message changed on screen (its toast, the
            // echo area's text) the trigger's check sees; a message
            // sent again shows as it was and asks for no cycle.
            self.trigger.after_lisp(vm, false, &mut self.view.presentation, &self.previous, sender, host)?;
            return Ok(None);
        }
        // An event the idle pass took from the channel to see it
        // (`input-pending-p', an idle collection giving way to a
        // key) is queued here now: read it rather than wait.
        if !queue(host).is_empty() { return Ok(None); }
        // A C-g typed in a waiting command's buffer, or a claim handed
        // to one, resumes it at the top.
        if vm.parked_prompt().is_some() { host.borrow_mut().prompt_quits(|root| vm.quit_prompt_wait(root)); }
        if vm.turn_wakes_pending() { return Ok(None); }
        if !self.waits.is_empty() && super::TurnWaits::closed_prefixes(vm).next().is_some() { return Ok(None); }
        Ok(self.wait(vm, idle.delay))
    }

    /// A user signal `debug-on-event` names enters the debugger.
    pub(super) fn debug_event(&mut self, vm: &mut Vm) -> Result<Option<exit::Exit>, String> {
        if !vm.debug_event_waiting() { return Ok(None); }
        let host = self.session.host;
        let sender = self.session.sender;
        let lent = self.view.lend();
        let Some(ran) = run_non_command(vm, host, lent, sender, Vm::run_debug_event)? else {
            return Ok(Some(exit::Exit::new("window-close", "", 0)));
        };
        if let Err(error) = ran { echo::show(vm, &error)?; }
        self.trigger.after_lisp(vm, true, &mut self.view.presentation, &self.previous, sender, host)?;
        Ok(None)
    }

    fn wait(&self, vm: &mut Vm, delay: Option<Duration>) -> Option<exit::Exit> {
        let host = self.session.host;
        let sender = self.session.sender;
        // read_char's wait_reading_process_output also selects on
        // the processes: one ready wakes the loop to read it.
        let mut processes = vm.process_wait_fds();
        processes.extend(self.waits.fds());
        // A termination or debug signal whose wake other work took: back to the top.
        if crate::termination_pending() || vm.debug_event_waiting() { return None; }
        if vm.take_quit_key() { host.borrow_mut().enqueue(quit::quit_key(vm.selected_root_id())); return None; }
        // A live image's pass steps here first, while nothing else is due.
        let next = timers::sooner(self.view.presentation.wait(presentation::render_stall(), Instant::now()), delay);
        let next = timers::sooner(next, host.borrow().discard_wait());
        let turn = self.waits.deadline().map(|deadline| deadline.saturating_duration_since(Instant::now()));
        match live_image::wait(vm, sender.input(), &self.session.native_ready, timers::sooner(next, turn), &processes) {
            host_wait::Wake::Input(event) => if !sender.input_discarded(&event) { host.borrow_mut().enqueue(event); },
            host_wait::Wake::Closed => return Some(exit::Exit::new("host-input-closed", "", 1)),
            host_wait::Wake::Native | host_wait::Wake::Process | host_wait::Wake::Timeout => {},
        }
        None
    }
}

#[cfg(test)]
mod spell {
    use super::*;
    use crate::test_world::{Boot, editor};
    use std::sync::{Arc, mpsc};

    /// A pass over a frame showing a new LINE: its check sent, answered and
    /// landed, then told. Whether a mark changed.
    fn pass(vm: &mut Vm, woken: &mpsc::Receiver<()>, line: &str) -> bool {
        vm.eval_source(&format!(r#"(with-current-buffer "spell" (goto-char (point-max)) (insert "{line}\n"))"#)).unwrap();
        vm.frame_snapshot(1200, 800).unwrap();
        while woken.try_recv().is_ok() {}
        vm.dispatch_spell();
        woken.recv_timeout(Duration::from_secs(10)).expect("the check answered");
        let changed = vm.land_spell();
        tell_spell_problems(vm);
        changed
    }

    /// A broken dictionary's text, in two windows, says so in the echo area
    /// once, and the passes after it say nothing more.
    #[test]
    fn a_broken_dictionary_reaches_the_echo_area_once() {
        let mut vm = editor(Boot::LOADUP.frame, "spell-notice");
        vm.set_echo_area_host(true);
        let (wake, woken) = mpsc::channel();
        vm.set_background_wake(Arc::new(move || { let _ = wake.send(()); }));
        let dir = tempfile::tempdir().unwrap();
        let [aff, dic] = ["t.aff", "t.dic"].map(|file| dir.path().join(file));
        std::fs::write(&aff, "SET UTF-8\n").unwrap();
        std::fs::write(&dic, b"1\nhe\xffllo\n").unwrap();
        let (aff, dic) = (aff.display().to_string(), dic.display().to_string());
        vm.eval_source(&format!(r#"(progn (setq timer-list nil timer-idle-list nil) (message nil)
            (switch-to-buffer "spell") (split-window)
            (romacs-spell-set-languages (list (list "t" {aff:?} {dic:?} nil))))"#)).unwrap();
        echo::sync_current_message(&mut vm).unwrap();

        assert!(!pass(&mut vm, &woken, "hello qwzx"));
        assert!(vm.echo_area_message_unshown(), "the idle pass shows it");
        echo::sync_current_message(&mut vm).unwrap();
        let shown = echo::text(&mut vm).unwrap();
        assert!(shown.starts_with("Flyspell: ") && shown.contains("UTF-8"), "{shown}");
        assert!(!pass(&mut vm, &woken, "jkzq"));
        assert!(!vm.echo_area_message_unshown(), "nothing new to say");
        let logged = vm.eval_source(r#"(with-current-buffer (messages-buffer) (list (count-matches "^Flyspell: " (point-min) (point-max))
            (count-matches "times\\]" (point-min) (point-max))))"#).unwrap();
        assert_eq!(logged.display().unwrap(), "(1 0)");
    }
}
