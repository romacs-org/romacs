;;; romacs-problems.el --- What is wrong in a buffer, and where  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The one owner of the problems checkers find.  A checker, a SOURCE, only
;; gives lists: `romacs-problems-report' says what it now finds from a
;; buffer, there or in other files, and this file marks it.
;;
;; A list is compared with the marks shown.  A problem that is still there
;; keeps its mark, so publishing costs what changed, nothing blinks, and
;; `romacs-problems-changed-hook' runs only when a reader has news.
;;
;; Lists and problems belong to their source, which may keep them and say
;; the same ones again.  What is known of each here is in an item of ours.
;;
;; A mark is an overlay, which moves with the text.  It has its problem as
;; its `flymake-diagnostic' property, the name packages read.  How a mark
;; looks is its source's to say (`romacs-problem-properties').
;;
;; `romacs-problems-check' schedules the checks.  The backends packages
;; register with Flymake are sources and their diagnostics are problems.

;;; Code:

(require 'cl-lib)
(require 'thingatpt)
(require 'warnings)

(cl-defstruct romacs-problem
  "Something wrong from BEG to END of LOCUS, a buffer or a file's name.
In a file either end may be (LINE . COLUMN); GIVEN keeps both ends as
the source gave them, (BEG . END), and BEG and END become those of the
mark.  LEVEL is `error', `warning' or `note'.  SOURCE found it and names
it by ORIGIN and CODE, strings or nil, with a MESSAGE and DATA of its own.
PROPERTIES is an alist of its mark's overlay properties.  OVERLAY is the
mark it had last, or nil.  TYPE and OVERLAY-PROPERTIES are the original
checker type and any overrides, before deriving LEVEL and PROPERTIES."
  locus beg end given level origin code message data source properties overlay type overlay-properties)

(defun romacs-problems-diagnostic (locus beg end type info &optional data overlay-properties)
  "Make a problem at LOCUS from BEG to END of TYPE with INFO and DATA.
INFO is a message or (ORIGIN CODE MESSAGE).  OVERLAY-PROPERTIES override
the properties of TYPE."
  (pcase-let ((`(,origin ,code ,message) (if (stringp info) (list nil nil info) info)))
    (make-romacs-problem :locus (if (stringp locus) (expand-file-name locus) locus)
                         :beg beg :end end :given (cons beg end) :type type
                         :origin origin :code (if (numberp code) (number-to-string code) code)
                         :message message :data data :overlay-properties overlay-properties)))

