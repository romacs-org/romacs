;;; romacs-test-selection.el --- Select text and copy it with M-w  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; What a person does with a view's text: select some, and copy it.  A plain
;; call is then a draw that no command made: `this-command' is nil, as the
;; command loop leaves it, which a test's own calls may not.

;;; Code:

(require 'ert)

(defun romacs-test-select (text &optional backward)
  "Select the first TEXT of the buffer, BACKWARD with point at its start."
  (setq-local transient-mark-mode t)
  (setq this-command nil)
  (goto-char (point-min))
  (search-forward text)
  (push-mark (if backward (point) (- (point) (length text))) t t)
  (when backward (backward-char (length text)))
  (should (region-active-p)))

(defun romacs-test-copied ()
  "What M-w copies, or nil when it has nothing to copy."
  (let ((kill-ring nil) (interprogram-cut-function nil) (this-command nil))
    (ignore-errors (execute-kbd-macro (kbd "M-w")))
    (and kill-ring (substring-no-properties (car kill-ring)))))

(provide 'romacs-test-selection)
;;; romacs-test-selection.el ends here
