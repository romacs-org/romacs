;;; insdel.el --- Buffer change hooks and marker handling  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Evaluated with the prelude, or by prims/insdel.rs the first time a change
;; needs it.  The changes themselves are native (insdel.c), and so is the
;; protocol around them (prims/change.rs), which calls here only for the
;; file lock, a watched `inhibit-modification-hooks' binding and the
;; deferred-change queue.  A change that Lisp makes calls that protocol by
;; `romacs--prepare-change' and `romacs--signal-change'; and cmds.c's
;; self-insertion calls Lisp per character.

;;; Code:

(progn

(defun romacs--unvisited (function &rest args)
  "Apply FUNCTION to ARGS with `buffer-file-name' bound to nil: fileio.c's
binding around a visiting REPLACE's deletion and insertion, so the change
neither locks the file nor asks about a supersession threat; it makes the
buffer more like the file, not less."
  (let ((buffer-file-name nil))
    (apply function args)))

(defun romacs--change-lock ()
  "Lock the current buffer's visited file before a change, as
prepare_to_modify_buffer_1 does on its first change.  An indirect
buffer's edit locks its base's file (insdel.c:2160).  So does any edit
of a modified buffer whose base has a local `warm-restart-lock-pending'
\(lisp/session/restart/warm-restart.el), until a lock-file returns:
a refusal refuses this edit and the next one asks again."
  (let ((base (or (buffer-base-buffer) (current-buffer))))
    (if (and (or (not (buffer-modified-p)) (local-variable-p 'warm-restart-lock-pending base))
             (buffer-local-value 'buffer-file-truename base)
             (buffer-local-value 'buffer-file-name base))
        (progn
          (lock-file (buffer-local-value 'buffer-file-truename base))
          (if (local-variable-p 'warm-restart-lock-pending base)
              (with-current-buffer base (kill-local-variable 'warm-restart-lock-pending)))))))

(defun romacs--bound-change (function &rest args)
  "Apply FUNCTION, a native change entry, to ARGS with
`inhibit-modification-hooks' bound to t by a `let' its watchers hear."
  (let ((inhibit-modification-hooks t))
    (apply function args)))

(defun romacs--print-insert (stream text insert)
  "Insert TEXT printed to STREAM, a buffer or marker, as print_finish does.
INSERT, the `romacs--insert-printed' subr, prepares, inserts and signals
a nonempty TEXT from point less its length; an empty one still signals
its after-change at point.  Output to a marker inserts at it with point
there, then moves the marker past the text and point back, past the
text if it was at or after the marker."
  (save-current-buffer
    (set-buffer (if (markerp stream) (marker-buffer stream) stream))
    (let ((old (point))
          (start (if (markerp stream) (marker-position stream))))
      (if start (goto-char start))
      (if (equal text "")
          (romacs--signal-change (point) (point) 0)
        (funcall insert text))
      (when start
        (set-marker stream (point))
        (goto-char (if (>= old start) (+ old (- (point) start)) old))))))

(defvar romacs--visit-decides-coding nil
  "Whether `set-auto-coding-function' is called to visit a file, which
settles text or bytes strictly, not for another read or a save.")

(defvar romacs--replaced-at nil
  "While a file name handler runs for `insert-file-contents', (BUFFER . FROM).
BUFFER is the one to read into, and FROM is where a REPLACE by
`romacs--insert-file-bytes' put its text there, or nil.")

(defvar romacs--combined-changes nil
  "insdel.c combine_after_change_list: the deferred changes, newest first,
each (UNCHANGED-AT-BEGINNING UNCHANGED-AT-END GROWTH) in characters.")

(defvar romacs--combined-changes-buffer nil
  "insdel.c combine_after_change_buffer: the buffer of the deferred changes.")

(defun romacs--decompressed (beg end text result)
  "decompress.c's edit of BEG..END by `zlib-decompress-region': TEXT in
place of the region, or the region kept when TEXT is nil, one change for
the hooks (`romacs--decompress-prepare', `romacs--decompress-change').
Point returns where the before hooks left it, clipped to the end, however
the after hooks exit.  The value is RESULT."
  (let* ((overlays (romacs--decompress-prepare beg end))
         (opoint (point)))
    (unwind-protect (romacs--decompress-change beg end text overlays)
      (goto-char (min opoint (point-max))))
    result))

(defun romacs--defer-after-change (beg end length)
  "Record the current buffer's change of BEG..END, which replaced LENGTH
characters, as signal_after_change does.  The changes deferred in another
buffer run then: this one is queued first, so that it is still heard when
one of their hooks exits non-locally."
  (let* ((changes romacs--combined-changes)
         (buffer romacs--combined-changes-buffer)
         (same (eq (current-buffer) buffer)))
    (setq romacs--combined-changes
          (cons (list (1- beg) (- (1+ (buffer-size)) end) (- end beg length))
                (if same changes)))
    (setq romacs--combined-changes-buffer (current-buffer))
    (unless same (romacs--run-combined-changes changes buffer))))

(defun romacs--combine-after-change-execute ()
  "Fcombine_after_change_execute: run the deferred changes' hooks, and
forget the changes."
  (let ((changes romacs--combined-changes))
    (setq romacs--combined-changes nil)
    (romacs--run-combined-changes changes romacs--combined-changes-buffer)))

(defun romacs--run-combined-changes (changes buffer)
  "Run the after-change hooks once over the combined region of CHANGES,
deferred in BUFFER.  They run whatever is queued now: neither deferred
again nor after it."
  (when (and changes (buffer-live-p buffer))
    (save-current-buffer
      (set-buffer buffer)
      (let* ((z (1+ (buffer-size))) (beg (1- z)) (end beg) (growth 0))
        (while changes
          (let ((change (car changes)))
            (setq growth (+ growth (nth 2 change)))
            (setq beg (min beg (nth 0 change)))
            (setq end (min end (nth 1 change))))
          (setq changes (cdr changes)))
        (unless inhibit-modification-hooks
          (let ((start (1+ beg)) (stop (- z end)))
            (romacs--signal-after-change start stop (- stop start growth)
                                         nil nil nil nil))))))
  nil)

(declare-function romacs--insertion-character "prims/insdel.rs" (character))
(declare-function romacs--check-replacement "prims/insdel.rs" (source))
(declare-function romacs-selection-replace "simple" (claim))
(declare-function romacs-take-selection "simple" (taker))

(defun romacs--self-insert (n c &optional typed)
  "The rest of cmds.c `self-insert-command' once N and C are checked:
Translate C by `translation-table-for-input' and validate it, then delete
the selection that the command is to replace, if any, before undo
amalgamation, and insert N copies.  TYPED says that C is the event, which is
text, not an integer that may name a byte.  What replaces a selection
overwrites nothing more, and expands no abbrev before it, whose text could be
refused.  A non-character calls `ding'."
  (let* ((translated (if (and (characterp c) (char-table-p translation-table-for-input))
                         (aref translation-table-for-input c)))
         (character (if (characterp translated) translated c))
         (selection (if (fboundp 'romacs-take-selection)
                        (romacs-take-selection 'self-insert-command))))
    (when (characterp character)
      (if (> n 0)
          (if typed (romacs--check-replacement (string character))
            (romacs--insertion-character character)))
      (if selection (romacs-selection-replace selection)))
    (if (and (< n 2) (fboundp 'undo-auto-amalgamate)) (undo-auto-amalgamate))
    (if (not (characterp character))
        (ding)
      (if (eq (if selection
                  (let ((overwrite-mode nil) (abbrev-mode nil))
                    (romacs--internal-self-insert character n))
                (romacs--internal-self-insert character n))
              2)
          (setq undo-auto--this-command-amalgamating nil))))
  nil)

(defun romacs--overwrite-extent (c n)
  "What cmds.c internal_self_insert overwrites with N copies of C at point,
which is before the accessible end: (CHARS . SPACES), the characters
after point it replaces and the spaces it appends to keep the rest of the
line in its columns, or nil to insert.  Binary `overwrite-mode' replaces
N characters.  Textual replaces the characters up to N times C's width
past the current column, and inserts a newline, before a newline, a
character of no width, and before a tab C does not fill.  A wide
character it stops inside is replaced too, padded with spaces."
  (if (eq overwrite-mode 'overwrite-mode-binary)
      (if (> n 0) (cons n 0))
    (let ((width (if (and (/= c ?\n) (/= (char-after) ?\n)) (char-width c) 0)))
      (if (/= width 0)
          (let ((pos (point))
                (column (current-column)))
            (if (<= n (/ (- most-positive-fixnum column) width))
                (let* ((target (+ column (* n width)))
                       (actual (move-to-column target))
                       (chars (- (point) pos))
                       (spaces 0))
                  (if (> actual target)
                      ;; Keep a tab rather than pad what it spanned.
                      (if (eq (char-before) ?\t)
                          (setq chars (1- chars))
                        (setq spaces (- actual target))))
                  (goto-char pos)
                  (if (/= chars 0) (cons chars spaces)))))))))

(defun romacs--internal-self-insert (c n)
  "cmds.c internal_self_insert: insert N copies of C, overwriting under
`overwrite-mode' (`romacs--overwrite-extent') as one replacement, after
expanding an abbrev, then auto-fill and `post-self-insert-hook'.  The
value is 2 when this did things that call for an undo boundary, 1 when
it might not have been simple."
  (let ((hairy (if (or before-change-functions after-change-functions) 1 0))
        (overwrite nil))
    (when (and overwrite-mode (< (point) (point-max)))
      (setq overwrite (romacs--overwrite-extent c n))
      (setq hairy 2))
    (catch 'romacs--no-self-insert
      (if (and abbrev-mode (/= (char-syntax c) ?w) (not buffer-read-only)
               (> (point) (point-min)) (= (char-syntax (preceding-char)) ?w))
          (let* ((tick (buffer-modified-tick))
                 (sym (expand-abbrev)))
            (if (and (symbolp sym) sym (symbol-function sym)
                     (symbolp (symbol-function sym))
                     (get (symbol-function sym) 'no-self-insert))
                (throw 'romacs--no-self-insert (setq hairy 1)))
            (if (/= tick (buffer-modified-tick)) (setq hairy 2))))
      (if overwrite
          ;; GNU's replace_range clips the end to the accessible text.
          (let ((string (make-string n (romacs--insertion-character c)))
                (end (min (+ (point) (car overwrite)) (point-max))))
            (if (/= (cdr overwrite) 0)
                (setq string (concat string (make-string (cdr overwrite) ?\s))))
            (romacs--replace-range (point) end string nil)
            (forward-char n))
        (if (> n 0) (insert-and-inherit (make-string n (romacs--insertion-character c)))))
      (when (and (if (char-table-p auto-fill-chars)
                     (aref auto-fill-chars c)
                   (memq c '(?\s ?\n)))
                 auto-fill-function
                 ;; GNU's repetition loop counts N down to 0: only a
                 ;; single insertion fills, and any replacement does.
                 (if overwrite (> n 0) (= n 1)))
        (if (= c ?\n) (forward-char -1))
        (let ((result (if (fboundp 'internal-auto-fill) (internal-auto-fill)
                        (funcall auto-fill-function))))
          (if (and (= c ?\n) (< (point) (point-max)) (eq (char-after) ?\n))
              (forward-char 1))
          (if result (setq hairy 2))))
      (run-hooks 'post-self-insert-hook)
      hairy)))

(defun romacs--casify-noncontiguous (function)
  "casefiddle.c casify_pnc_region: FUNCTION, a region casing command, on
each (BEG . END) of the bounds `region-extract-function' gives.
A circular list of bounds signals `circular-list' where FOR_EACH_TAIL
does (lisp.h): the tortoise stays at the head, and moves up to the tail
after 4096 steps and each later power of two, until the tail meets it."
  (let* ((bounds (funcall region-extract-function 'bounds))
         (tortoise bounds)
         (steps 0))
    (while (consp bounds)
      (let ((bound (car bounds)))
        (or (consp bound) (signal 'wrong-type-argument (list 'consp bound)))
        (funcall function (car bound) (cdr bound)))
      (setq bounds (cdr bounds))
      (if (eq bounds tortoise) (signal 'circular-list (list bounds)))
      (setq steps (1+ steps))
      (if (and (= (logand steps 4095) 0) (= (logand steps (1- steps)) 0))
          (setq tortoise bounds)))
    (if bounds (signal 'wrong-type-argument (list 'listp bounds))))
  nil)

(defun romacs--replace-source (source)
  "SOURCE of `replace-region-contents' as editfns.c reads it: a string as
it is, else [BUFFER BEG END] for the accessible text of a buffer or the
validated region of a vector [BUFFER BEG END]."
  (cond
   ((stringp source) source)
   ((bufferp source)
    (save-current-buffer
      (set-buffer source)
      (vector source (point-min) (point-max))))
   ((vectorp source)
    (let ((end (aref source 2))
          (beg (aref source 1))
          (buffer (aref source 0)))
      (or (bufferp buffer) (signal 'wrong-type-argument (list 'bufferp buffer)))
      (save-current-buffer
        (set-buffer buffer)
        (let ((region (romacs--validate-region beg end)))
          (vector buffer (car region) (cdr region))))))
   (t (signal 'wrong-type-argument (list '(or string buffer vector) source)))))

(defun romacs--compare-replacement (beg end source max-secs max-costs)
  "Compare BEG..END with SOURCE under the MAX-SECS and MAX-COSTS limits.
Return the runs to change, last first, or t if comparison was abandoned."
  (when (and (vectorp source) (eq (aref source 0) (current-buffer)))
    (error "Cannot replace a buffer with itself"))
  (let ((limit (cond ((null max-costs) 1000000)
                     ((integerp max-costs) (max 0 (min max-costs most-positive-fixnum)))
                     (t (signal 'wrong-type-argument (list 'integerp max-costs))))))
    (romacs--replace-runs beg end source limit (and max-secs (float-time max-secs)))))

(defun romacs--apply-replace-runs (runs source inherit)
  "Apply RUNS from SOURCE with INHERIT, leaving hooks to the whole change."
  (let ((inhibit-modification-hooks t))
    ;; A hook can change even the source for the last run applied.
    (romacs--check-replacement source)
    (dolist (run runs)
      (romacs--replace-range
       (car run) (nth 1 run)
       (if (stringp source)
           (substring source (nth 2 run) (nth 3 run))
         (vector (aref source 0) (nth 2 run) (nth 3 run)))
       inherit))))

(defun romacs--replace-region-contents (beg end source max-secs max-costs inherit)
  "The rest of editfns.c `replace-region-contents' once BEG..END is valid.
A function SOURCE is called with the buffer narrowed to BEG..END.  When
either text is empty, or MAX-SECS or MAX-COSTS is 0, the region is
replaced whole.  Otherwise a comparison finds just what differs and the
change replaces that, last first, each a replace_range with modification
hooks bound off, inside one undo boundary and one before- and
after-change for the whole region; a comparison past MAX-SECS replaces
the region whole and gives nil.  INHERIT is passed as
replace_range's adjust-match-data flag, not its inherit flag: the
replacement inherits no properties, and INHERIT moves the match data."
  (when (functionp source)
    (setq source (save-excursion
                   (save-restriction
                     (narrow-to-region beg end)
                     (funcall source)))))
  (let* ((source (romacs--check-replacement (romacs--replace-source source)))
         (old-length (- end beg))
         (new-length (if (stringp source) (length source)
                       (- (aref source 2) (aref source 1))))
         (skip-comparison (or (= old-length 0) (= new-length 0)
                              (eq max-secs 0) (eq max-costs 0)))
         (runs (unless skip-comparison
                 (romacs--compare-replacement beg end source max-secs max-costs))))
    (cond
     ((and (= old-length 0) (= new-length 0)) t)
     ((or skip-comparison (eq runs t))
      (romacs--replace-range beg end source inherit)
      skip-comparison)
     (t
      (undo-boundary)
      (let* ((signals (not inhibit-modification-hooks))
             (overlays (if signals (romacs--prepare-change beg end))))
        (romacs--apply-replace-runs runs source inherit)
        (when signals
          (romacs--signal-change beg (+ beg new-length) old-length nil nil overlays)
          (when (and (not (buffer-modified-p)) (stringp buffer-file-truename))
            (unlock-file buffer-file-truename))))
      t))))
)
