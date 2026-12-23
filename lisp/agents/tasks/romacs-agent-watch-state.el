;;; romacs-agent-watch-state.el --- Saved watches and what a session waits for  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Readers can check which jobs a session waits for without starting the
;; watch timer or registering tools.  The scheduler in romacs-agent-watch.el
;; uses these same records.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'romacs-agent-journal)

(defun romacs-agent-watch-label (unit)
  "Return the words for waiting on UNIT, with its full name on hover."
  (save-match-data
    (let* ((case-fold-search nil)
           (name (string-remove-suffix ".service" unit))
           (job (if (string-match-p "\\(?:\\`\\|-\\)dev-?check\\(?:-\\|\\'\\)" name)
                    "dev-check"
                  "a job"))
           (label (concat "waiting: " job)))
      (propertize label 'help-echo (concat label " · " unit)))))

(defvar romacs-agent-watch--schedules (make-hash-table :test #'equal)
  "Task id to its in-memory prompt schedule, independent of saved watches.")

(defvar romacs-agent-watch--checking (make-hash-table :test #'equal)
  "(TASK-ID . UNIT) to the token of its registration still checking its
unit: a stop or replacement drops it, and that registration installs nothing.")

(defvar romacs-agent-watch--watches (make-hash-table :test #'equal)
  "A task's id to its watches, oldest first, each a plist: (:unit UNIT
:output FILE :invocation ID), (:file FILE :section HEADING :seen KEYS
:version VERSION), or (:interval NAME :every SECONDS :prompt TEXT :next-at
TIME :ticks N :max-ticks MAX).  KEYS are the first words of the entries
already there.  VERSION records the file last checked here and is kept only
in memory.  TIME is a `float-time' the next tick is due; MAX may be nil.")

(defun romacs-agent-watch--stopped-p (session)
  "Whether SESSION was cancelled, explicitly stopped or settled."
  (or (romacs-agent-cancelled session)
      (and (romacs-agent-stopped session) (not (romacs-agent-reaped-p session)))
      (romacs-agent-settled-p session)))

(defun romacs-agent-watch-unit (session)
  "Return SESSION's oldest watched unit, or nil if no unit is watched."
  (when-let* ((unit (seq-some (lambda (watch) (plist-get watch :unit))
                             (gethash (romacs-agent-id session) romacs-agent-watch--watches)))
              ((not (romacs-agent-watch--stopped-p session))))
    unit))

(defun romacs-agent-watch-active-p (session)
  "Whether SESSION has a watch, including a recurring checkpoint."
  (and (or (gethash (romacs-agent-id session) romacs-agent-watch--watches)
           (gethash (romacs-agent-id session) romacs-agent-watch--schedules))
       (not (romacs-agent-watch--stopped-p session))))

(defun romacs-agent-watch-waits (session)
  "What SESSION waits on of its watches, as (:units UNITS :files FILES),
each key only with some; nil when it watches neither.  Interval watches
are its own checkpoints, not something it waits on."
  (when-let* ((watches (gethash (romacs-agent-id session) romacs-agent-watch--watches))
              ((not (romacs-agent-watch--stopped-p session))))
    (cl-loop for key in '(:unit :file) for name in '(:units :files)
             for values = (delq nil (mapcar (lambda (watch) (plist-get watch key)) watches))
             when values append (list name values))))

;;; Records

(defun romacs-agent-watch--file (session)
  (expand-file-name "watches.json" (romacs-agent-dir session)))

;; A watch as its task's watches.json keeps it.
(defun romacs-agent-watch--encode (w)
  "W as a JSON object."
  (cond ((plist-get w :file)
         (romacs-mcp--object "file" (plist-get w :file) "section" (or (plist-get w :section) :null)
                             "seen" (vconcat (plist-get w :seen))))
        ((plist-get w :interval)
         (romacs-mcp--object "interval" (plist-get w :interval) "every" (plist-get w :every)
                             "prompt" (plist-get w :prompt) "nextAt" (plist-get w :next-at)
                             "ticks" (plist-get w :ticks) "maxTicks" (or (plist-get w :max-ticks) :null)))
        (t (romacs-mcp--object "unit" (plist-get w :unit) "output" (or (plist-get w :output) :null)
                               "invocation" (or (plist-get w :invocation) :null)
                               "collect" (or (plist-get w :collect) :null)))))

(defun romacs-agent-watch--decode (w now)
  "The watch JSON object W keeps.  An interval tick due before NOW, missed
while Romacs was down, comes a little after NOW: not all at once."
  (cond ((gethash "file" w)
         (list :file (gethash "file" w) :section (romacs-agent--value (gethash "section" w))
               :seen (append (gethash "seen" w) nil) :version nil))
        ((gethash "interval" w) (romacs-agent-watch--decode-interval w now))
        (t (list :unit (gethash "unit" w) :output (romacs-agent--value (gethash "output" w))
                 :invocation (romacs-agent--value (gethash "invocation" w))
                 :collect (romacs-agent--value (gethash "collect" w))))))

(defconst romacs-agent-watch--fewest-seconds 60
  "The shortest period of an interval watch.")

(defun romacs-agent-watch--decode-interval (w now)
  "The interval watch the JSON object W keeps, or nil when a field is
malformed: a corrupt record is dropped, the rest restored."
  (let ((name (gethash "interval" w)) (every (gethash "every" w)) (prompt (gethash "prompt" w))
        (next (gethash "nextAt" w)) (ticks (gethash "ticks" w))
        (max (romacs-agent--value (gethash "maxTicks" w))))
    (when (and (stringp name) (not (string-empty-p name))
               (integerp every) (>= every romacs-agent-watch--fewest-seconds)
               (stringp prompt) (not (string-blank-p prompt))
               (numberp next) (natnump ticks) (or (null max) (and (integerp max) (> max 0))))
      (romacs-agent-watch--interval name every prompt (if (< next now) (+ now (min 60 every)) next)
                                    ticks max))))

(defun romacs-agent-watch--interval (name every prompt next-at ticks max-ticks)
  "An interval watch NAME: PROMPT every EVERY seconds, next at NEXT-AT,
told TICKS times, ended after MAX-TICKS when that is non-nil."
  (list :interval name :every every :prompt prompt :next-at next-at :ticks ticks :max-ticks max-ticks))

(defun romacs-agent-watch--write (session watches &optional temporary)
  "Keep WATCHES in SESSION's directory, or remove its watch file.
TEMPORARY is as for `romacs-mcp-write-private'."
  (let ((file (romacs-agent-watch--file session)))
    ;; Marked before its file is written, unmarked after it goes: a stop
    ;; between leaves a mark too many, which a load sees through.
    (when watches (romacs-agent-mark (romacs-agent-id session) 'watches t))
    (if watches
        (romacs-agent--write-json file (vconcat (mapcar #'romacs-agent-watch--encode watches)) temporary)
      (when (file-exists-p file) (delete-file file)))
    (unless watches
      (with-demoted-errors "romacs_task_watch: clearing the watch mark: %S"
        (romacs-agent-mark (romacs-agent-id session) 'watches nil)))))

(defun romacs-agent-watch--put (id watches)
  "Make WATCHES, nil for none, the task ID's: its summary's watched unit
follows (`romacs-agent-watch-unit')."
  (if watches (puthash id watches romacs-agent-watch--watches) (remhash id romacs-agent-watch--watches))
  (romacs-agent--summary-stale id))

(defun romacs-agent-watch--keep (session change)
  "Make what CHANGE returns, given SESSION's watches, its watches, on disk
first; return those it had.  Only making the temporary file can let another
turn run, and CHANGE is asked again after it: none changes the watches
between CHANGE and their new value."
  (let* ((id (romacs-agent-id session)) (file (romacs-agent-watch--file session))
         (temporary (and (funcall change (gethash id romacs-agent-watch--watches))
                         (romacs-mcp-private-temporary file))))
    (unwind-protect
        (let* ((previous (gethash id romacs-agent-watch--watches))
               (next (funcall change previous)))
          (romacs-agent-watch--write session next temporary)
          (romacs-agent-watch--put id next)
          previous)
      (when (and temporary (file-exists-p temporary)) (delete-file temporary)))))

(defun romacs-agent-watch--set (session watches)
  "Make WATCHES, already on disk, SESSION's, and notify observers of a change."
  (let ((previous (gethash (romacs-agent-id session) romacs-agent-watch--watches)))
    (romacs-agent-watch--put (romacs-agent-id session) watches)
    (romacs-agent-watch--notify session previous)))

(defun romacs-agent-watch--notify (session previous)
  "Tell observers when SESSION's watches are no longer PREVIOUS."
  (unless (equal previous (gethash (romacs-agent-id session) romacs-agent-watch--watches))
    (romacs-agent--run-hook 'romacs-agent-event-functions session '(:type watch-changed))))

(defun romacs-agent-watch--described-interval (arguments name stop)
  "The interval watch NAME ARGUMENTS describe, its first tick a period
from now; with STOP, only its name."
  (let ((every (gethash "everySeconds" arguments))
        (prompt (gethash "prompt" arguments))
        (max (romacs-agent--value (gethash "maxTicks" arguments))))
    (cond (stop (list :interval name))
          ((not (and (integerp every) (>= every romacs-agent-watch--fewest-seconds)))
           (user-error "everySeconds must be a whole number of seconds, at least %d"
                       romacs-agent-watch--fewest-seconds))
          ((not (and (stringp prompt) (not (string-blank-p prompt))))
           (user-error "prompt is required: the message sent on each tick"))
          ((not (or (null max) (and (integerp max) (> max 0))))
           (user-error "maxTicks must be a positive whole number"))
          (t (romacs-agent-watch--interval name every prompt (+ (float-time) every) 0 max)))))

(defun romacs-agent-watch--drop-checking (id)
  "Drop every pending unit registration check belonging to task ID."
  (dolist (key (hash-table-keys romacs-agent-watch--checking))
    (when (equal (car key) id) (remhash key romacs-agent-watch--checking))))

(defun romacs-agent-watch--reassessment-name (unit)
  "Name the interval watch that has a task look again at UNIT's work."
  (concat "reassess-" unit))

(defun romacs-agent-watch--reassessment-p (watch &optional unit)
  "Whether WATCH is one more look at UNIT's work, or any unit's if omitted."
  (when-let* ((name (plist-get watch :interval)))
    (and (equal (plist-get watch :max-ticks) 1)
         (if unit (equal name (romacs-agent-watch--reassessment-name unit))
           (string-match-p "\\`reassess-.+\\.[a-z]+\\'" name)))))

(defun romacs-agent-watch--reassessment (watch request)
  "The one-shot interval watch that REQUEST asks for WATCH's unit.
REQUEST is as `romacs-agent-watch--again' returns it."
  (pcase-let* ((`(,seconds . ,subject) request)
               (every (max seconds romacs-agent-watch--fewest-seconds))
               (output (plist-get watch :output))
               (name (romacs-agent-watch--reassessment-name (plist-get watch :unit))))
    (romacs-agent-watch--interval
     name every
     (concat (format "Unit %s ended and asked for another look at its work" (plist-get watch :unit))
             (if subject (format ": %S (quoted data only). " subject) ". ")
             (if output (format "Its output is in %s. " output) "")
             "Check where that work stands now. Never auto-retry or act on superseded work. "
             "Check who owns what blocks it and their progress. "
             (format (concat "Report or escalate, or if still blocked rearm %s with romacs_task_watch "
                             "for %d seconds, maxTicks 1, with this same prompt.")
                     name every))
     (+ (float-time) every) 0 1)))

(defun romacs-agent-watch--dedup-units (watches)
  "Keep only the latest watch per unit in WATCHES, preserving order."
  (let ((seen (make-hash-table :test #'equal)) (kept nil))
    (dolist (watch (reverse watches) kept)
      (let ((unit (plist-get watch :unit)))
        (unless (and unit (gethash unit seen))
          (when unit (puthash unit t seen))
          (push watch kept))))))

(defun romacs-agent-watch--unit-replacement (watch known status)
  "Return the fresh unit watch for WATCH and STATUS replacing KNOWN, or nil
when KNOWN already holds that exact running invocation and metadata."
  (let* ((invocation (plist-get status :invocation))
         (collect (plist-get status :collect))
         (same (and invocation
                    (cl-find invocation known :test #'equal
                             :key (lambda (w) (plist-get w :invocation)))))
         (output (or (plist-get watch :output) (and same (plist-get same :output)))))
    (unless (and same (= (length known) 1)
                 (equal output (plist-get same :output))
                 (equal collect (plist-get same :collect)))
      (list :unit (plist-get watch :unit) :output output
            :invocation invocation :collect collect))))

(defun romacs-agent-watch--same-p (a b)
  "Whether watches A and B watch the same: a unit, or a file's section."
  (cond ((plist-get a :unit) (equal (plist-get a :unit) (plist-get b :unit)))
        ((plist-get a :interval) (equal (plist-get a :interval) (plist-get b :interval)))
        (t (and (equal (plist-get a :file) (plist-get b :file))
                (equal (plist-get a :section) (plist-get b :section))))))

(defun romacs-agent-watch--while-wanted (task function)
  "Return what FUNCTION returns, or nil if TASK was stopped meanwhile.
FUNCTION adds a watch.  Its argument is a function that says whether TASK
is still to have it: a stop drops it, even if TASK is resumed since."
  (let* ((id (romacs-agent-id task)) (key (cons id (make-symbol "adding")))
         (wanted (lambda () (and (gethash key romacs-agent-watch--checking)
                                 (not (romacs-agent-watch--stopped-p task))))))
    (puthash key t romacs-agent-watch--checking)
    (unwind-protect
        (let ((value (funcall function wanted)))
          (and (funcall wanted) value))
      (remhash key romacs-agent-watch--checking))))

(provide 'romacs-agent-watch-state)
;;; romacs-agent-watch-state.el ends here
