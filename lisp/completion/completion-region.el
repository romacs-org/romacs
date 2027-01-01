;;; completion-region.el --- Drive completion beside point  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Only post-command asks about lifetime.  An interrupted pass resumes
;; with the checked answer unless the field itself has changed.

;;; Code:

(require 'romacs-complete-at-point)
(declare-function rmc--asking-toast "rmc-card" (root))
(declare-function rmc-after-question "rmc-card" (function))
(defvar rmc--after)
(declare-function romacs-layer-question-reads-p "romacs-layer-text" ())

;; Ordinary text always falls through to the source.  C-g and Escape
;; cancel in every phase.  A typed trigger can also choose the first row.
(defvar-keymap romacs-capf--cancel-map
  "C-g" #'romacs-capf-cancel "<escape>" #'romacs-capf-cancel)

(defvar-keymap romacs-capf--offer-map
  :parent romacs-capf--cancel-map
  "C-n" #'romacs-capf-next "<down>" #'romacs-capf-next
  "C-p" #'romacs-capf-previous "<up>" #'romacs-capf-previous
  "TAB" #'romacs-capf-accept "<tab>" #'romacs-capf-accept)

(defvar-keymap romacs-capf--chosen-map
  :parent romacs-capf--offer-map
  "RET" #'romacs-capf-accept "<return>" #'romacs-capf-accept)

(defvar-keymap romacs-capf--missed-map
  :parent romacs-capf--offer-map
  "RET" #'ignore "<return>" #'ignore)

(defvar-keymap romacs-capf--lost-map
  :parent romacs-capf--cancel-map
  "RET" #'romacs-capf-cancel "<return>" #'romacs-capf-cancel)

(defvar-keymap romacs-capf--dismiss-map
  :parent romacs-capf--offer-map
  "RET" #'romacs-capf-cancel "<return>" #'romacs-capf-cancel)

(defvar completion-region--state nil
  "A pair (PHASE . CHOICE).  CHOICE is the last chosen name or action row,
`missed' for a refused movement or lost choice, or nil for ordinary text.")

(defun completion-region--key (state event requested)
  "Decide EVENT from the last visible choice and the trigger, if any."
  (let ((phase (car state)) (choice (cdr state)))
    (cond
     ((memq phase '(searching lost))
      (if (and (eq event 'return) choice) '(dismiss) '(pass)))
     ((eq event 'return)
      (cond ((eq requested 'notice) (cons 'ignore state))
            ((and requested (not (memq phase '(shown hidden)))) (cons 'ignore state))
            ((and requested (not choice)) '(dismiss))
            ((null choice) '(pass))
            ((eq phase 'waiting) '(consume waiting))
            ((eq choice 'missed) '(dismiss))
            ((eq phase 'shown) (cons 'take state))
            (t (cons 'refresh state))))
     ((and (eq event 'tab) (stringp choice) (memq phase '(stale retrying))) (cons 'refresh state))
     ((eq phase 'queued) (cons 'search state))
     ((eq phase 'shown) (cons 'use state))
     ((eq event 'move) (cl-list* 'hold phase 'missed))
     (t (cons nil state)))))

(defun completion-region--next (state event &optional value)
  "Return (ACTION . STATE) for EVENT.
VALUE supplies the trigger for keys, the row for display, the phase
for a retry, or whether the user caused a failure or opened a search."
  (let ((phase (car state)) (choice (cdr state)))
    (pcase event
      ('occupied (cons nil state))
      ((or 'return 'tab 'move 'click 'wheel) (completion-region--key state event value))
      ('select '(refit running . missed))
      ('selected (cl-list* 'keep 'shown value))
      ('failed (completion-region--next state (if value 'leave 'invalid)))
      ((or 'typed 'output)
       (let ((next (if (memq phase '(running retrying searching)) phase 'stale)))
         (cl-list* (unless (eq phase 'running) 'retry) next (and (eq event 'output) choice))))
      ((or 'edited 'late) (cl-list* 'retry 'stale choice))
      ('displaced (if (eq value 'retrying) (completion-region--next state 'invalid)
                    (cl-list* 'retry 'retrying choice)))
      ('queued '(schedule queued))
      ('pending (cl-list* 'wait 'waiting choice))
      ('searching (cl-list* 'release 'searching choice))
      ((or 'empty 'invalid) (if choice '(dismiss lost . missed) '(close)))
      ;; A trigger supplies its own action row.  A refresh can only restore the same name.
      ('displayed (cl-list* 'keep 'shown (if (or (consp value) (equal value choice)) value (and choice 'missed))))
      ('hidden '(keep hidden . missed))
      ((or 'post 'reposition)
       (unless (memq phase '(running lost))
         (cl-list* (if (and (eq phase 'stale) (not choice)) 'narrow 'check)
                   'running (unless (eq event 'reposition) choice))))
      ((or 'timer 'delayed)
       (cond ((and (eq event 'delayed) (memq phase '(stale retrying queued))) (cons 'retry state))
             ((eq phase 'queued) '(search running))
             ((memq phase '(shown hidden)) (cl-list* 'refit 'running choice))
             ((memq phase '(waiting searching stale retrying)) (cl-list* 'resume 'running choice))))
      ((or 0 'leave) '(close))
      (1 (if value '(take running) '(draw shown)))
      ((pred numberp) (if value '(expand running) '(draw shown)))
      ('accept (when (eq phase 'shown) (cl-list* 'take 'running choice)))
      ('replace '(replace running))
      ('open '(match running))
      ('back (cl-list* 'back 'running choice)))))

(defun completion-region--keymap (state requested)
  (when state
    (let ((ret (car (completion-region--next state 'return requested)))
          (free (eq (car (completion-region--next state 'move)) 'pass)))
      (pcase ret
        ((or 'take 'refresh) romacs-capf--chosen-map)
        ((or 'ignore 'consume) romacs-capf--missed-map)
        ('dismiss (if free romacs-capf--lost-map romacs-capf--dismiss-map))
        ('pass (if free romacs-capf--cancel-map romacs-capf--offer-map))))))

(defvar romacs-capf--map (make-sparse-keymap)
  "The keys of the card: its parent is the map in use, none with no card.
A search or a read saves the maps in force and puts them back after, though
the card closed meanwhile.  So this one stays, and then binds nothing.")

(defun romacs-capf--chosen-p ()
  (>= (buffer-local-value 'romacs-complete--index romacs-capf--card) 0))

(defun completion-region--notice-p ()
  (and (plist-get romacs-capf--properties :romacs-choose)
       (eq (nth 2 (romacs-capf--candidate)) #'ignore)))

(defun completion-region--trigger ()
  (when (plist-get romacs-capf--properties :romacs-choose)
    (if (and (eq (car completion-region--state) 'shown) (completion-region--notice-p)) 'notice t)))

(defun completion-region--keys (state)
  (setq completion-region--state state)
  (let* ((base (completion-region--keymap state (completion-region--trigger)))
         (extra (plist-get romacs-capf--properties :romacs-map))
         (map (if (and base (cdr extra)) (make-composed-keymap extra base) base)))
    (unless (equal map (keymap-parent romacs-capf--map))
      (let ((on (keymap-parent romacs-capf--map)))
        ;; `set-keymap-parent' counts as a rebinding: every pane would make its
        ;; key hints anew at each letter.  In force it keeps its place, under
        ;; the maps that came after it.
        (setcdr romacs-capf--map map)
        (cond ((not map) (internal-pop-keymap romacs-capf--map 'overriding-terminal-local-map))
              ((not on) (internal-push-keymap romacs-capf--map 'overriding-terminal-local-map)))))))

(defun romacs-capf--selected-p ()
  (and (eq (selected-window) romacs-capf--window) (eq (window-buffer) romacs-capf--source)))

(defun romacs-capf--here ()
  (and (eq (current-buffer) romacs-capf--source) (romacs-capf--selected-p) completion-in-region--data))

(defun romacs-capf--input ()
  (pcase-let ((`(,start ,end . ,_) completion-in-region--data))
    ;; Even edits outside the field can invalidate numeric edits in a callback.
    (without-restriction
      (cl-list* (buffer-chars-modified-tick) (buffer-substring-no-properties start end) (- (point) start)))))

(defun completion-region--current (data field)
  (and (eq data (romacs-capf--here)) (equal field (romacs-capf--input))))

(defun completion-region--draw (data field)
  (let ((trigger (plist-get romacs-capf--properties :romacs-choose)))
    (cond
     ((and (or (nth 2 data) (not trigger))
           (romacs-capf--draw (lambda () (completion-region--current data field))))
      (when (and trigger (not (completion-region--notice-p)))
        (setf (plist-get romacs-capf--properties :romacs-seen) t))
      t)
     ;; Only a real choice seen for this text can hold Return.
     ((and trigger (plist-get romacs-capf--properties :romacs-seen)
           (completion-region--current data field))
      (setq romacs-capf--position (marker-position (car data)) romacs-capf--frame nil)
      (romacs-popup-hide romacs-capf--card)
      'hidden))))

(defmacro romacs-capf--with-table (&rest body)
  (declare (indent 0))
  `(let* ((completion--outer-context (completion--outer-context))
          (minibuffer-completion-table (nth 2 completion-in-region--data))
          (minibuffer-completion-predicate (nth 3 completion-in-region--data))
          (completion-extra-properties romacs-capf--properties))
     ,@body))

(defvar completion-region--field nil)
(defvar completion-region--opening nil)
(defvar completion-region--timer nil)
(defvar completion-region--provider nil)
(defvar completion-region--command nil
  "The command whose source edits have yet to reach post-command.")

(defun completion-region--defer (&optional delay)
  (when (and completion-region--timer (eql delay 0))
    (cancel-timer completion-region--timer)
    (setq completion-region--timer nil))
  (unless completion-region--timer
    (setq completion-region--timer
          (run-at-time (or delay 0.05) nil #'completion-region--wake completion-in-region--data
                       (if (eq (car completion-region--state) 'shown) completion-region--field (romacs-capf--input))))))

(defun completion-region-refresh ()
  (when (memq (car completion-region--state) '(waiting searching))
    (completion-region--defer 0)))

(defun completion-region--wake (data field)
  (when (eq data completion-in-region--data)
    (setq completion-region--timer nil)
    (with-current-buffer (window-buffer)
      (unless completion-region--command
        (let ((late (if (eq (car completion-region--state) 'queued) (input-pending-p)
                      (and (not (plist-get romacs-capf--properties :romacs-choose)) (romacs-capf--here)
                           (not (equal (cadr field) (cadr (romacs-capf--input))))))))
          (completion-region-step (if late 'delayed 'timer)))))))

(defun completion-region--changed (beg _end _old)
  (unless (or (eq (car completion-region--state) 'lost)
              (eql (car completion-region--field) (buffer-chars-modified-tick)))
    (cond
     ;; A trigger looks up its token again on acceptance.  Changes elsewhere
     ;; only move its anchor, unlike a provider's numeric edit ranges.
     ((and (plist-get romacs-capf--properties :romacs-choose)
           completion-region--field (equal (cadr completion-region--field) (cadr (romacs-capf--input))))
      (setcar completion-region--field (buffer-chars-modified-tick))
      (unless completion-region--command (completion-region--defer)))
     ;; A direct caller cannot renew callbacks after an unrelated edit.
     ((and (not completion-region--provider) (not (plist-get romacs-capf--properties :romacs-choose))
           (or (not (<= (car completion-in-region--data) beg (cadr completion-in-region--data)))
               (and completion-region--field (equal (cadr completion-region--field) (cadr (romacs-capf--input))))))
      (completion-region--finish completion-in-region--data 'failed completion-region--command))
     (t
      (let ((next (completion-region--next completion-region--state (if completion-region--command 'typed 'output))))
        (setq completion-region--opening nil completion-region--field nil)
        (completion-region--keys (cdr next))
        (when (and (car next) (not completion-region--command)) (completion-region--defer)))))))

(defun completion-region--match (data field &optional reply)
  (setq romacs-capf--position nil)
  (let* ((answer (romacs-capf--compute (cdr field)))
         (total (alist-get 'romacs-complete--total (cdr answer)))
         (event (cond (romacs-complete-loading 'pending) ((input-pending-p) 'late) (t total)))
         (next (completion-region--next completion-region--state event completion-region--opening)))
    (when (completion-region--current data field)
      (pcase (car next)
        ('wait (unless (eq romacs-complete-loading 'failed) 'pending))
        ('retry 'stale)
        ('close (when (or reply completion-region--opening) (message "No match")) 'empty)
        ('expand (completion-region--expand data field answer))
        ('take (romacs-capf--install answer (cdr completion-region--state)) (completion-region--take data field))
        ('draw (romacs-capf--install answer (cdr completion-region--state)) (completion-region--draw data field))))))

(defun completion-region--check (action data field phase)
  (let* ((start (marker-position (car data)))
         (same (equal field completion-region--field))
         (shown (and same romacs-capf--position))
         (ask (if (memq action '(check narrow)) completion-in-region-mode--predicate
                (and (or shown (not same)) completion-region--provider)))
         (answer (if ask (funcall ask) t)))
    ;; A CAPF may probe by inserting and deleting text.  Use its fresh
    ;; answer if the field is intact, never the listing from before the edit.
    (when (and (eq data (romacs-capf--here)) (equal (cdr field) (cdr (romacs-capf--input))))
      (unless (= (car field) (buffer-chars-modified-tick))
        (setq same nil shown nil))
      (cond
       ;; A provider may have captured numeric bounds before output moved us.
       ((/= start (car data)) (setq completion-region--field nil))
       ((not answer) nil)
       ((and (not shown) (plist-get romacs-capf--properties :romacs-choose))
        (and same (romacs-capf--offer data field)))
       ((and same romacs-complete-loading)
        (unless (eq romacs-complete-loading 'failed)
          (when (and (eq action 'resume) (not romacs-capf--frame)) (romacs-capf--searching))
          'pending))
       (shown (or (= romacs-capf--position start) (completion-region--draw data field)))
       (t
        (when (eq (car-safe answer) completion-in-region--capf)
          (pcase-let ((`(,_ ,end ,table . ,props) (cdr answer)))
            (set-marker (cadr data) end)
            (setcdr (cdr data) (list table (plist-get props :predicate)))
            (setq romacs-capf--properties props)))
        (when (<= (point) (cadr data))
          (setq completion-region--field (romacs-capf--input))
          ;; The command checks lifetime.  Let redisplay show the edit
          ;; before searching the latest checked table.
          (if (and (eq action 'narrow) romacs-capf--frame (not same))
              'queued
            (romacs-capf--with-table
              (completion-region--match data completion-region--field (memq phase '(waiting searching)))))))))))

(defun completion-region--finish (data outcome &optional context)
  "Commit OUTCOME only to the region that began this step."
  (when (eq data completion-in-region--data)
    (let* ((name (and (memq outcome '(displayed selected)) (romacs-capf--chosen-p) (romacs-capf--candidate)))
           (next (completion-region--next completion-region--state outcome (or name context))))
      (unless (eq (car next) 'retry) (setq completion-region--opening nil))
      (completion-region--keys (cdr next))
      (pcase (car next)
        ('close (romacs-capf-cancel))
        ('dismiss (romacs-popup-hide romacs-capf--card))
        ('wait
         (romacs-capf--waiting)
         (unless romacs-capf--frame (completion-region--defer 0.3)))
        ('schedule (setq romacs-capf--position nil) (completion-region--defer 0))
        ('retry (completion-region--defer)))
      (when-let* ((hint (plist-get romacs-capf--properties :romacs-hint)))
        (funcall hint (if name (keymap-parent romacs-capf--map) 'held))))))

(defun completion-region--post-event ()
  (setq completion-region--command nil)
  (cond ((and (plist-get romacs-capf--properties :romacs-choose)
              (romacs-capf--settled-p) (= romacs-capf--position (car completion-in-region--data))) 'occupied)
        ((and completion-region--field (romacs-capf--here)
              (/= (cddr completion-region--field) (- (point) (car completion-in-region--data)))) 'reposition)
        (t 'post)))

(defun completion-region--outcome (result event current moved searching)
  "Translate a completed step's observations to a region event."
  (cond ((eq event 'back) (if (and current (eq result t)) 'displayed 'leave))
        ((eq result 'stale) 'late)
        ((not current) (cond ((not (eq event 'timer)) 'edited) (moved 'displaced) (t 'invalid)))
        ((eq result 'pending) (if searching 'searching 'pending))
        ((memq result '(hidden queued empty)) result)
        (result (if (eq event 'select) 'selected 'displayed))
        (t 'invalid)))

(defun completion-region--run (action data field phase)
  (romacs-capf--with-table
    (pcase action
      ('match (romacs-capf--setup data field (if (plist-get romacs-capf--properties :romacs-choose) #'romacs-capf--offer #'completion-region--match)))
      ('back (romacs-capf--setup data field #'completion-region--draw))
      ('search (when (equal field completion-region--field) (completion-region--match data field)))
      ('refit (completion-region--draw data field))
      ('replace (romacs-capf--offer data field))
      ('take (completion-region--take data field))
      (_ (completion-region--check action data field phase)))))

(defun completion-region-step (event)
  "Run one EVENT under the same session guard, including the lifetime check."
  (let* ((command (or completion-region--command (eq event 'post)))
         (event (if (eq event 'post) (completion-region--post-event) event))
         (data completion-in-region--data)
         (phase (car completion-region--state))
         (next (completion-region--next completion-region--state event))
         (action (car next))
         (outcome 'failed))
    (when (eq action 'retry) (completion-region--defer) (setq action nil))
    (when action
      (setq completion-region--state (cdr next))
      (unwind-protect
          (condition-case nil
              (when (and (romacs-capf--here) (<= (point-min) (car data) (point) (cadr data) (point-max)))
                (let* ((start (marker-position (car data)))
                       (field (romacs-capf--input))
                       (result (completion-region--run action data field phase)))
                  (setq outcome
                        (completion-region--outcome
                         result event
                         (completion-region--current data (if result completion-region--field field))
                         (and (eq data completion-in-region--data) (/= start (car data)))
                         (and (eq result 'pending) romacs-capf--frame
                              (not (buffer-local-value 'romacs-complete--candidates romacs-capf--card)))))))
            (quit (setq outcome 'leave) (signal 'quit nil)))
        (completion-region--finish data outcome (pcase outcome ('displaced phase) ('failed (or command (eq event 'back))))))
      (if (eq outcome 'empty) (and (eq action 'search) 'empty) (not (memq outcome '(invalid failed)))))))

(defun completion-region--callback (function &rest args)
  (when function
    (pcase-let ((`(,minibuffer-completion-table ,minibuffer-completion-predicate
                   ,completion-extra-properties ,completion-in-region-mode-predicate
                   ,completion--provider) completion--outer-context))
      (let ((completion--outer-context nil))
        (apply function args)))))

(defun completion-region--take (data input)
  (if-let* ((choose (plist-get romacs-capf--properties :romacs-choose)))
      (let ((row (romacs-capf--candidate)))
        (romacs-capf-cancel)
        (completion-region--callback choose row))
    (completion-region--insert data input)))

(defun completion-region--edit (beg end text edit &optional finish)
  "Run EDIT replacing BEG..END by TEXT, then FINISH, as one change.
A file question can refuse the edit after another turn added text.
Only roll back our own change, even if a later change hook signals."
  (let* ((source (current-buffer))
         (start (if (markerp beg) (marker-position beg) beg))
         (old (- end beg))
         (group (prepare-change-group))
         (undo-outer-limit nil)
         (undo-limit most-positive-fixnum)
         (undo-strong-limit most-positive-fixnum)
         (rollback nil)
         (notice (lambda (from to removed)
                   (when (and (= from start) (= removed old) (= (- to from) (length text))
                              (equal text (buffer-substring-no-properties from to)))
                     (setq rollback t)))))
    (unwind-protect
        (progn
          (activate-change-group group)
          (add-hook 'after-change-functions notice -100 t)
          (funcall edit)
          (setq rollback t)
          (when finish
            (funcall finish)
            (undo-amalgamate-change-group group))
          (setq rollback nil))
      (when (buffer-live-p source)
        (with-current-buffer source
          (remove-hook 'after-change-functions notice t)
          (if rollback (cancel-change-group group) (accept-change-group group)))))))

(defun completion-region--insert (data input)
  (pcase-let* ((`(,start ,end ,table ,pred) data)
               (candidate (romacs-capf--candidate))
               (base (buffer-local-value 'romacs-complete--base romacs-capf--card))
               (result (if (string-empty-p base) candidate (concat base candidate)))
               (suffix (buffer-substring-no-properties (point) end))
               (field (completion-boundaries (buffer-substring-no-properties start (point)) table pred suffix))
               (valid (completion-region--current data input))
               (exact (and valid (= (length result) (car (completion-boundaries result table pred "")))))
               (stop (+ (point) (cdr field))))
    (when (and valid (completion-region--current data input)
               (eq candidate (romacs-capf--candidate)))
      (when (and (< stop end) (not (string-empty-p result))
                 (= (char-after stop) (aref result (1- (length result)))))
        (setq stop (1+ stop)))
      ;; The callback may kill its buffer.  Finish the atomic edit first,
      ;; retaining the undo position for a failed package edit.
      (let ((source (current-buffer)) (undo (unless (eq buffer-undo-list t) (prepare-change-group))) done)
        (setq completion-region--opening nil completion-region--field nil)
        (completion-region--edit start stop result (lambda () (completion--replace start stop result)))
        (unwind-protect
            (progn
              ;; A file question can close the card during a successful edit.
              (when (eq source (current-buffer))
                (when (and (not exact) (eq data (romacs-capf--here))) (romacs-capf-cancel))
                (completion-region--callback (plist-get completion-extra-properties :exit-function)
                                             result (if exact 'exact 'finished)))
              (setq done t)
              (and exact 'stale))
          (when (and (not done) undo (buffer-live-p source)) (cancel-change-group undo)))))))

(defun completion-region--expand (data input answer)
  (pcase-let* ((`(,start ,end ,table ,pred) data)
               (`(,text . ,pos) (cdr input))
               (try (completion-try-completion text table pred pos)))
    (when (completion-region--current data input)
      (if (input-pending-p) 'stale
        (setq completion-region--opening nil)
        (if (or (not (consp try)) (equal text (car try)))
            (progn (romacs-capf--install answer (cdr completion-region--state)) (completion-region--draw data input))
          (completion--replace start end (car try))
          (when (eq data (romacs-capf--here)) (goto-char (+ start (cdr try))))
          'stale)))))

(defun romacs-capf--hooks (on)
  (let ((change (if on #'add-hook #'remove-hook)))
    (funcall change 'minibuffer-setup-hook #'romacs-capf--make-way)
    (funcall change 'pre-command-hook #'romacs-capf--before)
    (funcall change 'window-selection-change-functions #'romacs-capf--selection)
    (funcall change 'window-buffer-change-functions #'romacs-capf--selection)
    (funcall change 'window-size-change-functions #'romacs-capf--refit)
    (funcall change 'window-configuration-change-hook #'romacs-capf--refit)
    (funcall change 'window-scroll-functions #'romacs-capf--refit)
    (funcall change 'romacs-floater-hide-functions #'romacs-capf--hidden)
    (funcall change 'delete-frame-functions #'romacs-capf--deleted)
    (pcase-dolist (`(,hook ,fn) '((after-change-functions completion-region--changed)
                                  (kill-buffer-hook romacs-capf-cancel)
                                  (change-major-mode-hook romacs-capf-cancel)
                                  (minibuffer-exit-hook romacs-capf-cancel)
                                  (text-scale-mode-hook completion-region--defer)
                                  (romacs-input-after-fit-hook romacs-capf--refit)))
      (if on (add-hook hook fn nil t) (remove-hook hook fn t)))))

(defun romacs-capf-cancel ()
  "Close the card, keeping the text as typed."
  (interactive nil completion-in-region-mode)
  (when romacs-capf--source
    (with-current-buffer (if (buffer-live-p romacs-capf--source) romacs-capf--source (current-buffer))
      (completion-in-region-mode -1))))

(defun romacs-capf--asked-p (window)
  "Whether a question on the root frame of WINDOW has the next key."
  (and (romacs-layer-question-reads-p) (fboundp 'rmc--asking-toast)
       (rmc--asking-toast (romacs-chrome-root-frame window))))

(defvar-local romacs-capf--life nil
  "A symbol of its own for the time this buffer has its major mode.")

(defun romacs-capf--place (window)
  "WINDOW, its buffer, its point, the state of the text and whose completion it is.
That ends with the major mode, as the card does (`romacs-capf--hooks').
Last is whether an open card's keys have no newer ones over them, which they
would cover once back."
  (with-current-buffer (window-buffer window)
    (list window (current-buffer) (window-point window) (buffer-chars-modified-tick)
          ;; Copied, as either can be edited in place; the buffer's own leaves the rest to the default by its t.
          (copy-tree (list completion-at-point-functions (default-value 'completion-at-point-functions)))
          (or romacs-capf--life (setq romacs-capf--life (make-symbol "life")))
          (not (seq-some #'keymapp (cdr (memq romacs-capf--map (reverse overriding-terminal-local-map))))))))

(defun romacs-capf--again ()
  "Return a function that opens the card again as it is, if nothing has changed.
It has the rows and the choice, and asks no table for them.  Then whoever
offered them has it show what came meanwhile (`completion-region-offer')."
  (pcase-let* ((place (romacs-capf--place romacs-capf--window)) (`(,start ,end . ,more) completion-in-region--data)
               (args `(,(marker-position start) ,(marker-position end) . ,more))
               (properties romacs-capf--properties) (provider completion-region--provider) (predicate completion-in-region-mode--predicate)
               (state completion-region--state) (listing romacs-capf--listing) (ignored romacs-capf--ignored)
               (locals (mapcar (lambda (sym) (cons sym (buffer-local-value sym romacs-capf--card))) romacs-capf--locals))
               ;; Put aside, as by a search, the keys are back when that ends.
               (map (unless (memq romacs-capf--map overriding-terminal-local-map) (make-sparse-keymap)))
               (restore (lambda ()
                          (setq completion-region--state state romacs-capf--listing listing romacs-capf--ignored ignored)
                          (setcdr romacs-capf--map map)
                          (with-current-buffer romacs-capf--card (pcase-dolist (`(,sym . ,value) locals) (set sym value))))))
    (lambda ()
      (when (and (not romacs-capf--source) (equal place (romacs-capf--place (selected-window)))
                 (not (romacs-capf--asked-p (selected-window))))
        (with-current-buffer (window-buffer)
          (let ((completion-extra-properties properties) (completion-in-region-mode-predicate predicate) (completion--provider provider))
            (apply #'romacs-capf--open `(,@args ,restore)))
          ;; Not over a card that a hook put in its place; one that cannot be refreshed closes.
          (when-let* (((eq properties romacs-capf--properties)) (refresh (plist-get properties :romacs-refresh)))
            (condition-case err (funcall refresh)
              ((error quit) (when (eq properties romacs-capf--properties) (romacs-capf-cancel))
               (signal (car err) (cdr err))))))))))

(defun romacs-capf--make-way ()
  "Close the card, as something else asks: after a question it is back."
  (when romacs-capf--source
    (when (and (bound-and-true-p rmc--after) (eq (car completion-region--state) 'shown) (window-live-p romacs-capf--window))
      (rmc-after-question (romacs-capf--again)))
    (romacs-capf-cancel)))

(defun romacs-capf--question ()
  "Close the card if a question on its root frame has the next key."
  (when (and romacs-capf--source (romacs-capf--asked-p romacs-capf--window)) (romacs-capf--make-way)))
(add-hook 'romacs-layer-question-hook #'romacs-capf--question)

(defconst romacs-capf--locals
  '(romacs-complete--shown romacs-complete--candidates romacs-complete--input
    romacs-complete--groups romacs-complete--titles romacs-complete--note-column romacs-capf--width
    romacs-complete--allow-prompt romacs-complete--total romacs-capf--visible
    romacs-complete--metadata romacs-complete--hilit romacs-complete--scroll
    romacs-complete--base romacs-complete--index romacs-complete--lock-candidate)
  "What the card's buffer has of the rows it shows.")

(defun romacs-capf--close ()
  (with-current-buffer (if (buffer-live-p romacs-capf--source) romacs-capf--source (current-buffer))
    (romacs-capf--hooks nil)
    (kill-local-variable 'romacs-complete-loading)
    (completion-region--keys nil)
    (when completion-region--timer (cancel-timer completion-region--timer))
    (setq romacs-capf--window nil romacs-capf--source nil completion-region--field nil
          romacs-capf--frame nil completion-region--opening nil completion-region--timer nil
          completion-region--command nil completion-region--provider nil
          romacs-capf--properties nil romacs-capf--listing nil romacs-capf--ignored nil romacs-capf--side nil)
    (romacs-gesture-end romacs-capf--card)
    (with-current-buffer romacs-capf--card
      (erase-buffer)
      (dolist (sym romacs-capf--locals) (kill-local-variable sym)))
    (romacs-popup-hide romacs-capf--card)))

(defun romacs-capf--hidden (_frame buffer)
  (when (eq buffer romacs-capf--source) (romacs-capf-cancel)))

(defun romacs-capf--selection (_frame)
  (unless (romacs-capf--selected-p) (romacs-capf-cancel)))

(defun romacs-capf--deleted (frame)
  (when (memq frame (list (window-frame romacs-capf--window) romacs-capf--frame))
    (romacs-capf-cancel)))

(defun romacs-capf--refit (&optional object &rest _)
  (when (and (or (not (windowp object)) (eq object romacs-capf--window)) (romacs-capf--settled-p))
    (completion-region-step 'timer)))

(defun romacs-capf--ready ()
  (and (eq (car completion-region--state) 'shown) (romacs-capf--settled-p)))

(defun romacs-capf--settled-p ()
  (and (memq (car completion-region--state) '(shown hidden)) (romacs-capf--here)
       (equal completion-region--field (romacs-capf--input))))

(defun romacs-capf--before ()
  "Let an unchosen Return run without a card."
  (setq completion-region--command this-command)
  (when (and (eq this-command 'ignore) (memq last-command-event '(13 return)))
    (let ((next (completion-region--next completion-region--state 'return (completion-region--trigger))))
      (when (eq (car next) 'consume) (completion-region--keys (cdr next)))))
  (when (or (not (eq (window-buffer) romacs-capf--source))
            (eq (car completion-region--state) 'lost)
            (and (memq last-command-event '(13 return))
                 (not (memq this-command '(ignore romacs-capf-cancel)))
                 (not (eq (indirect-function this-command) (indirect-function 'romacs-capf-accept)))))
    (romacs-capf-cancel)))

(defun romacs-capf--unmatched-tab ()
  "Run the source's TAB if this key would have arrived after the card closed."
  (when (and (memq last-command-event '(9 tab)) (not completion-in-region-mode))
    (let ((command (or (key-binding (vector last-command-event)) (key-binding "\t"))))
      (when (and (commandp command)
                 (not (eq (indirect-function command) (indirect-function 'romacs-capf-accept))))
        (setq this-command command)
        (command-execute command)))))

(defun romacs-capf--command-ready (event)
  "Resolve EVENT against this session alone.  A click belongs to its original rows."
  (when-let* ((data (romacs-capf--here)))
    (let* ((next (completion-region--next completion-region--state event (completion-region--trigger)))
           (action (car next)))
      (pcase action
        ((or 'take 'use) (and (romacs-capf--ready) (not (completion-region--notice-p))))
        ('hold (completion-region--keys (cdr next)) nil)
        ((or 'search 'refresh)
         (let ((result (completion-region-step 'timer)))
           (cond ((and (eq result 'empty) (eq event 'tab)) (romacs-capf--unmatched-tab) nil)
                 ((or (not (eq data (romacs-capf--here))) (eq event 'click)) nil)
                 ((eq action 'search) (romacs-capf--command-ready event))
                 ((and (romacs-capf--ready) (equal (cddr next) (cdr completion-region--state))) t)
                 (t (romacs-capf-cancel) nil))))))))

(defun romacs-capf-next (&optional n)
  "Choose the next row, moving N rows."
  (interactive "p" completion-in-region-mode)
  (when (romacs-capf--command-ready 'move)
    (with-current-buffer romacs-capf--card
      (romacs-complete--goto (mod (romacs-capf--row (or n 1)) romacs-complete--total)))
    (completion-region-step 'select)))

(defun romacs-capf-previous (&optional n)
  "Choose the preceding row, moving N rows."
  (interactive "p" completion-in-region-mode)
  (romacs-capf-next (- (or n 1))))

(defun romacs-capf-accept ()
  "Take the chosen row or, with TAB, the offered row."
  (interactive nil completion-in-region-mode)
  (when (romacs-capf--command-ready (if (memq last-command-event '(13 return)) 'return 'tab))
    (completion-region-step 'accept)))

(defun romacs-capf-mouse-press (event)
  "Choose the row pressed by EVENT without leaving the source."
  (declare (completion ignore))
  (interactive "e")
  (with-current-buffer romacs-capf--source
    (when (and (romacs-capf--command-ready 'click)
               (with-current-buffer romacs-capf--card (romacs-complete-mouse--hold event)))
      (completion-region-step 'select))))

(defun romacs-capf-mouse-choose (event)
  "Take the row where EVENT completes a click."
  (declare (completion ignore))
  (interactive "e")
  (with-current-buffer romacs-capf--source
    (if (romacs-capf--command-ready 'click)
        (when (with-current-buffer romacs-capf--card (romacs-complete-mouse--choose-p event))
          (completion-region-step 'accept))
      (romacs-gesture-end romacs-capf--card))))

(defun romacs-capf-mouse-wheel (event)
  "Move through the choices by the wheel distance in EVENT."
  (declare (completion ignore))
  (interactive "e")
  (with-current-buffer romacs-capf--source
    (let ((romacs-complete-scroll-margin 0))
      (when (and (romacs-capf--command-ready 'wheel)
                 (with-current-buffer romacs-capf--card
                   (romacs-complete--scroll-by (romacs-floater-wheel-lines event)
                                               (count-lines (point-min) (point-max)) t)))
        (completion-region-step 'select)))))

(defvar romacs-capf--mouse-map
  (romacs-complete-mouse--map #'romacs-capf-mouse-press #'romacs-capf-mouse-choose
                              #'romacs-capf-mouse-wheel))

(defun romacs-capf--begin (start end table pred)
  "Open a card for START to END, unless a question has the next key."
  (unless (romacs-capf--asked-p (selected-window))
    (romacs-capf--open start end table pred)))

(defun romacs-capf--open (start end table pred &optional back)
  "Open a card for START to END with TABLE and PRED.
BACK, a function, makes it the one that a question closed."
  (if romacs-capf--source (romacs-capf-cancel)
    (when completion-in-region-mode (completion-in-region-mode -1)))
  (when (minibuffer--completions-visible)
    (remove-hook 'after-change-functions #'completions--after-change t)
    (minibuffer-hide-completions))
  (let ((data (list (copy-marker start) (copy-marker end t) table pred)))
    (setq romacs-capf--source (current-buffer) romacs-capf--window (selected-window)
          romacs-capf--listing (list nil)
          romacs-capf--card (get-buffer-create " *completion at point*")
          romacs-capf--properties completion-extra-properties completion-in-region--data data)
    (setq completion-region--command this-command
          completion-region--opening (not back) completion-region--field (romacs-capf--input)
          completion-region--provider (and (eq completion--provider completion-in-region-mode-predicate) completion--provider))
    (when back (funcall back))
    (completion-region-step (if back 'back 'open))))

(defun romacs-capf--setup (data field show)
  "Start the session of DATA, and have SHOW, called with it and FIELD, show it."
  (romacs-capf--hooks t)
  (with-current-buffer romacs-capf--card
    (romacs-complete-mouse--install romacs-capf--mouse-map)
    (setq-local romacs-layer-choice t
                face-remapping-alist (cons '(shadow romacs-complete-note) (romacs-complete--row-faces nil))
                truncate-lines t cursor-type nil mode-line-format nil
                header-line-format nil tab-line-format nil buffer-undo-list t))
  (let ((completion-in-region-mode-predicate (or completion-in-region-mode-predicate #'always)))
    (completion-in-region-mode 1))
  (when (eq data (romacs-capf--here))
    (completion-region--keys completion-region--state)
    (when (completion-region--current data field)
      (funcall show data field))))

(defun completion-region-offering-p (choose)
  "Whether the current buffer owns a card with handler CHOOSE."
  (and (eq (current-buffer) romacs-capf--source) (eq choose (plist-get romacs-capf--properties :romacs-choose))))

(defun completion-region-offer (start rows choose top &optional hint map refresh)
  "Offer already ranked ROWS from START to point, anchored above TOP.
The trigger chose the first row.  CHOOSE takes a (LABEL NOTE ACTION)
row instead of inserting its label.  A sole ignore action is a notice.
If visible actions disappear without an edit, Return dismisses the
trigger once.  An empty result or no room at opening leaves Return alone.
MAP supplies caller bindings over the card's keys.
HINT receives the active choice map or `held' while Return is ignored.
REFRESH offers the rows of now, once the card is back after a question."
  (if (completion-region-offering-p choose)
      (progn
        (set-marker (car completion-in-region--data) start)
        (set-marker (cadr completion-in-region--data) (point))
        (setf (nth 2 completion-in-region--data) rows)
        (completion-region-step 'replace))
    (let ((completion-extra-properties
           (list :romacs-choose choose :romacs-top top :romacs-hint hint :romacs-map map :romacs-refresh refresh))
          (completion-in-region-mode-predicate #'always))
      (romacs-capf--begin start (point) rows nil))))

(defun romacs-capf--offer (data field)
  (let ((same (equal (cdr field) (cdr completion-region--field)))
        (rows (vconcat (nth 2 data))))
    (unless same (setf (plist-get romacs-capf--properties :romacs-seen) nil))
    (setq completion-region--field field)
    (with-current-buffer romacs-capf--card
      (romacs-capf--reset-width rows)
      (unless same (romacs-complete--fit-scroll))
      (setq romacs-complete--index
            (cond ((or (zerop (length rows)) (eq (nth 2 (aref rows 0)) #'ignore)) -1)
                  ((not (plist-get romacs-capf--properties :romacs-seen)) 0)
                  ((< romacs-complete--index 0) -1)
                  (t (or (seq-position rows (romacs-capf--candidate) #'equal) -1)))
            romacs-complete--candidates rows romacs-complete--total (length rows)))
    (if (input-pending-p)
        (progn
          (setq romacs-capf--position nil)
          (completion-region--keys '(stale))
          'stale)
      (completion-region--draw data field))))

(defun romacs-complete-at-point (start end table &optional pred)
  "Complete START to END with TABLE and PRED, offering matches beside point."
  (if (or noninteractive (not (display-graphic-p))
          (not (eq (current-buffer) (window-buffer))))
      (completion--in-region start end table pred)
    (romacs-capf--begin start end table pred)))

(provide 'completion-region)
;;; completion-region.el ends here
