//! Each frame's own buffer order (frame.h `buffer_list`,
//! `buried_buffer_list`): the buffers selected in the frame and those buried
//! in it, the latest first. `buffer-list` and `other-buffer` of a frame read
//! them before the buffer list, and they are its `buffer-list` and
//! `buried-buffer-list` parameters, which tab-bar.el saves per tab. A
//! record, a bury and a kill move the buffer list (`buffer_order.rs`) and the
//! frames' lists together, as buffer.c's do.
use crate::{HashSet, Result, Value, Vm, tails::TailWalk};

/// A frame's two buffer lists, Lisp lists it owns and shares as its
/// parameters' values, edited in place as GNU's `delq` edits them.
#[derive(Clone, Copy, romacs_snapshot::Snapshot)]
pub(crate) struct FrameBuffers {
    /// Buffers selected in the frame, the latest first.
    pub list: Value,
    /// Buffers buried in the frame, the latest first.
    pub buried: Value,
}

impl FrameBuffers {
    /// No buffer selected or buried yet.
    pub(crate) const NONE: Self = Self { list: Value::NIL, buried: Value::NIL };
}

impl Vm {
    /// buffer.c `record_buffer`: BUFFER, when in the buffer list, first in it
    /// and in the selected frame's list.
    pub(crate) fn record_buffer_model(&mut self, buffer: Value) -> Result<()> {
        let Some(node) = self.order_node(buffer) else { return Ok(()) };
        self.lead_order_node(node);
        self.record_frame_buffer(buffer)
    }
    /// `Fbury_buffer_internal`: BUFFER, when in the buffer list, moves to its
    /// end and to the front of the selected frame's buried list. A killed
    /// buffer is in no list and stays out (GNU's own crashes).
    pub(crate) fn bury_buffer_model(&mut self, buffer: Value) -> Result<()> {
        let Some(node) = self.order_node(buffer) else { return Ok(()) };
        self.bury_order_node(node);
        self.bury_frame_buffer(buffer)
    }
    /// BUFFER leaves the buffer list and every frame's lists (its kill).
    pub(crate) fn unlist_buffer(&mut self, buffer: Value) -> Result<()> {
        if let Ok(state) = self.buffer_state_mut(buffer) && let Some(node) = state.order_node.take() {
            self.release_order_node(node);
        }
        self.discard_frame_buffer(buffer)
    }
    /// A new frame's lists, BUFFER its first (frame.c `make_frame`).
    pub(super) fn frame_buffers_showing(&mut self, buffer: Value) -> FrameBuffers {
        if buffer == Value::NIL { return FrameBuffers::NONE; }
        self.note_frame_listed(buffer);
        FrameBuffers { list: self.alloc_cons(buffer, Value::NIL), buried: Value::NIL }
    }
    /// BUFFER is, or was, in a frame's list (`KillHints::frame_listed`).
    fn note_frame_listed(&mut self, buffer: Value) {
        if let Ok(state) = self.buffer_state_mut(buffer) { state.kill_hints.set_frame_listed(); }
    }
    fn frame_buffers(&self, frame: Value) -> Result<FrameBuffers> {
        Ok(self.frame(frame)?.buffers)
    }
    fn set_frame_buffers(&mut self, frame: Value, buffers: FrameBuffers) -> Result<()> {
        self.frame_mut(frame)?.buffers = buffers;
        Ok(())
    }
    /// `record_buffer`'s frame half (buffer.c:2238): BUFFER first in the
    /// selected frame's list and out of its buried one. A buffer already
    /// first, and buried nowhere, leaves both as they are.
    fn record_frame_buffer(&mut self, buffer: Value) -> Result<()> {
        let frame = self.frame_value_peek();
        if frame == Value::UNBOUND { return Ok(()); }
        self.note_frame_listed(buffer);
        let FrameBuffers { list, buried } = self.frame_buffers(frame)?;
        let first = self.cons_pair(list).is_ok_and(|(head, _)| head == buffer);
        let list = if first { list } else {
            let rest = self.discard_buffer_from_list(buffer, list, false)?;
            self.alloc_cons(buffer, rest)
        };
        let buried = self.discard_buffer_from_list(buffer, buried, false)?;
        self.set_frame_buffers(frame, FrameBuffers { list, buried })
    }
    /// `Fbury_buffer_internal`'s frame half (buffer.c:2274): BUFFER leaves the
    /// selected frame's list and is the first of its buried one.
    fn bury_frame_buffer(&mut self, buffer: Value) -> Result<()> {
        let frame = self.frame_value_peek();
        if frame == Value::UNBOUND { return Ok(()); }
        self.note_frame_listed(buffer);
        let FrameBuffers { list, buried } = self.frame_buffers(frame)?;
        let list = self.discard_buffer_from_list(buffer, list, false)?;
        let rest = self.discard_buffer_from_list(buffer, buried, false)?;
        let buried = self.alloc_cons(buffer, rest);
        self.set_frame_buffers(frame, FrameBuffers { list, buried })
    }
    /// `frames_discard_buffer` (frame.c:3795): BUFFER, killed, leaves every
    /// live frame's lists. A buffer no list ever held, a temp buffer, has
    /// none to leave.
    fn discard_frame_buffer(&mut self, buffer: Value) -> Result<()> {
        if !self.buffer_state(buffer).is_ok_and(|s| s.kill_hints.frame_listed()) { return Ok(()); }
        for frame in self.frames() {
            let FrameBuffers { list, buried } = self.frame_buffers(frame)?;
            let list = self.discard_buffer_from_list(buffer, list, false)?;
            let buried = self.discard_buffer_from_list(buffer, buried, false)?;
            self.set_frame_buffers(frame, FrameBuffers { list, buried })?;
        }
        Ok(())
    }
    /// `modify-frame-parameters` of `buffer-list` (BURIED false) or
    /// `buried-buffer-list`: FRAME's list is VALUE's live buffers, in order,
    /// in a list of its own (frame.c:3957).
    pub(crate) fn set_frame_buffer_list(&mut self, frame: Value, buried: bool, value: Value) -> Result<()> {
        let mut live = Vec::new();
        let mut tail = value;
        let mut walk = TailWalk::new(value);
        while let Ok((buffer, rest)) = self.cons_pair(tail) {
            if self.buffer_state(buffer).is_ok_and(|s| s.live) {
                self.note_frame_listed(buffer);
                live.push(buffer);
            }
            if walk.cycle(rest) { break; }
            tail = rest;
        }
        let list = self.list_value(&live);
        let mut buffers = self.frame_buffers(frame)?;
        if buried { buffers.buried = list } else { buffers.list = list }
        self.set_frame_buffers(frame, buffers)
    }
    /// FRAME's `buffer-list` and `buried-buffer-list` parameters' values.
    pub(crate) fn frame_buffer_lists(&self, frame: Value) -> Result<[Value; 2]> {
        let FrameBuffers { list, buried } = self.frame_buffers(frame)?;
        Ok([list, buried])
    }
    /// `Fbuffer_list` of FRAME (buffer.c:424): its list, then the other live
    /// buffers in the buffer list's order, then its buried list, oldest
    /// first.
    pub(crate) fn frame_buffer_order(&self, frame: Value) -> Result<Vec<Value>> {
        let FrameBuffers { list, buried } = self.frame_buffers(frame)?;
        let first = self.list_values(list)?;
        let mut last = self.list_values(buried)?;
        last.reverse();
        let placed: HashSet<u64> = first.iter().chain(&last).map(|b| b.0).collect();
        let live = |b: &Value| self.buffer_state(*b).is_ok_and(|s| s.live);
        let rest = self.buffer_order.iter().filter(|b| live(b) && !placed.contains(&b.0));
        Ok(first.iter().copied().chain(rest).chain(last).collect())
    }
    /// The buffers `other-buffer` of FRAME weighs, in order (buffer.c:1773):
    /// FRAME's list, then the buffer list, read in place as the caller walks
    /// them, so a scan ends at its choice. The caller skips dead ones.
    pub(crate) fn other_buffer_candidates(&self, frame: Value) -> Result<impl Iterator<Item = Value> + '_> {
        let mut tail = self.frame_buffers(frame)?.list;
        let mut walk = TailWalk::new(tail);
        let listed = std::iter::from_fn(move || {
            let (buffer, rest) = self.cons_pair_if(tail)?;
            tail = if walk.cycle(rest) { Value::NIL } else { rest };
            Some(buffer)
        });
        Ok(listed.chain(self.buffer_order.iter()))
    }
}

