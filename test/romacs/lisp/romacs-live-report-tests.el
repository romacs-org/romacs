;;; romacs-live-report-tests.el --- Live Update report rows  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Code:

(require 'ert)
(require 'romacs-live)

(ert-deftest romacs-live-report-groups-definitions-and-shows-each-effect-once ()
  (let* ((row '(:path "lisp/a.el" :action load :ms 0 :error "failed"
                :diff (:added ((function alpha) (macro only) (function beta) (keymap keys))
                       :changed ((option opt) (face f) (function c) (variable v))
                       :removed ((function late)))
                :keymaps ((:variable keys :conflicts ([120]) :unchecked t))
                :values ((:option opt :error "setter") (:face f :respecified t)
                         (:variable v :kept "edited"))
                :warnings ("read the log")))
         (expected
          (concat (propertize "◐ partial " 'face 'romacs-live-partial)
                  (propertize "  " 'display '(space :align-to 14)) (propertize "lisp/a.el" 'face 'romacs-live-path)
                  (propertize "  0 ms" 'face 'romacs-live-dim) "\n"
                  "            " (propertize "function " 'face 'romacs-live-dim) "alpha, beta added\n"
                  "            " (propertize "macro    " 'face 'romacs-live-dim) "only added\n"
                  "            " (propertize "function " 'face 'romacs-live-dim) "c changed\n"
                  "            " (propertize "function " 'face 'romacs-live-dim) "late removed\n"
                  "            " (propertize "keymap   " 'face 'romacs-live-dim)
                  (propertize "keys replaced; which keys were yours is not known; now the file's: x" 'face 'romacs-live-warning) "\n"
                  "            " (propertize "option   " 'face 'romacs-live-dim)
                  (propertize "opt: setter" 'face 'romacs-live-error) "\n"
                  "            " (propertize "face     " 'face 'romacs-live-dim) "f takes its new spec\n"
                  "            " (propertize "variable " 'face 'romacs-live-dim) "v kept: edited\n"
                  "            " (propertize "! read the log" 'face 'romacs-live-warning) "\n"
                  "            " (propertize "✗ signalled: failed" 'face 'romacs-live-error) "\n")))
    (with-temp-buffer
      (romacs-live--insert-row row)
      (should (equal-including-properties (buffer-string) expected)))))

(ert-deftest romacs-live-ledger-refresh-puts-every-window-on-the-title ()
  "Also a window that is not selected, whose point an erased buffer resets."
  (save-window-excursion
    (with-temp-buffer
      (let ((ledger (current-buffer)) (other (progn (delete-other-windows) (split-window))))
        (romacs-live-ledger-mode)
        (set-window-buffer other ledger)
        (romacs-live-ledger-refresh)
        (should (= (window-point other) (progn (goto-char (point-min)) (pos-bol 2))))))))

(provide 'romacs-live-report-tests)
;;; romacs-live-report-tests.el ends here
