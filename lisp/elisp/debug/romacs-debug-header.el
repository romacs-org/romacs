;;; romacs-debug-header.el --- Explain errors in the debugger  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Code:

(require 'backtrace)

(declare-function debugger--insert-header "debug" (args))
(declare-function romacs-debug-explain "romacs-debug-explain" (err &optional callee))

(defun romacs-debug-header--callee (frames)
  "Return the first non-signal function in FRAMES if named."
  (while (and frames (eq (backtrace-frame-fun (car frames)) 'signal))
    (setq frames (cdr frames)))
  (let ((fun (and frames (backtrace-frame-fun (car frames)))))
    (and (symbolp fun) fun)))

(defun romacs-debug-header--hint (err buffer callee)
  "Explain ERR in BUFFER with possible CALLEE, or return nil on failure."
  (ignore-errors
    (with-current-buffer buffer
      (require 'romacs-debug-explain)
      (when-let* ((hint (romacs-debug-explain err callee))
                  (cause (plist-get hint :cause))
                  (next (plist-get hint :next)))
        (concat "  " (substring-no-properties cause)
                "\n  Next: " (substring-no-properties next) "\n")))))

(defun romacs-debug-header (args buffer)
  "Return a header printer for debugger ARGS raised in BUFFER.
Capture the explanation once so redrawing the backtrace keeps it."
  (let ((hint (when (eq (car args) 'error)
                (romacs-debug-header--hint
                 (cadr args) buffer (romacs-debug-header--callee backtrace-frames)))))
    (lambda ()
      (debugger--insert-header args)
      (when hint (insert hint)))))

(provide 'romacs-debug-header)
;;; romacs-debug-header.el ends here