#[cfg(test)]
mod tests {
    use crate::{Value, Vm};

    /// The kill of a buffer no frame's list held walks no frame's lists: one
    /// planted in the selected frame's list behind its flag's back is still
    /// there after the kill, while a buried buffer's kill drops it.
    #[test]
    fn a_never_listed_buffers_kill_walks_no_frame_list() {
        let mut vm = Vm::new();
        vm.ensure_windows().unwrap();
        let temp = vm.eval_source_raw("(setq fbl-temp (get-buffer-create \" *fbl-temp*\" t))").unwrap();
        vm.eval_source_raw("(bury-buffer-internal (setq fbl-buried (get-buffer-create \"fbl-buried\")))").unwrap();
        let frame = vm.selected_top_frame();
        let buried = vm.frame(frame).unwrap().buffers.buried;
        let planted = vm.alloc_cons(temp, buried);
        vm.frame_mut(frame).unwrap().buffers.buried = planted;
        vm.eval_source_raw("(progn (kill-buffer fbl-temp) (kill-buffer fbl-buried))").unwrap();
        let temp = vm.eval_source_raw("fbl-temp").unwrap();
        let frame = vm.selected_top_frame();
        assert_eq!(vm.list_values(vm.frame(frame).unwrap().buffers.buried).unwrap(), vec![temp]);
    }

