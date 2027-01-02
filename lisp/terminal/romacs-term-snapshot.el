;;; romacs-term-snapshot.el --- Terminal snapshots, concealment, marks and watches -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Public terminal inspection and watch-hook engine: reading viewport,
;; recent, soft-wrap-unwrapped, and OSC 133 last-output snapshots,
;; redacting SGR-8 and `romacs-term-hidden'/`invisible' spans, reading
;; OSC 133 marks via `romacs--term-marks', validating empty prompts,
;; and installing/removing terminal watch hooks.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-term)
(require 'romacs-term-events)
(require 'romacs-term-attention)

(declare-function romacs--term-marks "terminal.rs" (session))

(defconst romacs-term-snapshot-sources
  '("visible" "recent" "recent-unwrapped" "last-output")
  "Allowed snapshot `source' values for `romacs-term-snapshot-read'.")

(defconst romacs-term-snapshot--watch-hooks
  '((:output . romacs-term-output-hook)
    (:status . romacs-term-status-change-functions)
    (:progress . romacs-term-progress-change-functions)
    (:attention . romacs-term-attention-change-functions)
    (:command-finished . romacs-term-command-finished-functions)
    (:exit . romacs-term-exit-hook)
    (:close . romacs-term-close-hook))
  "Mapping from watch handler keys to global terminal hooks.")

;;;; Pure text helpers

(defun romacs-term-snapshot-last-lines (text count)
  "Return the last COUNT lines of TEXT without a trailing newline."
  (if (or (null text) (string-empty-p text))
      ""
    (let* ((trimmed (string-remove-suffix "\n" text))
           (parts (split-string trimmed "\n")))
      (string-join (last parts count) "\n"))))

(defun romacs-term-snapshot-line-count (text)
  "Return the number of lines in TEXT (0 for an empty string)."
  (if (or (null text) (string-empty-p text))
      0
    (length (split-string (string-remove-suffix "\n" text) "\n"))))

;;;; Soft-wrap unwrapping and concealment redaction

