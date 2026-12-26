;;; romacs-agent-log-activity-tests.el --- Worker rows through a batch -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'cl-lib)
(require 'text-property-search)
(require 'romacs-agent-menu)

;; Import the chat fixture without selecting the other file's tests.
(let ((load-path (cons (file-name-directory load-file-name) load-path)))
  (cl-letf (((symbol-function 'ert-set-test) #'ignore))
    (require 'romacs-agent-log-tests))
  (require 'romacs-agent-test-activity))

(defun romacs-agent-log-activity-tests--check (session)
  "Compare the visible block and both menu snapshots to a cold read of SESSION."
  (let* ((crew (romacs-agent-crew-fill (romacs-agent-crew--make) (romacs-agent-ui--worker-rows session)))
         (fresh (romacs-agent-children-rows (romacs-agent--make :crew crew)))
         (rows (romacs-agent-children-rows session))
         (full (romacs-agent-test-activity-lines fresh (romacs-agent-log--page-width) (romacs-agent-round-at session)))
         (bounds (romacs-agent-log-activity-bounds)))
    (should (equal rows fresh))
    (should (equal (romacs-agent-summary-children-rows (romacs-agent-summary-held session))
                   (romacs-agent-summary--plain (mapcar (lambda (row) (romacs-agent-summary--worker row nil)) fresh))))
    (dolist (kind '(approval question failed threads subagents live))
      (should (equal (list kind (romacs-agent-crew-count (romacs-agent-crew session) kind))
                     (list kind (romacs-agent-crew-count crew kind)))))
    (should (equal-including-properties (romacs-agent-children-summary session)
                                        (romacs-agent-ui--workers-summary crew)))
    (if (string-empty-p full)
        (should-not bounds)
      (should (= (car bounds) (1+ romacs-agent-log--end)))
      (should (= (cdr bounds) romacs-agent-log--divider))
      (should (equal-including-properties
               (buffer-substring (car bounds) (cdr bounds))
               (romacs-agent-log--separator-field (concat full "\n")))))
    (should (equal "draft" (buffer-substring-no-properties romacs-agent-log--input (point-max))))
    (should (= (- (point) romacs-agent-log--input) 3))))

(defun romacs-agent-log-activity-tests--mark (worker)
  "Where WORKER's mark is, or nil."
  (save-excursion
    (goto-char (point-min))
    (when-let* ((found (text-property-search-forward 'romacs-agent-worker worker #'equal)))
      (prop-match-beginning found))))

(defun romacs-agent-log-activity-tests--threads ()
  "The ids of the threads shown, from the top."
  (save-excursion
    (goto-char (point-min))
    (let ((ids nil))
      (while-let ((line (text-property-search-forward 'romacs-agent-log-delegated-thread)))
        (push (prop-match-value line) ids))
      (nreverse ids))))

(defmacro romacs-agent-log-activity-tests--chat (&rest body)
  "Run BODY with a shown chat.  Check each flush of real events."
  (declare (indent 0))
  `(romacs-agent-log-tests--with
     (let ((romacs-agent-ui--children-changed (make-hash-table :test #'eq))
           (romacs-agent-ui--children-timer 'coalesced)
           (romacs-agent-ui-changed-hook '(romacs-agent-log--headers-refresh))
           (chat (current-buffer)))
       (save-window-excursion
         (switch-to-buffer chat)
         (goto-char (point-max))
         (insert "draft")
         (backward-char 2)
         (cl-labels ((flush ()
                       (romacs-agent-ui--children-flush)
                       (setq romacs-agent-ui--children-timer 'coalesced)
                       (romacs-agent-log-activity-tests--check session))
                     (deliver (&rest events)
                       (dolist (event events)
                         (romacs-agent-ui-track-workers session event)
                         (apply #'draw event))
                       (flush)))
           (ignore #'deliver)
           ,@body)))))

(ert-deftest romacs-agent-log-activity-follows-workers-across-groups ()
  (romacs-agent-log-activity-tests--chat
    (deliver '(:type task :state started :background t :subagent t :id "b" :title "Bravo" :time 3))
    (let ((initial (romacs-agent-children-rows session)))
      (deliver '(:type task :state started :background t :subagent t :id "a" :task "alpha" :title "Alpha" :time 3))
      (set-window-start (selected-window) (romacs-agent-log-activity-tests--mark "b") t)
      (deliver '(:type task :state progress :task "alpha" :time 4 :activity "Inspecting"))
      (should (= (window-start) (romacs-agent-log-activity-tests--mark "b")))
      (deliver '(:type tool :state started :id "scan" :parent "a" :name "Read" :time 5))
      (deliver '(:type task :state started :id "c" :title "Compilation" :time 2))
      (deliver '(:type task :state backgrounded :id "c"))
      ;; The last subagent, over a card of commands.
      (deliver '(:type task :state started :background t :subagent t :id "d" :title "Delta" :time 6))
      (deliver '(:type task-end :state completed :id "d" :time 6))
      (deliver '(:type task :state progress :task "alpha" :time 6 :activity "Inspecting  two\nfiles"))
      (deliver '(:type task :state started :id "c" :subagent t :time 7))
      (deliver '(:type task-end :state failed :task "alpha" :time 9))
      (deliver '(:type task :state started :id "a" :time 11 :background t :subagent t))
      (should (equal (mapcar (lambda (r) (plist-get r :tool)) initial) '("b")))
      (deliver '(:type task-end :state completed :id "a" :time 12)
               '(:type task-end :state completed :id "c" :time 12))
      (deliver '(:type task-end :state stopped :id "b" :time 14)))))

(defun romacs-agent-log-activity-tests--step (child step now)
  "Have CHILD do STEP at NOW, as its events would leave it."
  (pcase step
    ('progress nil)
    ('limited (setf (romacs-agent-state child) 'idle (romacs-agent-limited child) (list :text "limit")))
    ((or 'running 'waiting-approval)
     (setf (romacs-agent-state child) step (romacs-agent-failed child) nil (romacs-agent-settled-seq child) nil
           (romacs-agent-limited child) nil))
    (_ (setf (romacs-agent-state child) 'idle (romacs-agent-done-seq child) (1+ (romacs-agent-done-seq child))
             (romacs-agent-failed child) (eq step 'failed) (romacs-agent-ended-at child) now
             (romacs-agent-settled-seq child) (and (eq step 'settled) romacs-agent--inactive-settlement))))
  (setf (romacs-agent-last-time child) now))

(ert-deftest romacs-agent-log-activity-follows-threads-through-any-change ()
  "Drawn one change at a time, the block is what a cold read draws."
  (romacs-agent-log-activity-tests--chat
    (let ((romacs-agent--sessions (make-hash-table :test #'equal))
          (romacs-agent--children (make-hash-table :test #'equal))
          (children nil) (seed 7))
      (puthash "L" session romacs-agent--sessions)
      (setf (romacs-agent-round-at session) 100.0)
      (dotimes (i 12)
        (let ((child (romacs-agent--make :id (format "t%02d" i) :harness 'codex :provider "codex" :title (format "Task %d" i)
                                         :created (- 50.0 i) :options '(:parent "L") :state 'running :last-time 2)))
          (puthash (romacs-agent-id child) child romacs-agent--sessions)
          (romacs-agent--index child)
          (push child children)))
      (romacs-agent-ui--children-changed session)
      (flush)
      (dotimes (n 150)
        (setq seed (mod (+ (* seed 1103515245) 12345) 2147483648))
        (let ((child (nth (mod (/ seed 65536) 12) children)) (now (+ 90.0 n)))
          (romacs-agent-log-activity-tests--step
           child (nth (mod (/ seed 1024) 7) '(running waiting-approval done failed settled progress limited)) now)
          ;; Its user writes: a new round, now and then.
          (when (zerop (mod n 40)) (setf (romacs-agent-round-at session) now))
          (romacs-agent-ui--track-children child '(:type changed))
          (romacs-agent-ui--parent-changed child)
          (flush))))))

(ert-deftest romacs-agent-log-activity-ranks-once-for-each-draw-that-asks ()
  "However many threads were heard, an open menu ranks them once a draw,
and a list handed out stays as it was.  None is made for who does not ask."
  (romacs-agent-log-activity-tests--chat
    (let* ((romacs-agent--sessions (make-hash-table :test #'equal)) (romacs-agent--children (make-hash-table :test #'equal))
           (romacs-agent-event-functions '(romacs-agent-ui--on-event))
           (place (symbol-function 'romacs-agent-crew--place)) (placed 0) (seen nil)
           (children (mapcar (lambda (i)
                               (let ((child (romacs-agent--make :id (format "t%02d" i) :harness 'codex :title (format "Task %d" i) :title-auto t
                                                                :created (float i) :options '(:parent "L") :state 'running :last-time i)))
                                 (puthash (romacs-agent-id child) child romacs-agent--sessions)
                                 (romacs-agent--index child)
                                 child))
                             (number-sequence 1 40))))
      (puthash "L" session romacs-agent--sessions)
      (setq romacs-agent-log--session-id "L")
      (romacs-agent-ui--children-changed session)
      (romacs-agent-ui--children-flush)
      (cl-letf (((symbol-function 'romacs-agent-crew--place) (lambda (row) (cl-incf placed) (funcall place row))))
        (dotimes (draw 3)
          (dotimes (n 100)
            (romacs-agent--raise (nth (mod (* 7 n) 40) children) (list :type 'title :title (format "Step %d.%d" draw n) :time (+ 100 n))))
          (setq romacs-agent-ui--children-timer 'coalesced placed 0)
          (romacs-agent-ui--children-flush)
          (should (= placed 0))
          (dotimes (i 9) (should (string-search (format "Step %d." draw) (romacs-agent-menu--worker-label i))))
          (should (= placed 40))
          (let ((rows (romacs-agent-children-rows session)))
            (pcase-dolist (`(,old . ,copy) seen) (should (equal old copy)) (should-not (eq old rows)))
            (push (cons rows (mapcar #'copy-sequence rows)) seen))
          (should (= placed 40)))))))

(ert-deftest romacs-agent-log-activity-tells-one-session-record-from-another ()
  "A record made anew for the same thread, its workers changed as often, is read."
  (romacs-agent-log-activity-tests--chat
    (cl-flet ((shows (id)
                (let ((fresh (romacs-agent--make :id "L" :harness 'claude :state 'running)))
                  (romacs-agent-ui--track-task fresh (list :type 'task :state 'started :background t :id id :title id :time 1))
                  (romacs-agent-ui--make-rows fresh)
                  (setq romacs-agent-log--session fresh)
                  (romacs-agent-log--activity-refresh)
                  (should (romacs-agent-log-activity-tests--mark id)))))
      (shows "first")
      (shows "second")
      (should-not (romacs-agent-log-activity-tests--mark "first")))))

(ert-deftest romacs-agent-log-activity-hears-a-thread-through-its-turn ()
  "What a thread's own events say reaches the card, and one leaves it done."
  (romacs-agent-log-activity-tests--chat
    (let ((romacs-agent--sessions (make-hash-table :test #'equal))
          (romacs-agent--children (make-hash-table :test #'equal)))
      (puthash "L" session romacs-agent--sessions)
      (setf (romacs-agent-round-at session) 1.0)
      (deliver '(:type task :state started :background t :id "build" :title "Build" :time 1))
      (dolist (name '("x" "y"))
        (let ((child (romacs-agent--make :id name :harness 'codex :provider "codex" :title name :created (if (equal name "x") 1.0 2.0)
                                         :options '(:parent "L") :state 'running :last-time 2)))
          (puthash name child romacs-agent--sessions)
          (romacs-agent--index child)
          (romacs-agent-ui--track-children child '(:type run))
          (flush)))
      (let ((child (romacs-agent-loaded "y")))
        (pcase-dolist (`(,state ,type ,time ,order)
                       '((waiting-approval approval 4 ("y" "x")) (running answered 1 ("x" "y")) (running input 5 ("x" "y")) (idle done 6 ("x"))))
          (setf (romacs-agent-state child) state (romacs-agent-last-time child) time)
          (romacs-agent-ui--track-children child (list :type type))
          (flush)
          (should (equal (romacs-agent-log-activity-tests--threads) order)))))))

(defmacro romacs-agent-log-activity-tests--siblings (&rest body)
  "Run BODY with two delegated threads in the same chat."
  (declare (indent 0))
  `(romacs-agent-log-activity-tests--chat
     (let ((romacs-agent--sessions (make-hash-table :test #'equal))
           (romacs-agent--children (make-hash-table :test #'equal))
           (romacs-agent-event-functions '(romacs-agent-ui--on-event)))
       (puthash "L" session romacs-agent--sessions)
       (cl-labels ((start (name time)
                     (let ((child (romacs-agent--make :id name :harness 'codex :provider "codex" :title name
                                                      :options '(:parent "L") :state 'running :last-time time
                                                      :tools (make-hash-table :test #'equal))))
                       (puthash name child romacs-agent--sessions)
                       (romacs-agent--index child)
                       (romacs-agent-ui--on-event child (list :type 'run :time time))
                       child)))
         (let ((a (start "aaa" 1)) (b (start "bbb" 2)))
           (ignore a b)
           (flush)
           ,@body)))))

(ert-deftest romacs-agent-log-activity-thread-names-its-live-model ()
  (cl-letf (((symbol-function 'float-time) (lambda (&optional time) (or time 3.0))))
    (romacs-agent-log-activity-tests--siblings
      (cl-labels ((line () (save-excursion
                             (goto-char (point-min))
                             (search-forward "aaa")
                             ;; The model is for whoever points at it.
                             (should (looking-at-p " Working$"))
                             (substring-no-properties (get-text-property (point) 'help-echo))))
                  (hear (&rest event)
                    (romacs-agent--apply-event a event)
                    (romacs-agent-ui--on-event a event)
                    (flush)))
        ;; Nothing stands in for a model no one has named yet.
        (should (equal (line) "aaa · Working"))
        (dolist (case '((claude "claude-opus-5-6" "opus-5-6")
                        (codex "gpt-6.3-astra" "gpt-6.3-astra")
                        (agy "gemini-4-neon" "gemini-4-neon")))
          (setf (romacs-agent-harness a) (car case))
          (hear :type 'session :harness-session "native" :model (nth 1 case))
          (should (equal (line) (concat "aaa · Working · " (nth 2 case)))))
        ;; A model changed in the middle of a turn, no new run to say so.
        (setf (romacs-agent-harness a) 'claude)
        (hear :type 'selection :from '(:model "claude-opus-5-6") :to '(:model "claude-sonnet-5-6"))
        (should (equal (line) "aaa · Working · sonnet-5-6"))
        ;; The menu's line keeps its last column free.
        (let* ((row (seq-find (lambda (row) (equal (plist-get row :title) "aaa"))
                              (mapcar (lambda (row) (romacs-agent-summary--worker row nil)) (romacs-agent-children-rows session))))
               (all (string-width (romacs-agent-log-activity-delegated-line row 80))))
          (should (string-suffix-p "sonnet-5-6" (romacs-agent-log-activity-delegated-line row (1+ all))))
          (should (string-suffix-p "aaa · Working" (romacs-agent-log-activity-delegated-line row all))))
        ;; On its harness's default, the model left is not said to run still.
        (hear :type 'selection :from '(:model "claude-sonnet-5-6") :to nil)
        (should (equal (line) "aaa · Working"))
        ;; The model asked for stands until the harness names its own.
        (setf (romacs-agent-options a) (list :parent "L" :model "claude-haiku-5-5"))
        (hear :type 'run)
        (should (equal (line) "aaa · Working · haiku-5-5"))))))

(ert-deftest romacs-agent-log-activity-ranks-at-the-next-parent-batch ()
  (romacs-agent-log-activity-tests--siblings
    (let ((rows (romacs-agent-children-rows session)))
      (romacs-agent--raise a '(:type tool :state started :id "r" :name "Bash" :time 20))
      (should-not (gethash session romacs-agent-ui--children-changed))
      (romacs-agent-ui--children-flush)
      (setq romacs-agent-ui--children-timer 'coalesced)
      (should (eq rows (romacs-agent-children-rows session))))
    (deliver '(:type task :state started :id "s" :subagent t :background t :title "Sub" :time 21))
    ;; Both stream updates wait for the next progress event, too.
    (romacs-agent--raise a '(:type tool-output :id "r" :text "a" :time 22))
    (romacs-agent--raise b '(:type delta :text "b" :time 23))
    (should-not (gethash session romacs-agent-ui--children-changed))
    (deliver '(:type task :state progress :id "s" :time 24 :activity "Review"))
    (let ((win (selected-window)))
      (set-window-start win (1- (cdr (romacs-agent-log-activity-bounds))) t)
      (deliver '(:type task :state progress :id "s" :time 25 :activity "Working"))
      (should (= (window-start win) (1- (cdr (romacs-agent-log-activity-bounds))))))))

(ert-deftest romacs-agent-log-activity-keeps-the-running-thread ()
  (romacs-agent-log-activity-tests--siblings
    (let* ((key '(session . "bbb"))
           (node (gethash key romacs-agent-log-activity--nodes)))
      (romacs-agent--raise b '(:type title :title "Checking" :time 3))
      (flush)
      (should (eq node (gethash key romacs-agent-log-activity--nodes)))
      (romacs-agent--raise b '(:type title :title "Checking again" :time 0))
      (flush)
      (deliver '(:type task :state started :background t :id "build" :title "Build" :time 7))
      ;; Redraw the moved node's neighbour, then reconcile a full batch.
      (romacs-agent--raise a '(:type title :title "A longer title" :time 4))
      (flush)
      (romacs-agent--raise a '(:type title :title "Short" :time 5))
      (romacs-agent--raise b '(:type title :title "Finished checks" :time 6))
      (flush))))

(ert-deftest romacs-agent-log-activity-shows-the-thread-at-point-as-its-line-changes ()
  "In each window its own; none for the composer, whatever the threads do."
  (romacs-agent-log-activity-tests--siblings
    (cl-flet ((at (id) (save-excursion
                         (goto-char (point-min))
                         (prop-match-beginning (text-property-search-forward 'romacs-agent-log-delegated-thread id #'equal))))
              ;; The first word of the title in each box, and whether it has an edge.
              (boxes () (cl-loop for overlay in (sort (overlays-in (point-min) (point-max)) :key #'overlay-start)
                                 for block = (cdr (overlay-get overlay 'romacs-block))
                                 when (eq (plist-get block :motion) 'selection)
                                 collect (list (overlay-get overlay 'window)
                                               (cadr (split-string (buffer-substring-no-properties (overlay-start overlay) (overlay-end overlay))))
                                               (plist-get block :edge))))
              (title (child title) (setf (romacs-agent-title-auto child) t)
                     (romacs-agent--raise child (list :type 'title :title title :time 3))))
      (delete-other-windows)
      (let ((one (selected-window)) (two (split-window)))
        (run-hooks 'post-command-hook)
        (should-not (boxes))
        (set-window-point two (at "bbb"))
        (romacs-list-highlight)
        (should (equal (boxes) `((,two "bbb" nil))))
        ;; Its line is written anew while the user types in the composer.
        (title b "second")
        (flush)
        (should (equal (boxes) `((,two "second" nil))))
        (goto-char (at "aaa"))
        (run-hooks 'post-command-hook)
        (title a "first")
        (romacs-agent-ui--children-flush)
        (should (equal (boxes) `((,one "first" t) (,two "second" nil))))))))

(ert-deftest romacs-agent-log-activity-rests-point-on-a-title-by-any-key ()
  "Not after a click or in a search, and there it stays when the mark changes."
  (romacs-agent-log-activity-tests--siblings
    (cl-labels ((command (event move)
                  (run-hooks 'pre-command-hook)
                  (funcall move)
                  (let ((last-command-event event)) (run-hooks 'post-command-hook)))
                (to (id column)
                  (goto-char (point-min))
                  (text-property-search-forward 'romacs-agent-log-delegated-thread id #'equal)
                  (forward-line -1)
                  (forward-char column))
                (go (id column event)
                  (goto-char (point-max))
                  (command event (lambda () (to id column)))
                  (buffer-substring-no-properties (point) (min (pos-eol) (+ (point) 3))))
                (state (child state)
                  (setf (romacs-agent-state child) state)
                  (romacs-agent-ui--track-children child '(:type changed))
                  (romacs-agent-ui--parent-changed child)
                  (romacs-agent-ui--children-flush)))
      (should (equal (go "aaa" 0 'down) "aaa"))
      ;; To the row the last command left it on, moved off it by none.
      (should (equal (go "aaa" 0 'down) "aaa"))
      (should (equal (go "bbb" 5 'down) "bbb"))
      (state b 'waiting-approval)
      (should (looking-at-p "bbb"))
      (state b 'running)
      (should (looking-at-p "bbb"))
      ;; On the row already, a key moves as it does anywhere.
      (command 'home (lambda () (goto-char (pos-bol))))
      (should (bolp))
      (let ((click `(mouse-1 ,(posn-at-point))))
        (should-not (equal (go "aaa" 0 click) "aaa")))
      (let ((isearch-mode t)) (should-not (equal (go "aaa" 0 'down) "aaa"))))))

(ert-deftest romacs-agent-log-activity-hides-the-cursor-on-a-thread ()
  "Its box says where point is, but a selection's end shows, and so does point
where the thread it was on is gone."
  (romacs-agent-log-activity-tests--siblings
    (setq cursor-type '(bar . 2))
    (setq-local transient-mark-mode t)
    (cl-labels ((after (move)
                  (setq deactivate-mark nil) ; As the command loop does.
                  (run-hooks 'pre-command-hook)
                  (funcall move)
                  (let ((last-command-event 'down)) (run-hooks 'post-command-hook))
                  cursor-type)
                (row () (goto-char (point-min)) (search-forward "bbb")))
      (should-not (after #'row))
      (should-not (after #'ignore))
      (should (equal (after (lambda () (goto-char (point-max)))) '(bar . 2)))
      (should (equal (after (lambda () (row) (push-mark (pos-bol) t t))) '(bar . 2)))
      ;; What copies it says so, and it ends after the command's hook.
      (should-not (after (lambda () (setq deactivate-mark t))))
      (deactivate-mark)
      (should-not (after #'row))
      (let ((inhibit-read-only t)) (romacs-agent-log-activity-clear))
      (should (equal cursor-type '(bar . 2))))))

(ert-deftest romacs-agent-log-activity-unwinds-every-thread-that-falls-silent ()
  "Rows redrawn in one tick, one under the other, all come to what they are.
Their marks take the first step as their words change."
  (let ((now 3.0) (romacs-working--turning nil) (romacs-working--turner nil) (romacs-agent-log--ticker nil))
    (cl-letf (((symbol-function 'float-time) (lambda (&optional time) (or time now)))
              ((symbol-function 'romacs-animate-motion-p) (lambda () t)))
      (romacs-agent-log-activity-tests--siblings
        (cl-flet ((wound ()
                    (mapcar (lambda (worker)
                              (get (get-text-property (romacs-agent-log-activity-tests--mark worker) 'romacs-film)
                                   'romacs-working-stage))
                            '((session . "aaa") (session . "bbb"))))
                  (quiet () (how-many "Quiet" (point-min) (point-max))))
          (should (equal (list (wound) (quiet)) '((4 4) 0)))
          (setq now 40.0)
          (romacs-agent-log--tick)
          (should (equal (list (wound) (quiet)) '((3 3) 2)))
          (dolist (to '((2 2) (1 1) (0 0)))
            (romacs-working--turn-all)
            (should (equal (wound) to)))
          (should-not romacs-working--turner))))))

(ert-deftest romacs-agent-log-activity-works-until-its-end-is-told ()
  "Most workers of a harness never tell what they do: their marks turn and
their words say so for as long as they run.  Only one that told and then
fell silent is quiet."
  (let ((now 100.0))
    (cl-letf (((symbol-function 'float-time) (lambda (&optional time) (or time now))))
      (romacs-agent-log-activity-tests--siblings
        (cl-flet ((says (tool)
                    (let ((at (romacs-agent-log-activity-tests--mark tool)))
                      (list (get (get-text-property at 'romacs-film) 'romacs-working-stage)
                            (string-remove-prefix "⠤⠤ " (buffer-substring-no-properties at (save-excursion (goto-char at) (pos-eol))))))))
          (deliver '(:type task :state started :background t :id "command" :title "Build" :time 100))
          (deliver '(:type task :state started :background t :subagent t :id "still" :title "Sub" :time 100))
          (deliver '(:type task :state started :background t :subagent t :id "told" :title "Told" :time 100))
          (deliver '(:type task :state progress :subagent t :id "told" :time 101))
          (setq now 131.0)
          (romacs-agent-log--tick)
          (should (equal (mapcar #'says '("command" "still" "told")) '((4 "Build Working") (4 "Sub Working") (0 "Told Quiet"))))
          ;; A message sent to it says nothing of what it does.
          (deliver '(:type task :state progress :subagent t :sent t :id "still" :activity "Message sent" :time 131))
          (setq now 1000.0)
          (romacs-agent-log--tick)
          (should (equal (says "still") '(4 "Sub Message sent"))))))))

(ert-deftest romacs-agent-log-activity-menu-says-what-the-chat-says ()
  "A thread that fell silent, or was heard since, has one word and one mark in
the chat's card and in its actions menu, whose rows are its summary's data."
  (let ((now 3.0))
    (cl-letf (((symbol-function 'float-time) (lambda (&optional time) (or time now)))
              ((symbol-function 'romacs-animate-motion-p) #'ignore))
      (romacs-agent-log-activity-tests--siblings
        (setq romacs-agent-log--session-id "L")
        (cl-flet ((says ()
                    (romacs-agent-log--tick)
                    (cl-loop for child in '("aaa" "bbb") for nth from 0
                             for card = (save-excursion (goto-char (romacs-agent-log-activity-tests--mark (cons 'session child)))
                                                        (buffer-substring (point) (pos-eol)))
                             collect (mapcar (lambda (line) (list (romacs-working-mark-silent-p line)
                                                                  (and (string-match "Quiet\\|Working" line) (match-string 0 line))))
                                             (list card (romacs-agent-menu--worker-label nth))))))
          (should (equal (says) '(((nil "Working") (nil "Working")) ((nil "Working") (nil "Working")))))
          (setq now 90.0)
          (romacs-agent--raise b '(:type delta :message "m" :text "more" :time 89.0))
          (should (equal (says) '(((t "Quiet") (t "Quiet")) ((nil "Working") (nil "Working")))))
          ;; Of one this process has not loaded, its row says when.
          (remhash "aaa" romacs-agent--sessions)
          (should (equal (car (says)) '((t "Quiet") (t "Quiet")))))))))

(ert-deftest romacs-agent-log-activity-reads-what-claude-tells-of-its-tasks ()
  "A command of Claude Code's in the background says nothing until its end, and
works all along; a task that said what it did, and then no more, is quiet."
  (let ((now 100.0))
    (cl-letf (((symbol-function 'float-time) (lambda (&optional time) (or time now))))
      (romacs-agent-log-activity-tests--chat
        (setf (romacs-agent-harness session) 'claude)
        (cl-flet ((claude (time subtype &rest fields)
                    (apply #'deliver
                           (mapcar (lambda (event) (append event (list :time time)))
                                   (romacs-agent--decode-driver-record
                                    session 'out (apply #'romacs-mcp--object "type" "system" "subtype" subtype fields)))))
                  (says ()
                    (romacs-agent-log--tick)
                    (mapcar (lambda (tool)
                              (let ((at (romacs-agent-log-activity-tests--mark tool)))
                                (romacs-working-mark-silent-p (buffer-substring at (1+ at)))))
                            '("t1" "t2"))))
          (claude 100 "task_started" "task_id" "b1" "tool_use_id" "t1" "description" "make" "task_type" "local_bash" "is_backgrounded" t)
          (claude 100 "task_started" "task_id" "a1" "tool_use_id" "t2" "description" "Look" "task_type" "local_agent" "is_backgrounded" t)
          (claude 101 "task_progress" "task_id" "a1" "tool_use_id" "t2" "description" "Reading")
          (setq now 120.0)
          (should (equal (says) '(nil nil)))
          (setq now 1000.0)
          (should (equal (says) '(nil t)))
          (claude 1000 "task_progress" "task_id" "a1" "tool_use_id" "t2" "description" "Reading")
          (should (equal (says) '(nil nil))))))))

(ert-deftest romacs-agent-log-activity-shows-what-is-heard ()
  "A mark is brighter for a moment as its worker tells of itself, and then
not at once again; nothing heard, or heard long ago, leaves it as it is."
  (let ((now 10.0) (romacs-working--heard nil))
    (cl-letf (((symbol-function 'float-time) (lambda (&optional time) (or time now)))
              ((symbol-function 'romacs-animate-motion-p) (lambda () t)))
      (romacs-agent-log-activity-tests--siblings
        (cl-flet ((faces () (mapcar (lambda (child) (get-text-property (romacs-agent-log-activity-tests--mark (cons 'session child)) 'face))
                                    '("aaa" "bbb")))
                  (hear (at) (setf (romacs-agent-last-time a) at now at) (romacs-agent-log--tick))
                  (settle () (setq now (+ now romacs-working--news-time)) (romacs-working--unhear)))
          (let ((plain '(romacs-working-running romacs-working-running)) (told '(romacs-working-news romacs-working-running)))
            (hear 10.0)
            (should (equal (faces) told))
            (settle)
            (should (equal (faces) plain))
            (hear 12.0)
            (should (equal (faces) plain))
            (hear 13.0)
            (should (equal (faces) told))
            (settle)
            ;; What nobody saw is not what it last showed.
            (cl-letf (((symbol-function 'romacs-animate-seen-p) #'ignore)) (hear 16.0))
            (should (equal (faces) plain))
            (hear 17.0)
            (should (equal (faces) told))
            (settle)
            (setq now 21.0)
            (romacs-agent-log--tick)
            (should (equal (faces) plain))))))))

(ert-deftest romacs-agent-log-activity-moves-while-something-is-heard ()
  (let ((now 100.0) (timers nil))
    (cl-letf* (((symbol-function 'float-time) (lambda (&optional time) (or time now)))
               (start (symbol-function 'run-at-time))
               ((symbol-function 'run-at-time)
                (lambda (time repeat fn &rest args)
                  (push fn timers) (apply start time repeat fn args)))
               (romacs-agent-log--ticker nil))
      (romacs-agent-log-activity-tests--siblings
        (deliver '(:type task :state started :background t :subagent t :id "s" :title "Sub" :time 100))
        (cl-flet ((moving ()
                    (mapcar (lambda (worker)
                              (let* ((at (romacs-agent-log-activity-tests--mark worker))
                                     (moving (not (romacs-working-mark-silent-p (buffer-substring at (point-max))))))
                                ;; A thread's word says what its mark does.
                                (when (consp worker)
                                  (should (string-search (if moving "Working" "Quiet")
                                                         (buffer-substring at (save-excursion (goto-char at) (pos-eol))))))
                                moving))
                            '("s" (session . "aaa") (session . "bbb"))))
                  (tick (at)
                    (setq now (float at))
                    (romacs-agent-log--tick)
                    (and romacs-agent-log--ticker t)))
          ;; The threads were last heard at 1 and 2, before they were drawn.
          (should (equal (moving) '(t nil nil)))
          (should (memq #'romacs-agent-log--tick timers))
          (let ((clear (1+ (romacs-agent-log-activity-tests--mark "s"))))
            (set-window-start (selected-window) (1- clear) t)
            (should (tick 129))
            (should (equal (moving) '(t nil nil)))
            ;; What streams wakes no parent: the tick looks.
            (romacs-agent--raise b '(:type delta :text "b" :time 129))
            (should (tick 130))
            (should (equal (moving) '(t nil t)))
            (should (= (window-start) (romacs-agent-log-activity-tests--mark "s"))))
          (deliver '(:type task :state progress :id "s" :time 131 :activity "Review"))
          (should (equal (moving) '(t nil t)))
          ;; Heard again it moves on, though its row says the same; and it
          ;; is looked at when only it still works.
          (deliver '(:type task :state progress :id "s" :time 150 :activity "Review"))
          (setf (romacs-agent-state session) 'idle)
          (should (tick 170))
          (should (equal (moving) '(t nil nil)))
          (should (tick 180))
          (should (equal (moving) '(nil nil nil)))
          (deliver '(:type task-end :state completed :id "s" :time 180))
          (dolist (child (list a b))
            (setf (romacs-agent-state child) 'waiting-approval)
            (romacs-agent-ui--track-children child '(:type approval))
            (flush))
          ;; Waiting is no work: no mark, and the clock ends with it.
          (should-not (text-property-not-all (point-min) (point-max) 'romacs-film nil))
          (should-not (tick 181)))))))

(provide 'romacs-agent-log-activity-tests)
;;; romacs-agent-log-activity-tests.el ends here
