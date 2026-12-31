;;; completion-region-test-support.el --- Source fixture for completion tests  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Stand in for the display in batch, keeping the real command loop.

;;; Code:

(require 'romacs-complete)

(defmacro romacs-capf-tests--with-source (&rest body)
  (declare (indent 0))
  `(save-window-excursion
     (delete-other-windows)
     (with-temp-buffer
       (switch-to-buffer (current-buffer))
       (let (shown (completion-in-region-function #'romacs-capf--begin)
             (completion-styles '(basic))
             (completion-at-point-functions
              (list (lambda () (list 1 (point) '("alpha" "alpine" "atom"))))))
         (cl-letf (((symbol-function 'romacs-capf--room) (lambda () '(0 0 40 4 1 0)))
                   ((symbol-function 'romacs-popup-show)
                    (lambda (_kind buffer &rest args) (setq shown (cons buffer args))))
                   ((symbol-function 'romacs-popup-hide) (lambda (buffer) (when (eq buffer (car shown)) (setq shown nil)))))
           (unwind-protect (progn ,@body) (romacs-capf-cancel)))))))

(provide 'completion-region-test-support)
;;; completion-region-test-support.el ends here
