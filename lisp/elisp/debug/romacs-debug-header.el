;;; romacs-debug-header.el --- Explain errors in the debugger  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Keep the explanation with the header so redisplay never recomputes it.

;;; Code:

(require 'backtrace)

(declare-function debugger--insert-header "debug" (args))
(declare-function romacs-debug-explain-context "romacs-debug-explain" (err callee args caller caller-args))

(defun romacs-debug-header--frame (frames)
  "Return the first non-signal frame in FRAMES if named."
  (while (and frames (eq (backtrace-frame-fun (car frames)) 'signal))
    (setq frames (cdr frames)))
  (let ((fun (and frames (backtrace-frame-fun (car frames)))))
    (and (symbolp fun) (car frames))))

(defun romacs-debug-header--hint (err buffer frame)
  "Explain ERR in BUFFER with possible FRAME, or return nil on failure."
  (ignore-errors
    (let ((caller (and frame (cadr (memq frame backtrace-frames)))))
      (with-current-buffer buffer
        (require 'romacs-debug-explain)
        (when-let* ((hint (romacs-debug-explain-context
                           err (and frame (backtrace-frame-fun frame))
                           (and frame (backtrace-frame-evald frame) (backtrace-frame-args frame))
                           (and caller (backtrace-frame-fun caller))
                           (and caller (backtrace-frame-evald caller) (backtrace-frame-args caller))))
                    (cause (plist-get hint :cause))
                    (next (plist-get hint :next)))
          (concat "  " (substring-no-properties cause)
                  (when-let* ((site (plist-get hint :site)))
                    (concat "\n  Enclosing call: " (substring-no-properties site)))
                  "\n  Next: " (substring-no-properties next) "\n"))))))

(defun romacs-debug-header (args buffer)
  "Return a header printer for debugger ARGS raised in BUFFER.
Capture the explanation once so redrawing the backtrace keeps it."
  (let ((hint (when (eq (car args) 'error)
                (romacs-debug-header--hint
                 (cadr args) buffer (romacs-debug-header--frame backtrace-frames)))))
    (lambda ()
      (debugger--insert-header args)
      (when hint (insert hint)))))

(provide 'romacs-debug-header)
;;; romacs-debug-header.el ends here
