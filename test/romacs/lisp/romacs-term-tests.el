;;; romacs-term-tests.el --- What a terminal's keys and pointer do  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; The decisions of `romacs-term' over plain `romacs--term-state' plists.
;; The keys and pointer themselves are tested over a live terminal in
;; crates/romacs-vm-gui/src/tests/terminal_mode.rs.

;;; Code:

(require 'ert)
(require 'romacs-term)

(ert-deftest romacs-term-route-follows-the-state ()
  (pcase-dolist (`(,route . ,state)
                 '((nil :following t)
                   (nil :running t :following t :screen-pending t)
                   (away :running t :alternate t :mouse-mode 1)
                   (passthrough :running t :following t :mouse-mode 8)
                   (passthrough-mouse :running t :following t :mouse-mode 2)
                   (alternate :running t :following t :alternate t)
                   (alternate-mouse :running t :following t :alternate t :mouse-mode 4)))
    (should (eq (romacs-term--route-of state) route))))

(ert-deftest romacs-term-release-goes-where-its-press-went ()
  "The press's cell stands in outside its window; another screen, or a
program that stopped asking, hears nothing."
  (let ((press '(:button 0 :screen-gen 5 :cell (2 . 3))))
    (pcase-dolist (`(,cell ,state ,released)
                   '(((7 . 8) (:mouse-mode 1 :screen-gen 5) (7 . 8))
                     ((2 . 3) (:mouse-mode 1 :screen-gen 5) nil)
                     (nil (:mouse-mode 1 :screen-gen 6) (7 . 8))
                     (nil (:screen-gen 5) (7 . 8))))
      (should (equal (romacs-term--release-cell press state released) cell)))))

(provide 'romacs-term-tests)
;;; romacs-term-tests.el ends here