    #[test]
    fn circular_frame_buffer_lists_terminate_on_kill_and_bury() {
        let mut vm = Vm::new();
        vm.ensure_windows().unwrap();
        let result = vm.eval_source(r#"(let* ((a (get-buffer-create "cyc-a"))
              (b (get-buffer-create "cyc-b"))
              (bl (list a b))
              (bur (list b a)))
            (setcdr (cdr bl) bl)
            (setcdr (cdr bur) bur)
            (modify-frame-parameters nil (list (cons 'buffer-list bl) (cons 'buried-buffer-list bur)))
            (let ((fl (frame-parameter nil 'buffer-list))
                  (fb (frame-parameter nil 'buried-buffer-list)))
              (setcdr (cdr fl) fl)
              (setcdr (cdr fb) fb))
            (bury-buffer-internal a)
            (let ((fl1 (frame-parameter nil 'buffer-list))
                  (fb1 (frame-parameter nil 'buried-buffer-list)))
              (setcdr fl1 fl1)
              (setcdr (cdr fb1) fb1)
              (kill-buffer b)
              (let ((fl2 (frame-parameter nil 'buffer-list))
                    (fb2 (frame-parameter nil 'buried-buffer-list))
                    (all (buffer-list (selected-frame))))
                (list (buffer-live-p a) (buffer-live-p b)
                      (null fl2) (equal fb2 (list a))
                      (not (null (memq a all))) (null (memq b all))))))"#).and_then(crate::Local::display);
        assert_eq!(result.as_deref(), Ok("(t nil t t t t)"));
    }

    fn make_lasso(vm: &mut Vm, prefix: &[Value], cycle: &[Value]) -> Value {
        let mut cyc = Value::NIL;
        let mut last_cyc = Value::NIL;
        for &v in cycle.iter().rev() {
            cyc = vm.alloc_cons(v, cyc);
            if last_cyc == Value::NIL { last_cyc = cyc; }
        }
        let at = vm.writable_cons(last_cyc).unwrap();
        vm.conses.set_cdr(at, cyc);
        let mut head = cyc;
        for &v in prefix.iter().rev() {
            head = vm.alloc_cons(v, head);
        }
        head
    }

    #[test]
    fn discard_buffer_from_list_severs_all_cyclic_shapes() {
        let mut vm = Vm::new();
        let (target, keep, a, b, c) = (
            Value::expect_fixnum(1), Value::expect_fixnum(2),
            Value::expect_fixnum(3), Value::expect_fixnum(4), Value::expect_fixnum(5),
        );
        let cases: &[(&[Value], &[Value], &[Value])] = &[
            (&[], &[target], &[]),
            (&[], &[keep, target], &[keep]),
            (&[], &[target, keep], &[keep]),
            (&[keep], &[target], &[keep]),
            (&[a], &[target, keep], &[a, keep]),
            (&[a], &[b, c], &[a, b, c]),
        ];
        for &(prefix, cycle, expected) in cases {
            let list = make_lasso(&mut vm, prefix, cycle);
            let cleaned = vm.discard_buffer_from_list(target, list, false).unwrap();
            assert_eq!(vm.list_values(cleaned).unwrap(), expected);
        }
        let prefix: Vec<Value> = (100..4196).map(Value::expect_fixnum).collect();
        let list = make_lasso(&mut vm, &prefix, &[target, keep]);
        let cleaned = vm.discard_buffer_from_list(target, list, false).unwrap();
        let mut expected = prefix;
        expected.push(keep);
        assert_eq!(vm.list_values(cleaned).unwrap(), expected);
    }

    #[test]
    fn circular_modify_frame_parameters_copies_live_buffers() {
        let mut vm = Vm::new();
        vm.ensure_windows().unwrap();
        let result = vm.eval_source(r#"(let* ((a (get-buffer-create "mfp-a"))
              (b (get-buffer-create "mfp-b"))
              (dead (get-buffer-create "mfp-dead"))
              (bl (list a dead b))
              (bur (list b)))
            (kill-buffer dead)
            (setcdr (cdr (cdr bl)) bl)
            (setcdr bur bur)
            (modify-frame-parameters nil (list (cons 'buffer-list bl) (cons 'buried-buffer-list bur)))
            (let ((fl (frame-parameter nil 'buffer-list))
                  (fb (frame-parameter nil 'buried-buffer-list)))
              (list (buffer-name (car fl)) (buffer-name (car (cdr fl))) (cdr (cdr fl))
                    (buffer-name (car fb)) (cdr fb))))"#).and_then(crate::Local::display);
        assert_eq!(result.as_deref(), Ok(r#"("mfp-a" "mfp-b" nil "mfp-b" nil)"#));
    }

    #[test]
    fn circular_buffer_list_terminates_in_other_buffer() {
        let mut vm = Vm::new();
        vm.ensure_windows().unwrap();
        let result = vm.eval_source(r#"(let* ((a (get-buffer-create "ob-a"))
              (b (get-buffer-create "ob-b")))
            (set-window-buffer nil a)
            (let ((fl (frame-parameter nil 'buffer-list)))
              (setcar fl a)
              (setcdr fl fl))
            (let ((plain (other-buffer a)))
              (modify-frame-parameters nil (list (cons 'buffer-predicate (lambda (buf) (eq buf b)))))
              (let ((fl (frame-parameter nil 'buffer-list)))
                (setcar fl a)
                (setcdr fl fl))
              (list (buffer-live-p plain) (eq (other-buffer a) b))))"#).and_then(crate::Local::display);
        assert_eq!(result.as_deref(), Ok("(t t)"));
    }

    #[test]
    fn circular_window_prev_buffers_terminates_on_kill_and_switch() {
        let mut vm = Vm::new();
        vm.ensure_windows().unwrap();
        let a = vm.eval_source_raw("(setq cyc-wa (get-buffer-create \"cyc-wa\"))").unwrap();
        let b = vm.eval_source_raw("(setq cyc-wb (get-buffer-create \"cyc-wb\"))").unwrap();
        let single = vm.alloc_cons(a, Value::NIL);
        let at = vm.writable_cons(single).unwrap();
        vm.conses.set_cdr(at, single);
        assert_eq!(vm.discard_buffer_from_list(a, single, false).unwrap(), Value::NIL);
        let result = vm.eval_source("(let* ((w (selected-window))
              (prev (list (list cyc-wa 1 1) (list cyc-wb 1 1))))
            (setcdr (cdr prev) prev)
            (set-window-prev-buffers w prev)
            (set-window-buffer w cyc-wa)
            (let ((after-first (equal (window-prev-buffers w) (list (list cyc-wb 1 1))))
                  (prev2 (list (list cyc-wa 1 1) (list cyc-wb 1 1))))
              (setcdr (cdr prev2) prev2)
              (set-window-prev-buffers w prev2)
              (set-window-buffer w cyc-wb)
              (let ((after-second (equal (window-prev-buffers w) (list (list cyc-wa 1 1)))))
                (kill-buffer cyc-wb)
                (list after-first after-second
                      (buffer-live-p cyc-wa) (buffer-live-p cyc-wb)))))").and_then(crate::Local::display);
        assert_eq!(result.as_deref(), Ok("(t t t nil)"));
        assert!(b != Value::NIL);
    }
}