(defun romacs-term-snapshot-unwrap-region (start end)
  "Return text from START to END with `romacs-term-soft-wrap' newlines joined.
Romacs's terminal projection already omits newlines for Alacritty
`WRAPLINE' rows; this additionally joins any explicit soft-wrap breaks."
  (let ((pos start) (chunks nil))
    (while (< pos end)
      (let ((next (or (next-single-property-change pos 'romacs-term-soft-wrap nil end) end)))
        (unless (and (get-text-property pos 'romacs-term-soft-wrap)
                     (= (- next pos) 1)
                     (eq (char-after pos) ?\n))
          (push (buffer-substring-no-properties pos next) chunks))
        (setq pos next)))
    (apply #'concat (nreverse chunks))))

(defun romacs-term-snapshot--mask-span (out base from to)
  "Replace non-newline characters in OUT covering buffer positions FROM..TO.
BASE is the buffer position corresponding to index 0 of OUT."
  (let ((i (max 0 (- from base)))
        (limit (min (length out) (- to base))))
    (while (< i limit)
      (unless (= (aref out i) ?\n)
        (aset out i ?\s))
      (setq i (1+ i)))))

(defun romacs-term-snapshot--mask-hidden-props (out start end)
  "Mask characters with `romacs-term-hidden' or `invisible' properties in OUT."
  (let ((pos start))
    (while (< pos end)
      (let* ((hidden (or (get-text-property pos 'romacs-term-hidden)
                         (invisible-p pos)))
             (next-h (or (next-single-property-change pos 'romacs-term-hidden nil end) end))
             (next-i (or (next-single-property-change pos 'invisible nil end) end))
             (next (min next-h next-i)))
        (when hidden
          (romacs-term-snapshot--mask-span out start pos next))
        (setq pos next)))))

(defun romacs-term-snapshot-redact-concealed (start end hidden-ranges)
  "Return text from START to END with concealed characters replaced by spaces.
Applies native SGR-8 HIDDEN-RANGES and `romacs-term-hidden'/`invisible' spans."
  (let ((out (copy-sequence (buffer-substring-no-properties start end))))
    (dolist (span hidden-ranges)
      (when (and (consp span) (integerp (car span)) (integerp (cdr span)))
        (romacs-term-snapshot--mask-span out start (car span) (cdr span))))
    (romacs-term-snapshot--mask-hidden-props out start end)
    out))

(defun romacs-term-snapshot--visible-text (buffer state)
  "Return the currently visible terminal viewport text for BUFFER and STATE."
  (with-current-buffer buffer
    (let* ((screen-start (plist-get state :screen-start))
           (hidden (plist-get state :hidden-ranges))
           (win (get-buffer-window buffer t)))
      (cond ((and (integerp screen-start)
                  (>= screen-start (point-min))
                  (<= screen-start (point-max)))
             (romacs-term-snapshot-redact-concealed screen-start (point-max) hidden))
            ((window-live-p win)
             (let ((ws (max (point-min) (min (point-max) (window-start win))))
                   (we (max (point-min) (min (point-max) (window-end win t)))))
               (romacs-term-snapshot-redact-concealed ws (max ws we) hidden)))
            (t (romacs-term-snapshot-last-lines
                (romacs-term-snapshot-redact-concealed (point-min) (point-max) hidden)
                (or (plist-get state :rows) 24)))))))

(defun romacs-term-snapshot--recent (lines unwrap)
  "Copy LINES from the end, counting only hard breaks when UNWRAP.
Keep one extra boundary for the optional trailing newline."
  (save-excursion
    (goto-char (point-max))
    (while (and (>= lines 0) (search-backward "\n" nil t))
      (unless (and unwrap (get-text-property (point) 'romacs-term-soft-wrap))
        (cl-decf lines)))
    (let ((start (if (< lines 0) (1+ (point)) (point-min))))
      (if unwrap (romacs-term-snapshot-unwrap-region start (point-max))
        (buffer-substring-no-properties start (point-max))))))

(defun romacs-term-snapshot-read (buffer source lines)
  "Read terminal BUFFER text according to SOURCE and line limit LINES.
SOURCE is one of `romacs-term-snapshot-sources'.  Returns a plist
`(:text STR :note STR-OR-NIL)'."
  (with-current-buffer buffer
    (save-restriction
      (widen)
      (let* ((state (romacs-term-attention-safe-state romacs-term-session))
             (note nil)
             (text (pcase source
                     ("visible"
                      (romacs-term-snapshot--visible-text buffer state))
                     ((or "recent" "recent-unwrapped")
                      (romacs-term-snapshot-last-lines
                       (romacs-term-snapshot--recent lines (equal source "recent-unwrapped")) lines))
                     ("last-output"
                      (let ((bounds (romacs-term-last-output-bounds)))
                        (if bounds
                            (buffer-substring-no-properties (car bounds) (cdr bounds))
                          (setq note "No OSC 133 command output marks recorded yet")
                          "")))
                     (_
                      (user-error "source must be one of %s"
                                  (string-join romacs-term-snapshot-sources ", "))))))
        (list :text text :note note)))))

;;;; Session lookup, OSC 133 marks and watch hooks

(defun romacs-term-buffer-by-session (session)
  "Return the live terminal buffer owning SESSION, or nil."
  (cl-find-if (lambda (buf)
                (and (buffer-live-p buf)
                     (eql (buffer-local-value 'romacs-term-session buf) session)))
              (buffer-list)))

(defun romacs-term-marks (buffer)
  "Return OSC 133 command marks for terminal BUFFER, or nil when unavailable."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when romacs-term-session
        (ignore-errors (romacs--term-marks romacs-term-session))))))

(defun romacs-term-latest-mark (buffer)
  "Return the most recent OSC 133 command mark for terminal BUFFER, or nil."
  (car (last (romacs-term-marks buffer))))

(defun romacs-term-check-empty-prompt (buffer mark state &optional waited hint)
  "Require terminal BUFFER to be at an empty shell prompt for MARK and STATE.
When WAITED is non-nil, require an idle OSC 133 integrated prompt.
Optional HINT is appended to non-waited error messages."
  (with-current-buffer buffer
    (let ((suffix (if waited "" (or hint "")))
          (input (nth 1 mark)))
      (unless (and (plist-get state :shell-foreground) (not (plist-get state :alternate)))
        (user-error "Terminal %s is not at a shell prompt%s" (buffer-name) suffix))
      (save-restriction
        (widen)
        (let ((known (and (integerp input) (<= (point-min) input (point-max)))))
          (when (or (nth 2 mark) (and waited (or (not known) (nth 3 mark) (nth 4 mark))))
            (user-error "Terminal %s needs an idle shell prompt%s"
                        (buffer-name) (if waited " with OSC 133 integration" suffix)))
          (when (and known (not (string-blank-p (buffer-substring-no-properties input (point-max)))))
            (user-error "Terminal %s has non-empty input at prompt%s" (buffer-name) suffix)))))))

(defun romacs-term-status-matches-p (buffer statuses)
  "Return the matching state symbol if BUFFER's state is in STATUSES, else nil."
  (when statuses
    (with-current-buffer buffer
      (let* ((reported (plist-get romacs-term-program-status :state))
             (effective (romacs-term-attention-effective-state
                         romacs-term-attention-state romacs-term-program-status romacs-term-progress)))
        (cond ((and reported (memq reported statuses)) reported)
              ((memq effective statuses) effective))))))

(defun romacs-term-watch-add-hooks (handlers &optional buffer)
  "Install terminal watch HANDLERS plist globally and `:kill' locally on BUFFER."
  (pcase-dolist (`(,key . ,hook) romacs-term-snapshot--watch-hooks)
    (when-let* ((fn (plist-get handlers key)))
      (add-hook hook fn)))
  (when-let* ((fn (plist-get handlers :kill))
              ((and buffer (buffer-live-p buffer))))
    (with-current-buffer buffer
      (add-hook 'kill-buffer-hook fn nil t))))

(defun romacs-term-watch-remove-hooks (handlers)
  "Remove global terminal watch HANDLERS plist."
  (pcase-dolist (`(,key . ,hook) romacs-term-snapshot--watch-hooks)
    (when-let* ((fn (plist-get handlers key)))
      (remove-hook hook fn))))

(defun romacs-term-watch-remove-buffer-hook (buffer fn)
  "Remove buffer-local `kill-buffer-hook' handler FN from live BUFFER."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (remove-hook 'kill-buffer-hook fn t))))

(provide 'romacs-term-snapshot)
;;; romacs-term-snapshot.el ends here