(cl-defun romacs-problems-diagnostic-text (diag &optional (parts '(origin code message)))
  "Describe DIAG using PARTS from `flymake-diagnostic-format-alist' in order."
  (cl-loop
   with headline-seen
   for prev-part = nil then part
   for part in parts
   while part
   for text = (pcase part
                ('origin (romacs-problem-origin diag))
                ('code (when-let* ((code (romacs-problem-code diag)))
                         (concat "[" code "]")))
                ('message (romacs-problem-message diag))
                ('oneliner
                 (let ((msg (romacs-problem-message diag)))
                   (substring msg 0 (cl-loop for i from 0 for a across msg
                                             when (eq a ?\n) return i)))))
   when (and (memq part '(origin code)) text) do (setq headline-seen t)
   when (and (memq part '(message oneliner)) headline-seen) concat ":"
   when prev-part concat " "
   when text concat it))

(defvar flymake-diagnostic-types-alist nil
  "Legacy alist of diagnostic types and their display properties.")
(make-obsolete-variable
 'flymake-diagnostic-types-alist
 "Set properties on the diagnostic symbols instead.  See Info
Node `(Flymake)Flymake error types'"
 "27.1")

(defun romacs-problems--type-property (type prop &optional default)
  "Look up PROP for diagnostic TYPE.
If TYPE doesn't declare PROP in its plist or in the symbol of its
associated `flymake-category' return DEFAULT."
  ;; An explicit nil on the type suppresses the fallback.
  (if (plist-member (symbol-plist type) prop)
      (get type prop)
    (let* ((legacy (alist-get type flymake-diagnostic-types-alist))
           (category (or (get type 'flymake-category) (alist-get 'flymake-category legacy))))
      (or (alist-get prop legacy) (and (symbolp category) (get category prop)) default))))

(defun romacs-problems--severity (type)
  "Get the severity for diagnostic TYPE."
  (romacs-problems--type-property type 'severity
                                 (warning-numeric-level :error)))

(defun romacs-problems--level (type)
  "The `romacs-problem-level' of diagnostic TYPE."
  (let ((severity (romacs-problems--severity type)))
    (cond ((>= severity (romacs-problems--severity :error)) 'error)
          ((>= severity (romacs-problems--severity :warning)) 'warning)
          (t 'note))))

(cl-defstruct romacs-problems--item
  "A PROBLEM found from the buffer HOME, with its MARK or nil.
PLACE is the buffer the mark is or was in, LOOKS the properties it was
given.  GONE is whether HOME's source is saying anew what it finds, and
has not said this yet."
  problem home mark place looks gone)

(cl-defstruct romacs-problems--store
  "What BUFFER's sources found and what it shows.
RUNS maps registered checkers to their current runs, even before a reply.
FOUND maps each source to its items, here and elsewhere.  SHOWN is
whether the buffer marks problems.  AWAY is whether any found was ever in
another file.  COUNTS caches `romacs-problems-counts'."
  buffer shown away counts (runs (make-hash-table :test #'eq)) (found (make-hash-table :test #'eq)))

(defvar-local romacs-problems--store nil
  "This buffer's `romacs-problems--store', or nil before the first.
An indirect clone starts with its base's, which is not its own.")

(defvar romacs-problems-changed-hook nil
  "Functions run in a buffer after its marks changed.")

(defun romacs-problems--own ()
  "This buffer's own store, or nil."
  (and romacs-problems--store
       (eq (current-buffer) (romacs-problems--store-buffer romacs-problems--store))
       romacs-problems--store))

(defun romacs-problems--here ()
  "This buffer's own store, made when it has none.
A clone's copies of its base's marks go, whose problems are the base's."
  (or (romacs-problems--own)
      (progn
        (when romacs-problems--store
          (save-restriction
            (widen)
            (dolist (mark (overlays-in (point-min) (point-max)))
              (when (or (overlay-get mark 'flymake-diagnostic) (overlay-get mark 'flymake--eol-overlay))
                (delete-overlay mark)))))
        (add-hook 'kill-buffer-hook #'romacs-problems--withdraw 90 t)
        (setq romacs-problems--store (make-romacs-problems--store :buffer (current-buffer))))))

;;;; Reading

(defun romacs-problems (&optional beg end)
  "The problems marked in this buffer, whatever its narrowing.
With BEG and END those between them, with BEG alone those at it."
  (save-restriction
    (widen)
    (cl-loop for mark in (cond (end (overlays-in beg end))
                               (beg (overlays-at beg))
                               (t (overlays-in (point-min) (point-max))))
             when (overlay-get mark 'flymake-diagnostic) collect it)))

(defun romacs-problems-counts ()
  "How many errors, warnings and notes are marked in this buffer, a list."
  (let ((store (romacs-problems--own)))
    (cond ((null romacs-problems--store) (list 0 0 0))
          ((and store (romacs-problems--store-counts store)))
          (t (let ((counts (romacs-problems--count (romacs-problems))))
               (when store (setf (romacs-problems--store-counts store) counts))
               counts)))))

(defun romacs-problems--count (problems)
  "How many of PROBLEMS are errors, warnings and notes, a list."
  (let ((errors 0) (warnings 0) (notes 0))
    (dolist (problem problems (list errors warnings notes))
      (pcase (romacs-problem-level problem)
        ('error (cl-incf errors))
        ('warning (cl-incf warnings))
        (_ (cl-incf notes))))))

(defun romacs-problems-found (source)
  "The problems SOURCE found from this buffer, here and in other files."
  (when-let* ((store (romacs-problems--own)))
    (mapcar #'romacs-problems--item-problem (gethash source (romacs-problems--store-found store)))))

(defun romacs-problems-sources ()
  "The sources that found problems from this buffer."
  (when-let* ((store (romacs-problems--own)))
    (hash-table-keys (romacs-problems--store-found store))))

(defun romacs-problems-elsewhere ()
  "What this buffer's sources found in other files, (FILE . PROBLEMS) each."
  (let ((files (make-hash-table :test #'equal)) found)
    (dolist (source (romacs-problems-sources))
      (dolist (problem (romacs-problems-found source))
        (when-let* ((file (romacs-problem-locus problem)) ((stringp file)))
          (push problem (gethash file files)))))
    (maphash (lambda (file problems) (push (cons file (nreverse problems)) found)) files)
    (nreverse found)))

(defun romacs-problems-region (buffer line &optional col)
  "BUFFER's region (BEG . END) of LINE, or of what is at its column COL.
Both count from one; a LINE past the last is the last."
  (with-current-buffer buffer
    (save-excursion
      (save-match-data
        (goto-char (point-min))
        (forward-line (1- (min (max line 1) (line-number-at-pos (point-max) 'absolute))))
        (or (and col (cl-plusp col) (romacs-problems--thing-region (1- col)))
            (romacs-problems--line-region))))))

(defun romacs-problems--thing-region (columns)
  "The region of the expression or symbol COLUMNS after point, or nil."
  (forward-char columns)
  (let* ((beg (point))
         (end (or (ignore-errors (end-of-thing 'sexp)) (ignore-errors (end-of-thing 'symbol)))))
    (cond ((and end (/= end beg)) (cons beg end))
          ((< (goto-char (1+ beg)) (point-max)) (cons beg (point))))))

(defun romacs-problems--line-region ()
  "The region of the text on point's line, or of the line before at the end."
  (back-to-indentation)
  (let ((beg (if (eobp) (line-beginning-position 0) (point))))
    (goto-char beg)
    (end-of-line)
    (skip-chars-backward " \t\f\n" beg)
    (cons beg (if (eq (point) beg) (line-beginning-position 2) (point)))))

;;;; Marking

(defvar romacs-problems--touched nil
  "The buffers whose marks changed since `romacs-problems--batch' began.")

(defmacro romacs-problems--batch (&rest body)
  "Run BODY, which changes marks, whole: a quit waits for its end.
Then tell the readers of each buffer it touched.  Return those buffers."
  (declare (indent 0) (debug t))
  `(romacs-problems--tell
    (let ((romacs-problems--touched nil) (inhibit-quit t)) ,@body romacs-problems--touched)))

(defun romacs-problems--tell (buffers)
  "Tell the readers that BUFFERS' marks changed; return BUFFERS.
One that fails keeps neither the others nor a checker from going on."
  (dolist (buffer buffers buffers)
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (setf (romacs-problems--store-counts (romacs-problems--here)) nil)
        (run-hook-wrapped 'romacs-problems-changed-hook
                          (lambda (reader)
                            (with-demoted-errors "A reader of problems failed: %S" (funcall reader))
                            nil))))))

(defun romacs-problems--mark (item)
  "Mark ITEM's problem in this buffer."
  (let* ((problem (romacs-problems--item-problem item))
         (mark (make-overlay (romacs-problem-beg problem) (romacs-problem-end problem))))
    (pcase-dolist (`(,property . ,value) (romacs-problem-properties problem))
      (overlay-put mark property value))
    (overlay-put mark 'evaporate t)
    (overlay-put mark 'romacs-problems--item item)
    (overlay-put mark 'flymake-diagnostic problem)
    (setf (romacs-problem-overlay problem) mark
          (romacs-problems--item-mark item) mark
          (romacs-problems--item-place item) (current-buffer)
          (romacs-problems--item-looks item) (romacs-problem-properties problem))
    (cl-pushnew (current-buffer) romacs-problems--touched)))

(defun romacs-problems--unmark (item)
  "Remove ITEM's mark, if it has one, even if the text took it along."
  (when-let* ((mark (romacs-problems--item-mark item)) (problem (romacs-problems--item-problem item)))
    (cl-pushnew (romacs-problems--item-place item) romacs-problems--touched)
    (delete-overlay mark)
    (setf (romacs-problems--item-mark item) nil)
    ;; Its source may have said it again, and then it has another's.
    (when (eq mark (romacs-problem-overlay problem)) (setf (romacs-problem-overlay problem) nil))))

(defun romacs-problems--key (problem beg end)
  "What makes PROBLEM, marked from BEG to END, the same as another."
  (list beg end (romacs-problem-message problem) (romacs-problem-level problem)
        (romacs-problem-code problem) (romacs-problem-origin problem)))

(defun romacs-problems--marked (problems source)
  "The items of SOURCE's marked where PROBLEMS are in this buffer, by key."
  (let ((items (make-hash-table :test #'equal)))
    (dolist (mark (and problems
                       (overlays-in (cl-loop for problem in problems minimize (romacs-problem-beg problem))
                                    (cl-loop for problem in problems maximize (romacs-problem-end problem))))
                  items)
      (when-let* ((item (overlay-get mark 'romacs-problems--item))
                  ((eq mark (romacs-problems--item-mark item)))
                  (problem (romacs-problems--item-problem item))
                  ((eq source (romacs-problem-source problem))))
        (puthash (romacs-problems--key problem (overlay-start mark) (overlay-end mark)) item items)))))

;;;; Publishing

(defvar romacs-problems-prepare-functions nil
  "Functions given the incoming problems to set their levels and mark properties.")

(defvar romacs-problems-reported-functions nil
  "Functions called after a report, with the buffers whose marks changed.
A report can change listings even when no mark changed.")

(defun romacs-problems--targets (problems)
  "Look up each file in PROBLEMS once, including unsuccessful lookups.
Another file may have opened or closed during a slow lookup.  Check
the exact names again before resolving positions."
  (let ((files (make-hash-table :test #'equal)))
    (dolist (problem problems)
      (let ((file (romacs-problem-locus problem)))
        (when (and (stringp file) (eq (gethash file files 'unknown) 'unknown))
          (puthash file (find-buffer-visiting file) files))))
    (maphash (lambda (file buffer)
               (unless (buffer-live-p buffer)
                 (puthash file (get-file-buffer file) files)))
             files)
    files))

(defun romacs-problems--shown-p (buffer)
  "Whether BUFFER marks problems."
  (when-let* ((store (and (buffer-live-p buffer) (buffer-local-value 'romacs-problems--store buffer))))
    (and (eq buffer (romacs-problems--store-buffer store)) (romacs-problems--store-shown store))))

(defun romacs-problems--place (place)
  "This buffer's region at PLACE, (LINE . COLUMN).
That of its line if it has no such column."
  (or (ignore-errors (romacs-problems-region (current-buffer) (car place) (cdr place)))
      (romacs-problems-region (current-buffer) (car place))))

(defun romacs-problems--resolve (problem)
  "Put PROBLEM's ends in this buffer's positions, from those given."
  (pcase-let ((`(,beg . ,end) (romacs-problem-given problem)))
    (when (consp beg)
      (let ((region (romacs-problems--place beg)))
        (setq beg (car region)
              end (cond ((consp end) (car (romacs-problems--place end)))
                        (end)
                        (t (cdr region))))))
    (setf (romacs-problem-beg problem) (max (point-min) (min beg end (point-max)))
          (romacs-problem-end problem) (max (point-min) (min (max beg end) (point-max))))))

(defun romacs-problems--by-buffer (problems source)
  "PROBLEMS, now SOURCE's, by the buffer each is in, (BUFFER . PROBLEMS).
Nil is the buffer of those in none.  One in another buffer names its file
from then on, which outlives it."
  (let ((buffers (romacs-problems--targets problems)) groups)
    (dolist (problem problems)
      (let* ((locus (romacs-problem-locus problem))
             (buffer (if (bufferp locus) (and (buffer-live-p locus) locus) (gethash locus buffers))))
        (setf (romacs-problem-source problem) source
              (romacs-problem-given problem)
              (or (romacs-problem-given problem) (cons (romacs-problem-beg problem) (romacs-problem-end problem)))
              (romacs-problem-locus problem)
              (cond ((or (null buffer) (eq buffer (current-buffer))) (or buffer locus))
                    ((buffer-file-name buffer))
                    (t buffer)))
        (push problem (alist-get buffer groups))))
    (dolist (group groups groups)
      (setcdr group (nreverse (cdr group)))
      (when (romacs-problems--shown-p (car group))
        (with-current-buffer (car group)
          (save-restriction (widen) (mapc #'romacs-problems--resolve (cdr group))))))))

(defun romacs-problems--renew (item problem)
  "Make ITEM's problem PROBLEM, which says the same.
Its mark is another if it looks otherwise, and is not touched if PROBLEM
has nothing new at all: then ITEM keeps the one it had."
  (let ((before (romacs-problems--item-problem item)) (looks (romacs-problems--item-looks item)))
    (if (not (equal-including-properties (romacs-problem-properties problem) looks))
        (progn (romacs-problems--unmark item)
               (setf (romacs-problems--item-problem item) problem)
               (romacs-problems--mark item))
      (setf (romacs-problem-beg before) (romacs-problem-beg problem)
            (romacs-problem-end before) (romacs-problem-end problem)
            (romacs-problem-given before) (romacs-problem-given problem)
            (romacs-problem-overlay problem) (romacs-problems--item-mark item)
            ;; One object, which the comparison below need not look into.
            (romacs-problem-properties problem) looks
            (romacs-problem-properties before) looks)
      (unless (equal-including-properties problem before)
        (setf (romacs-problems--item-problem item) problem)
        (overlay-put (romacs-problems--item-mark item) 'flymake-diagnostic problem)))))

(defun romacs-problems--settle (problem home marked)
  "The item of PROBLEM, found from HOME, marked in this buffer.
MARKED has its source's items there by key.  Nil if HOME said it before."
  (let* ((beg (romacs-problem-beg problem)) (end (romacs-problem-end problem))
         (key (romacs-problems--key problem beg end))
         (twin (gethash key marked)))
    (if (and twin (eq home (romacs-problems--item-home twin)))
        (progn (romacs-problems--renew twin problem)
               (when (romacs-problems--item-gone twin)
                 (setf (romacs-problems--item-gone twin) nil)
                 twin))
      (let ((item (make-romacs-problems--item :problem problem :home home)))
        ;; What is found in a buffer is marked before what others find there.
        (when (and twin (eq home (current-buffer)))
          (romacs-problems--unmark twin)
          (setq twin nil))
        (unless (or twin (= beg end))
          (romacs-problems--mark item)
          (puthash key item marked))
        item))))

(defun romacs-problems--settle-all (problems buffer source home)
  "The items of PROBLEMS, SOURCE's from HOME, marked in BUFFER if it marks any."
  (if (not (romacs-problems--shown-p buffer))
      (mapcar (lambda (problem) (make-romacs-problems--item :problem problem :home home)) problems)
    (with-current-buffer buffer
      (save-restriction
        (widen)
        (let ((marked (romacs-problems--marked problems source)))
          (cl-loop for problem in problems
                   for item = (romacs-problems--settle problem home marked)
                   when item collect item))))))

(defun romacs-problems-report (source problems current-p &optional accept)
  "Prepare and replace SOURCE's PROBLEMS from this buffer if still current.
Call CURRENT-P with no arguments before preparing and after grouping by
buffer, which can wait.  Return nil for a stale report, t after running
`romacs-problems-reported-functions' for an accepted one, even if empty.
By default replace all of SOURCE's findings.  A checker can supply ACCEPT,
called without arguments just before replacement to return KEEP as in
`romacs-problems-publish'.  Neither callback may wait."
  (let ((home (current-buffer)))
    (when (funcall current-p)
      (run-hook-with-args 'romacs-problems-prepare-functions problems)
      (let ((groups (romacs-problems--by-buffer problems source)))
        (when (and (buffer-live-p home) (eq home (current-buffer)) (funcall current-p))
          (let ((keep (and accept (funcall accept))))
            (run-hook-with-args 'romacs-problems-reported-functions
                                (romacs-problems--replace source groups keep)))
          t)))))

(defun romacs-problems-publish (source problems &optional keep)
  "Store SOURCE's prepared PROBLEMS from this buffer without report hooks.
They replace all it found before.  KEEP says what stays: all if t, and if
a function those it is non-nil for, given a problem and its mark or nil.
A problem said before stays the same one unless something in it is new.
Return the buffers whose marks changed.
For diagnostics from a running checker use `romacs-problems-report'."
  (let ((home (current-buffer))
        (groups (romacs-problems--by-buffer problems source)))
    (when (and (buffer-live-p home) (eq home (current-buffer)))
      (romacs-problems--replace source groups keep))))

(defun romacs-problems--replace (source groups keep)
  "Apply SOURCE's GROUPS using KEEP as in `romacs-problems-publish'."
  (let* ((store (romacs-problems--here))
         (found (romacs-problems--store-found store))
         (before (gethash source found))
         (stays-p (lambda (item)
                    (and keep (funcall keep (romacs-problems--item-problem item) (romacs-problems--item-mark item)))))
         (gone (unless (eq keep t) (cl-remove-if stays-p before))))
    (when (cl-loop for group in groups thereis (not (eq (car group) (current-buffer))))
      (setf (romacs-problems--store-away store) t))
    (romacs-problems--batch
      (dolist (item gone) (setf (romacs-problems--item-gone item) t))
      (let* ((kept (if gone (cl-remove-if #'romacs-problems--item-gone before) before))
             (new (cl-loop for (buffer . those) in groups
                           nconc (romacs-problems--settle-all those buffer source (current-buffer))))
             (items (nconc new kept)))
        (dolist (item gone) (when (romacs-problems--item-gone item) (romacs-problems--unmark item)))
        (if items (puthash source items found) (remhash source found))))))

(defun romacs-problems--forget (store sources)
  "Remove SOURCES' findings from STORE together, including foreign marks."
  (let ((found (romacs-problems--store-found store)))
    (romacs-problems--batch
      (dolist (source sources)
        (mapc #'romacs-problems--unmark (gethash source found))
        (remhash source found)))))

;;;; A buffer's marks as a whole

(defun romacs-problems--mark-waiting (source items gone-too)
  "Mark those of SOURCE's ITEMS that are in this buffer's file without a mark.
With GONE-TOO also those whose mark went with the text it was on."
  (when-let* ((waiting (cl-loop for item in items
                                for mark = (romacs-problems--item-mark item)
                                when (and (equal buffer-file-name
                                                 (romacs-problem-locus (romacs-problems--item-problem item)))
                                          (or (null mark) (and gone-too (null (overlay-buffer mark)))))
                                collect item))
              (problems (mapcar #'romacs-problems--item-problem waiting)))
    (save-restriction
      (widen)
      (mapc #'romacs-problems--resolve problems)
      (let ((marked (romacs-problems--marked problems source)))
        (cl-loop for item in waiting
                 for problem in problems
                 for beg = (romacs-problem-beg problem)
                 for end = (romacs-problem-end problem)
                 for key = (romacs-problems--key problem beg end)
                 unless (or (= beg end) (gethash key marked))
                 do (romacs-problems--mark item) (puthash key item marked))))))

(defun romacs-problems-show ()
  "Mark problems in this buffer from now on, and those others found in it.
Again it marks those of other buffers that lost to one since cleared."
  (let* ((here (current-buffer)) (store (romacs-problems--here)) (first (not (romacs-problems--store-shown store))))
    (setf (romacs-problems--store-shown store) t)
    (when buffer-file-name
      (romacs-problems--batch
        (dolist (buffer (buffer-list))
          (when-let* (((not (eq buffer here)))
                      ((romacs-problems--shown-p buffer))
                      (from (buffer-local-value 'romacs-problems--store buffer))
                      ((romacs-problems--store-away from)))
            (maphash (lambda (source items) (romacs-problems--mark-waiting source items first))
                     (romacs-problems--store-found from))))))))

(defun romacs-problems--withdraw ()
  "Withdraw a dying home's findings unless mode teardown already did."
  (when (romacs-problems-sources)
    (run-hook-with-args 'romacs-problems-reported-functions (romacs-problems-hide))))

(defun romacs-problems-hide ()
  "Forget what this buffer's sources found, and mark nothing in it."
  (let* ((store (romacs-problems--here)) (found (romacs-problems--store-found store)))
    (setf (romacs-problems--store-runs store) (make-hash-table :test #'eq))
    (romacs-problems--batch
      (maphash (lambda (_source items) (mapc #'romacs-problems--unmark items)) found)
      (clrhash found)
      (save-restriction
        (widen)
        (dolist (mark (overlays-in (point-min) (point-max)))
          (when-let* ((item (overlay-get mark 'romacs-problems--item))) (romacs-problems--unmark item))))
      (setf (romacs-problems--store-shown store) nil))))

(provide 'romacs-problems)
;;; romacs-problems.el ends here
