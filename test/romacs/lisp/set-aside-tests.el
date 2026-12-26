;;; set-aside-tests.el --- What the display does without  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Which functions and forms lisp/vm/set-aside.el finds in the display of a
;; buffer, sets aside there and forgets again.  The C-g that does it is
;; crates/romacs-vm-gui/tests/quit_in_host_lisp.rs's.

;;; Code:

(require 'ert)
(require 'romacs-pane-header)

(defvar set-aside-tests-mode nil "A minor mode's variable.")

(defmacro set-aside-tests-with-header (on &rest body)
  "Evaluate BODY in a buffer of its own, the pane header ON or not."
  (declare (indent 1))
  `(let ((was romacs-pane-header-mode))
     (unwind-protect
         (with-temp-buffer
           (romacs-pane-header-mode (if ,on 1 -1))
           ,@body)
       (romacs-pane-header-mode (if was 1 -1)))))

(ert-deftest set-aside-finds-what-each-pane-header-segment-expands ()
  (let ((form '(:eval (set-aside-tests-stuck)))
        (variables '(mode-name mode-line-process mode-line-modes
                     mode-line-misc-info global-mode-string)))
    (set-aside-tests-with-header t
      ;; Some show another by its name.
      (dolist (variable variables) (set (make-local-variable variable) nil))
      (dolist (variable variables)
        (should-not (romacs--displayed-by-p form))
        (set variable (list "" form))
        (should (eq (romacs--displayed-by-p form) variable))
        (set variable nil))
      (setq-local minor-mode-alist `((set-aside-tests-mode ,form)))
      (should-not (romacs--displayed-by-p form))
      (setq-local set-aside-tests-mode t)
      (should (eq (romacs--displayed-by-p form) 'minor-mode-alist)))))

(ert-deftest set-aside-without-pane-headers-reads-the-mode-line-alone ()
  (let ((form '(:eval (set-aside-tests-stuck))))
    (set-aside-tests-with-header nil
      (setq-local mode-name (list "" form)
                  mode-line-format '("no mode name"))
      (should-not (romacs--displayed-by-p form))
      (setq-local mode-line-format '("" mode-name))
      (should (eq (romacs--displayed-by-p form) 'mode-line-format)))))

(ert-deftest set-aside-is-forgotten-once-its-mode-is-off ()
  (let ((form '(:eval (set-aside-tests-stuck))))
    (set-aside-tests-with-header t
      (setq-local minor-mode-alist `((set-aside-tests-mode ,form))
                  set-aside-tests-mode t)
      (romacs--set-aside form)
      (should (equal romacs-set-aside (list form)))
      (romacs--set-aside-recall)
      (should (equal romacs-set-aside (list form)))
      (setq-local set-aside-tests-mode nil)
      (romacs--set-aside-recall)
      (should-not romacs-set-aside))))

(provide 'set-aside-tests)
;;; set-aside-tests.el ends here
