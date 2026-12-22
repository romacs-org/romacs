;;; romacs-problems.el --- What is wrong in a buffer, and where  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The one owner of the problems checkers find.  A checker, a SOURCE, only
;; gives lists: `romacs-problems-publish' says what it now finds from a
;; buffer, there or in other files, and this file marks it.
;;
;; A list is compared with the marks shown.  A problem that is still there
;; keeps its mark, so publishing costs what changed, nothing blinks, and
;; `romacs-problems-changed-hook' runs only when a reader has news.
;;
;; A mark is an overlay, which moves with the text.  It has its problem as
;; its `flymake-diagnostic' property, the name packages read.  How a mark
;; looks is its source's to say (`romacs-problem-properties').
;;
;; Flymake (flymake.el) is a protocol over this: its backends are sources
;; and its diagnostics are problems.

;;; Code:

(require 'cl-lib)
(require 'thingatpt)

(cl-defstruct romacs-problem
  "Something wrong from BEG to END of LOCUS, a buffer or a file's name.
In a file either end may be (LINE . COLUMN); GIVEN keeps both ends as
the source gave them, (BEG . END), and BEG and END become those of the
mark.  LEVEL is `error', `warning' or `note'.  SOURCE found it and names
it by ORIGIN and CODE, strings or nil, with a MESSAGE and DATA of its own.
PROPERTIES is an alist of its mark's overlay properties.  OVERLAY is the
mark, or nil when it has none."
  locus beg end given level origin code message data source properties overlay)

(cl-defstruct romacs-problems--store
  "What BUFFER's sources found and what it shows.
FOUND maps each source to its problems, here and elsewhere.  SHOWN is
whether the buffer marks problems.  COUNTS caches `romacs-problems-counts'."
  buffer shown counts (found (make-hash-table :test #'eq)))

(defvar-local romacs-problems--store nil
  "This buffer's `romacs-problems--store', or nil before the first.
An indirect clone starts with its base's, which is not its own.")

(defvar romacs-problems-changed-hook nil
  "Functions run in a buffer after its marks changed.")

(defun romacs-problems--here ()
  "This buffer's store, made when it has none of its own.
A clone's copies of its base's marks go, whose problems are the base's."
  (if (and romacs-problems--store
           (eq (current-buffer) (romacs-problems--store-buffer romacs-problems--store)))
      romacs-problems--store
    (when romacs-problems--store
      (save-restriction
        (widen)
        (dolist (mark (overlays-in (point-min) (point-max)))
          (when (overlay-get mark 'flymake-diagnostic) (delete-overlay mark)))))
    (setq romacs-problems--store (make-romacs-problems--store :buffer (current-buffer)))))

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
  (let ((store (romacs-problems--here)))
    (or (romacs-problems--store-counts store)
        (let ((errors 0) (warnings 0) (notes 0))
          (dolist (problem (romacs-problems))
            (pcase (romacs-problem-level problem)
              ('error (cl-incf errors))
              ('warning (cl-incf warnings))
              (_ (cl-incf notes))))
          (setf (romacs-problems--store-counts store) (list errors warnings notes))))))

(defun romacs-problems-found (source)
  "The problems SOURCE found from this buffer, here and in other files."
  (gethash source (romacs-problems--store-found (romacs-problems--here))))

(defun romacs-problems-sources ()
  "The sources that found problems from this buffer."
  (hash-table-keys (romacs-problems--store-found (romacs-problems--here))))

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

(defun romacs-problems--resolve (problem)
  "Put PROBLEM's ends in this buffer's positions, from those given."
  (unless (romacs-problem-given problem)
    (setf (romacs-problem-given problem) (cons (romacs-problem-beg problem) (romacs-problem-end problem))))
  (pcase-let ((`(,beg . ,end) (romacs-problem-given problem)))
    (when (consp beg)
      (let ((region (romacs-problems-region (current-buffer) (car beg) (cdr beg))))
        (setq beg (car region)
              end (cond ((consp end) (car (romacs-problems-region (current-buffer) (car end) (cdr end))))
                        (end)
                        (t (cdr region))))))
    (let ((beg (max (point-min) (min beg end (point-max))))
          (end (max (point-min) (min (max beg end) (point-max)))))
      (setf (romacs-problem-beg problem) beg (romacs-problem-end problem) end))))

(defun romacs-problems--key (problem beg end)
  "What makes PROBLEM, marked from BEG to END, the same as another.
Its looks do too, which are compared apart: they are the same for most."
  (list beg end (romacs-problem-message problem) (romacs-problem-level problem)
        (romacs-problem-code problem) (romacs-problem-origin problem)))

(defun romacs-problems--marks (source)
  "This buffer's marks of SOURCE's problems, whoever published them, by key."
  (let ((marks (make-hash-table :test #'equal)))
    (dolist (mark (overlays-in (point-min) (point-max)) marks)
      (let ((problem (overlay-get mark 'flymake-diagnostic)))
        (when (and problem (eq (romacs-problem-source problem) source))
          (puthash (romacs-problems--key problem (overlay-start mark) (overlay-end mark)) mark marks))))))

(defun romacs-problems--make-mark (problem)
  "Mark PROBLEM in this buffer."
  (let ((mark (make-overlay (romacs-problem-beg problem) (romacs-problem-end problem))))
    (pcase-dolist (`(,property . ,value) (romacs-problem-properties problem))
      (overlay-put mark property value))
    (overlay-put mark 'evaporate t)
    mark))

(defun romacs-problems--give (mark problem)
  "Make MARK that of PROBLEM instead of the one it had."
  (when-let* ((before (overlay-get mark 'flymake-diagnostic)))
    (setf (romacs-problem-overlay before) nil))
  (setf (romacs-problem-overlay problem) mark)
  (overlay-put mark 'flymake-diagnostic problem))

(defun romacs-problems--mark (problems source yields)
  "Mark PROBLEMS, SOURCE's, in this buffer; return whether any mark is new.
One already marked takes that mark if YIELDS says so of the problem that
has it, and else goes without, so that nothing is marked twice."
  (let (new)
    (save-restriction
      (widen)
      (mapc #'romacs-problems--resolve problems)
      (let ((marks (romacs-problems--marks source)))
        (dolist (problem problems new)
          (let* ((beg (romacs-problem-beg problem)) (end (romacs-problem-end problem))
                 (key (romacs-problems--key problem beg end))
                 (mark (gethash key marks)))
            (cond ((= beg end))
                  ((not (and mark (equal (romacs-problem-properties problem)
                                         (romacs-problem-properties (overlay-get mark 'flymake-diagnostic)))))
                   (setq new t mark (romacs-problems--make-mark problem))
                   (puthash key mark marks)
                   (romacs-problems--give mark problem))
                  ((funcall yields (overlay-get mark 'flymake-diagnostic))
                   (romacs-problems--give mark problem)))))))))

(defun romacs-problems--unmark (problem)
  "Remove PROBLEM's mark; return the buffer it was in, or nil if it had none."
  (when-let* ((mark (romacs-problem-overlay problem)))
    (let ((buffer (or (overlay-buffer mark) (romacs-problems--buffer (romacs-problem-locus problem)))))
      (delete-overlay mark)
      (setf (romacs-problem-overlay problem) nil)
      buffer)))

(defun romacs-problems--changed (buffers)
  "Tell the readers that BUFFERS' marks changed."
  (dolist (buffer (delete-dups (delq nil buffers)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (setf (romacs-problems--store-counts (romacs-problems--here)) nil)
        (run-hooks 'romacs-problems-changed-hook)))))

;;;; Publishing

(defun romacs-problems--buffer (locus)
  "The live buffer LOCUS, a buffer or a file's name, is or is visited in."
  (if (bufferp locus) (and (buffer-live-p locus) locus)
    (find-buffer-visiting locus)))

(defun romacs-problems--by-buffer (problems)
  "PROBLEMS by the buffer each is in, (BUFFER . PROBLEMS), nil for none.
One in another buffer names its file from then on, which outlives it."
  (let ((buffers (make-hash-table :test #'equal)) groups)
    (dolist (problem problems groups)
      (let* ((locus (romacs-problem-locus problem))
             (buffer (with-memoization (gethash locus buffers) (romacs-problems--buffer locus))))
        (setf (romacs-problem-locus problem)
              (cond ((or (null buffer) (eq buffer (current-buffer))) (or buffer locus))
                    ((buffer-file-name buffer))
                    (t buffer)))
        (push problem (alist-get buffer groups))))))

(defun romacs-problems--shown-p (buffer)
  "Whether BUFFER marks problems."
  (when-let* ((store (and buffer (buffer-local-value 'romacs-problems--store buffer))))
    (and (eq buffer (romacs-problems--store-buffer store)) (romacs-problems--store-shown store))))

(defun romacs-problems-publish (source problems &optional keep)
  "Say that PROBLEMS are what SOURCE now finds from this buffer.
They replace all it found before, but for those KEEP, a function, is
non-nil for.  Return whether any mark changed."
  (let* ((here (current-buffer))
         (found (romacs-problems--store-found (romacs-problems--here)))
         (gone (make-hash-table :test #'eq))
         (kept (cl-loop for problem in (gethash source found)
                        if (and keep (funcall keep problem)) collect problem
                        else do (puthash problem t gone)))
         changed)
    (dolist (problem problems) (setf (romacs-problem-source problem) source))
    (pcase-dolist (`(,buffer . ,those) (romacs-problems--by-buffer problems))
      (when (romacs-problems--shown-p buffer)
        (with-current-buffer buffer
          (when (romacs-problems--mark
                 those source
                 ;; What is found in a buffer is marked before what others find there.
                 (lambda (problem)
                   (or (gethash problem gone)
                       (and (eq buffer here) (not (eq (romacs-problem-locus problem) here))))))
            (push buffer changed)))))
    (maphash (lambda (problem _) (push (romacs-problems--unmark problem) changed)) gone)
    (if (or problems kept) (puthash source (nconc problems kept) found) (remhash source found))
    (romacs-problems--changed changed)
    (and (delq nil changed) t)))

;;;; A buffer's marks as a whole

(defun romacs-problems-show ()
  "Mark problems in this buffer from now on, and those known already."
  (setf (romacs-problems--store-shown (romacs-problems--here)) t)
  (when-let* ((file buffer-file-name) (here (current-buffer)))
    (dolist (buffer (buffer-list))
      (when (and (not (eq buffer here)) (romacs-problems--shown-p buffer))
        (dolist (source (with-current-buffer buffer (romacs-problems-sources)))
          (when (romacs-problems--mark
                 (cl-remove-if-not (lambda (problem)
                                     (and (null (romacs-problem-overlay problem))
                                          (equal file (romacs-problem-locus problem))))
                                   (with-current-buffer buffer (romacs-problems-found source)))
                 source #'ignore)
            (romacs-problems--changed (list here))))))))

(defun romacs-problems-hide ()
  "Forget what this buffer's sources found, and mark nothing in it."
  (dolist (source (romacs-problems-sources)) (romacs-problems-publish source nil))
  (let ((others (romacs-problems)))
    (mapc #'romacs-problems--unmark others)
    (setf (romacs-problems--store-shown (romacs-problems--here)) nil)
    (when others (romacs-problems--changed (list (current-buffer))))))

(provide 'romacs-problems)
;;; romacs-problems.el ends here
