;;; romacs-agent-log-activity-tests.el --- Worker rows through a batch -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'cl-lib)
(require 'text-property-search)

;; Import the chat fixture without selecting the other file's tests.
(let ((load-path (cons (file-name-directory load-file-name) load-path)))
  (cl-letf (((symbol-function 'ert-set-test) #'ignore))
    (require 'romacs-agent-log-tests))
  (require 'romacs-agent-test-activity))

(defun romacs-agent-log-activity-tests--check (session)
  "Compare the visible block and both menu snapshots to a cold read of SESSION."
  (let* ((fresh (romacs-agent-ui--ranked-rows (romacs-agent-ui--rank-workers session)))
         (rows (romacs-agent-children-rows session))
         (full (romacs-agent-test-activity-lines fresh romacs-agent-log-row-width (romacs-agent-round-at session)))
         (bounds (romacs-agent-log-activity-bounds)))
    (should (equal rows fresh))
    (should (equal (romacs-agent-summary--workers rows nil)
                   (romacs-agent-summary--workers fresh nil)))
    (should (equal-including-properties (romacs-agent-children-summary session)
                                        (romacs-agent-ui--workers-summary fresh)))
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
      (deliver '(:type task :state progress :task "alpha" :time 6 :activity "Inspecting  two\nfiles"))
      (deliver '(:type task :state started :id "c" :subagent t :time 7))
      (deliver '(:type task-end :state failed :task "alpha" :time 9))
      (deliver '(:type task :state started :id "a" :time 11 :background t :subagent t))
      (should (equal (mapcar (lambda (r) (plist-get r :tool)) initial) '("b")))
      (let ((romacs-agent-log-row-width 12))
        (flush)
        (should-not (romacs-agent-log-activity-tests--mark "b")))
      (flush)
      (should (romacs-agent-log-activity-tests--mark "b"))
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
                             (buffer-substring-no-properties (match-beginning 0) (line-end-position))))
                  (hear (&rest event)
                    (romacs-agent--apply-event a event)
                    (romacs-agent-ui--on-event a event)
                    (flush)))
        ;; Nothing stands in for a model no one has named yet.
        (should (equal (line) "aaa Working"))
        (dolist (case '((claude "claude-opus-5-6" "opus-5-6")
                        (codex "gpt-6.3-astra" "gpt-6.3-astra")
                        (agy "gemini-4-neon" "gemini-4-neon")))
          (setf (romacs-agent-harness a) (car case))
          (hear :type 'session :harness-session "native" :model (nth 1 case))
          (should (equal (line) (concat "aaa Working " (nth 2 case)))))
        ;; A model changed in the middle of a turn, no new run to say so.
        (setf (romacs-agent-harness a) 'claude)
        (hear :type 'selection :from '(:model "claude-opus-5-6") :to '(:model "claude-sonnet-5-6"))
        (should (equal (line) "aaa Working sonnet-5-6"))
        ;; The menu's line keeps its last column free.
        (let* ((row (seq-find (lambda (row) (equal (plist-get row :title) "aaa"))
                              (romacs-agent-summary--workers (romacs-agent-children-rows session) nil)))
               (all (string-width (romacs-agent-log-activity-delegated-line row 80))))
          (should (string-suffix-p "sonnet-5-6" (romacs-agent-log-activity-delegated-line row (1+ all))))
          (should (string-suffix-p "aaa · Working" (romacs-agent-log-activity-delegated-line row all))))
        ;; On its harness's default, the model left is not said to run still.
        (hear :type 'selection :from '(:model "claude-sonnet-5-6") :to nil)
        (should (equal (line) "aaa Working"))
        ;; The model asked for stands until the harness names its own.
        (setf (romacs-agent-options a) (list :parent "L" :model "claude-haiku-5-5"))
        (hear :type 'run)
        (should (equal (line) "aaa Working haiku-5-5"))
        ;; Short of room, the model goes, not the title or the state.
        (let ((romacs-agent-log-row-width 24))
          (cl-letf (((symbol-function 'romacs-agent-log-activity--card-width) #'identity)) (flush))
          (should (equal (line) "aaa Working")))))))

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
    ;; So do more of them than are folded in one by one.
    (let ((romacs-agent-ui--drain-most 1))
      (romacs-agent--raise b '(:type delta :text "b" :time 26))
      (romacs-agent--raise a '(:type tool-output :id "r" :text "a" :time 27))
      (deliver '(:type task :state progress :id "s" :time 24 :activity "Review again")))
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

(ert-deftest romacs-agent-log-activity-unwinds-every-thread-that-falls-silent ()
  "Rows redrawn in one tick, one under the other, all come to what they are."
  (let ((now 3.0) (romacs-working--turning nil) (romacs-working--turner nil) (romacs-agent-log--ticker nil))
    (cl-letf (((symbol-function 'float-time) (lambda (&optional time) (or time now)))
              ((symbol-function 'romacs-animate-motion-p) (lambda () t)))
      (romacs-agent-log-activity-tests--siblings
        (cl-flet ((wound ()
                    (mapcar (lambda (worker)
                              (get (get-text-property (romacs-agent-log-activity-tests--mark worker) 'romacs-film)
                                   'romacs-working-wound))
                            '((session . "aaa") (session . "bbb")))))
          (should (equal (wound) '(3 3)))
          (setq now 40.0)
          (romacs-agent-log--tick)
          (should (equal (wound) '(3 3)))
          (dolist (to '((2 2) (1 1) (0 0)))
            (romacs-working--turn-all)
            (should (equal (wound) to)))
          (should-not romacs-working--turner))))))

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
            (should (equal (moving) '(nil nil t)))
            (should (= (window-start) (romacs-agent-log-activity-tests--mark "s"))))
          (deliver '(:type task :state progress :id "s" :time 131 :activity "Review"))
          (should (equal (moving) '(t nil t)))
          ;; Heard again it moves on, though its row says the same; and it
          ;; is looked at when only it still works.
          (deliver '(:type task :state progress :id "s" :time 150 :activity "Review"))
          (setf (romacs-agent-state session) 'idle)
          (should (tick 170))
          (should (equal (moving) '(t nil nil)))
          (deliver '(:type task-end :state completed :id "s" :time 170))
          (dolist (child (list a b))
            (setf (romacs-agent-state child) 'waiting-approval)
            (romacs-agent-ui--track-children child '(:type approval))
            (flush))
          ;; Waiting is no work: no mark, and the clock ends with it.
          (should-not (text-property-not-all (point-min) (point-max) 'romacs-film nil))
          (should-not (tick 171)))))))

(provide 'romacs-agent-log-activity-tests)
;;; romacs-agent-log-activity-tests.el ends here
