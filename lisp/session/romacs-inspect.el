;;; romacs-inspect.el --- Inspect the evaluator and recent stalls  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Use M-x romacs-inspect to inspect live turns and workers alongside
;; recent input delays recorded by the session's usage logger.

;;; Code:

(require 'button)
(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'romacs-desktop-view)
(require 'romacs-key-hint)
(require 'romacs-ui-card)

(defvar romacs-usage-log-file)
(declare-function romacs--inspect-frames "crates/romacs-vm/src/prims/backtrace.rs" ())
(declare-function isolate-list "vm/isolate" ())
(declare-function isolate-pending "vm/isolate" (isolate))
(declare-function romacs-turn-waits "crates/romacs-vm/src/prims/turn_claims.rs" ())
(declare-function romacs-turn-buried "crates/romacs-vm/src/prims/turn_claims.rs" ())
(declare-function isolate-name "vm/isolate" (isolate))

(defface romacs-inspect-frame '((t :inherit underline))
  "A frame's function, which visits its definition: plain text underlined.
A theme's link colour may be its error's, and a stack is no alarm."
  :group 'romacs)

(defface romacs-inspect-frame-active '((t :inherit (help-key-binding underline)))
  "The frame at point and the one under the mouse, coloured as a key is."
  :group 'romacs)

(defconst romacs-inspect--bytes (* 512 1024)
  "Maximum bytes of recent session history, plus one boundary byte.")

(defun romacs-inspect--read-stalls ()
  "Collect completed session stalls in this buffer, newest first."
  (let (stalls)
    (while (re-search-forward "\"kind\"[ \t]*:[ \t]*\"stall\"" nil t)
      (let ((row (ignore-errors
                   (json-parse-string
                    (decode-coding-string
                     (buffer-substring-no-properties (line-beginning-position)
                                                     (line-end-position)) 'utf-8)
                    :object-type 'plist :null-object nil))))
        (when (and (listp row)
                   (equal (plist-get row :kind) "stall")
                   (equal (plist-get row :during) "session")
                   (numberp (plist-get row :t))
                   (numberp (plist-get row :ms))
                   (numberp (plist-get row :met_ms)))
          (push row stalls)))
      (forward-line 1))
    stalls))

(defun romacs-inspect--history (file)
  "Read a bounded tail of FILE, returning stalls or an explanation."
  (cond
   ((null file) "Session logging is off.")
   ((file-remote-p file) "Remote session log unavailable.")
   ((not (file-regular-p file)) "Waiting for a session log.")
   (t
    (condition-case err
        (let* ((size (or (file-attribute-size (file-attributes file)) 0))
               (start (max 0 (- size romacs-inspect--bytes))))
          (with-temp-buffer
            (insert-file-contents-literally file nil (max 0 (1- start)) size)
            (goto-char (point-min))
            (when (> start 0) (forward-line 1))
            (romacs-inspect--read-stalls)))
      (file-error (error-message-string err))))))

(defconst romacs-inspect--trail 10
  "How many frames of a stack show at first.")

(defconst romacs-inspect--trail-rest 30
  "The most frames past those that a button shows: a few lines of them.")

(defun romacs-inspect--button (label face action)
  "LABEL in FACE as a button that calls ACTION with itself."
  (make-text-button (copy-sequence label) nil 'follow-link t 'face face 'action action
                    'mouse-face 'romacs-inspect-frame-active 'cursor-face 'romacs-inspect-frame-active))

(defun romacs-inspect--names (names)
  "Frame NAMES as one line, each known function a button that visits it."
  (mapconcat (lambda (name)
               (let ((symbol (and (stringp name) (intern-soft name))))
                 (cond ((and symbol (fboundp symbol))
                        (romacs-inspect--button name 'romacs-inspect-frame (lambda (_) (find-function symbol))))
                       ((stringp name) name)
                       (t "λ"))))
             names " ← "))

(defun romacs-inspect--show-rest (button names)
  "Put frame NAMES in the place of BUTTON, on its card, point on the first."
  (let* ((beg (button-start button))
         (card (cl-loop for key in '(line-prefix wrap-prefix romacs-block)
                        nconc (list key (get-text-property beg key)))))
    (goto-char beg)
    (with-silent-modifications
      (delete-region beg (button-end button))
      (insert (apply #'propertize (concat "← " (romacs-inspect--names names)) card)))
    (goto-char (+ beg 2))))

(defun romacs-inspect--frames (names &optional total)
  "Insert the first of frame NAMES, then how many more of TOTAL, by default
all of NAMES, there are: a button that shows them when they are few."
  (let* ((names (append names nil))
         (rest (nthcdr romacs-inspect--trail names))
         (more (- (or total (length names)) (min romacs-inspect--trail (length names))))
         (label (format "+%d more" more)))
    (insert (romacs-inspect--names (take romacs-inspect--trail names))
            (cond ((<= more 0) "")
                  ((and (= more (length rest)) (<= more romacs-inspect--trail-rest))
                   (concat " " (romacs-inspect--button label 'romacs-ui-card-note
                                                       (lambda (button) (romacs-inspect--show-rest button rest)))))
                  (t (concat " " (propertize label 'face 'romacs-ui-card-note))))
            "\n")))

(defun romacs-inspect--sample (row)
  "Return the last nonempty stack in ROW."
  (let ((samples (plist-get row :samples)))
    (when (vectorp samples)
      (cl-loop with last-stack
               for sample across samples
               when (and (vectorp sample) (> (length sample) 0))
               do (setq last-stack sample)
               finally return last-stack))))

(defun romacs-inspect--fields (&rest fields)
  "A line of FIELDS, each (LABEL . VALUE), the labels dim, under a stall."
  (concat "  "
          (mapconcat (lambda (field) (concat (propertize (car field) 'face 'romacs-ui-card-note) " " (cdr field)))
                     fields "   ")
          "\n"))

(defun romacs-inspect--stall (row)
  "Insert one completed ROW from the usage log: the command it held up and
the delay it made, if any, and the details in under them."
  (cl-flet ((field (key) (or (plist-get row key) "—")))
    (insert (if (plist-get row :command) (propertize (format "%s" (field :command)) 'face 'bold)
              (propertize "no command" 'face 'romacs-ui-card-note))
            (if (> (field :met_ms) 0) (concat "  " (romacs-ui-tag (format "%s ms" (field :met_ms)) :look 'warning)) "")
            "\n"
            "  " (string-join (delq nil (list (plist-get row :met)
                                              (or (ignore-errors (format-time-string "%T" (field :t))) "—")
                                              (and (plist-get row :buffer) (format "%s" (field :buffer)))))
                              "   ")
            "\n"
            (romacs-inspect--fields (cons "Total" (format "%s ms" (field :ms)))
                                    (cons "CPU" (format "%s ms" (field :cpu_ms)))
                                    (cons "GC" (format "%s ms" (field :gc_ms)))
                                    (cons "Blocked" (format "%s ms (%s calls)" (field :blocked_ms) (field :blocked_calls)))))
    (when (plist-get row :span)
      (insert (romacs-inspect--fields
               (cons "Span" (format "%s" (field :span)))
               (cons "Sample answers" (format "%s/%s" (field :sample_answers) (field :sample_requests))))))
    (insert "  ")
    (if-let* ((names (romacs-inspect--sample row)))
        (romacs-inspect--frames names)
      (insert (propertize (if (plist-get row :sample_missing) (format "No stack   %s\n" (field :sample_missing))
                            "No stack\n")
                          'face 'romacs-ui-card-note)))
    (insert "\n")))

(defun romacs-inspect--stalls (history)
  "Insert up to 20 stalls of HISTORY, or why there is none."
  (cond
   ((stringp history) (insert history "\n"))
   ((null history) (insert "No completed session stalls in this range.\n"))
   (t
    (let ((ranked (seq-sort-by (lambda (row) (plist-get row :met_ms)) #'> history)))
      (insert (format "%d of %d stalls    %d with stacks\n\n"
                      (min 20 (length ranked)) (length ranked)
                      (seq-count #'romacs-inspect--sample ranked)))
      (mapc #'romacs-inspect--stall (seq-take ranked 20))))))

(defun romacs-inspect--insert-card (head body)
  "Insert BODY on a card under HEAD, below the blank line its box grows into.
Its lines are long: what wraps stands two columns further in than the line
it goes on from, so a line's start still shows."
  (let* ((card (romacs-ui-card (string-trim-right body) :head head))
         (pad (get-text-property 0 'wrap-prefix card))
         (beg (progn (insert "\n") (point)))
         (end (progn (insert card) (point))))
    (save-excursion
      (goto-char beg)
      (while (< (point) end)
        (put-text-property (point) (pos-bol 2) 'wrap-prefix
                           (concat pad (make-string (+ 2 (current-indentation)) ?\s)))
        (forward-line 1)))))

(defun romacs-inspect--recent (history)
  "Show up to 20 stalls in HISTORY ranked by input delay on a card."
  (romacs-inspect--insert-card
   (romacs-ui-card-head "Recorded input delay"
                        :meta (format "last %d KiB of flushed history" (/ romacs-inspect--bytes 1024)))
   (with-temp-buffer (romacs-inspect--stalls history) (buffer-string))))

(defun romacs-inspect--turns (waits buried workers)
  "Show how many turns wait (WAITS), were delayed (BURIED) and how many
WORKERS live, dim when there are none of any, then each that waits."
  (let ((idle (and (null waits) (zerop (car buried)) (null workers)))
        (line (format "%d parked turns   %d delayed turns%s   %d live workers\n" (length waits) (car buried)
                      (if (zerop (car buried)) "" (format ", longest %.1f ms" (* 1000 (nth 2 buried))))
                      (length workers))))
    (insert (if idle (propertize line 'face 'romacs-ui-card-note) line)))
  (pcase-dolist (`(,id . ,wait) (seq-take waits 16))
    (insert (format "  #%s  %s\n" id
                    (if (bufferp wait) (or (buffer-name wait) "killed buffer") wait))))
  (when (> (length waits) 16) (insert "  …\n")))

(defun romacs-inspect--worker (worker)
  "Describe WORKER and its pending jobs."
  (format "%s (%d)" (or (isolate-name worker) "unnamed") (isolate-pending worker)))

(defun romacs-inspect--state (snapshot waits buried workers)
  "Insert SNAPSHOT's frames, the turns' WAITS, BURIED and isolate WORKERS."
  (romacs-inspect--frames
   (mapcar (lambda (frame) (plist-get frame :fn)) (plist-get snapshot :frames)) (plist-get snapshot :depth))
  (insert "\n")
  (romacs-inspect--turns waits buried workers)
  (when workers
    (insert (romacs-inspect--fields
             (cons "Pending jobs" (concat (mapconcat #'romacs-inspect--worker (seq-take workers 16) ", ")
                                          (if (> (length workers) 16) ", …" "")))))))

(defun romacs-inspect--current (snapshot workers)
  "Insert evaluator SNAPSHOT and isolate WORKERS on a card."
  (let ((waits (romacs-turn-waits)) (buried (romacs-turn-buried)))
    (romacs-inspect--insert-card
     (romacs-ui-card-head "Evaluator"
                          :state (format "%s    %s frames" (plist-get (plist-get snapshot :buffer) :str)
                                         (plist-get snapshot :depth))
                          :meta (format-time-string "%T"))
     (with-temp-buffer (romacs-inspect--state snapshot waits buried workers) (buffer-string)))))

(defun romacs-inspect--refresh (frames)
  "Refresh the current inspection buffer from FRAMES and the usage log."
  (let ((snapshot (json-parse-string frames :object-type 'plist))
        (workers (isolate-list))
        (history (romacs-inspect--history (bound-and-true-p romacs-usage-log-file)))
        (inhibit-read-only t))
    (erase-buffer)
    (romacs-inspect--current snapshot workers)
    (romacs-inspect--recent history)
    (set-buffer-modified-p nil)
    ;; On the first card's title: a cursor above it cuts the box's corner.
    (goto-char (point-min))
    (romacs-desktop-view-goto (pos-bol 2))))

(define-derived-mode romacs-inspect-mode special-mode "Inspect"
  "Inspect a snapshot of the evaluator and recently logged input delays.
Activate a frame button to visit its definition."
  (buffer-disable-undo)
  (cursor-face-highlight-mode)
  (setq-local revert-buffer-function
              (lambda (&rest _) (romacs-inspect--refresh (romacs--inspect-frames)))
              header-line-format
              '(:eval (romacs-key-hints '((revert-buffer . "Refresh")
                                          (forward-button . "Next frame")
                                          (quit-window . "Quit"))))))

;;;###autoload
(defun romacs-inspect ()
  "Show the current evaluator stack, live workers and recent session stalls.
The stack includes this inspection command.  Historical samples come
from the last 512 KiB of the session log at its most recent flush."
  (interactive)
  (let ((snapshot (romacs--inspect-frames))
        (buffer (get-buffer-create "*Romacs Inspect*")))
    (with-current-buffer buffer
      (unless (derived-mode-p 'romacs-inspect-mode)
        (when (or buffer-file-name (> (buffer-size) 0))
          (user-error "Inspection buffer name in use"))
        (romacs-inspect-mode))
      (romacs-inspect--refresh snapshot))
    (pop-to-buffer buffer)))

(provide 'romacs-inspect)
;;; romacs-inspect.el ends here
