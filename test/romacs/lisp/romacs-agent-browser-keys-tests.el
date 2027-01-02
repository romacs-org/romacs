;;; romacs-agent-browser-keys-tests.el --- Emacs keys as a page's key presses  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; The key presses browser_act's press sends, from keys as Emacs writes them.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-browser-keys)

(ert-deftest romacs-agent-browser-keys-are-emacs-keys ()
  (should (equal (romacs-browser-keys "RET") '(13)))
  (should (equal (romacs-browser-keys "a <down>") '(97 down)))
  (should-error (romacs-browser-keys "") :type 'user-error))

(ert-deftest romacs-agent-browser-key-presses-are-the-pages ()
  (cl-flet ((press (keys) (romacs-browser-key-press (aref (key-parse keys) 0))))
    (should (equal (press "RET") '("Enter" 13 "\r" 0)))
    (should (equal (press "<down>") '("ArrowDown" 40 nil 0)))
    (should (equal (press "A") '("A" 65 "A" 8)))
    (should (equal (press "S-a") '("A" 65 "A" 8)))
    (should (equal (press "C-a") '("a" 65 nil 2)))
    (should (equal (press "M-f") '("f" 70 nil 1)))
    (should (equal (press "C-RET") '("Enter" 13 nil 2)))
    (should (equal (press "M-RET") '("Enter" 13 nil 1)))
    (should (equal (press "C-TAB") '("Tab" 9 nil 2)))
    (should (equal (press "<C-return>") '("Enter" 13 nil 2)))
    (should (equal (press "<backtab>") '("Tab" 9 "\t" 8)))
    (should (equal (press "<f5>") '("F5" 116 nil 0)))
    (should (equal (press "<f24>") '("F24" 135 nil 0)))
    (should (equal (press "SPC") '(" " 32 " " 0)))
    (should (equal (press "!") '("!" 49 "!" 8)))
    (should (equal (press "?") '("?" #xBF "?" 8)))
    (should (equal (press "é") '("é" 0 "é" 0)))
    (should-error (press "s-a") :type 'user-error)
    (should-error (press "H-a") :type 'user-error)
    (should-error (press "A-a") :type 'user-error)
    (should-error (press "<a>") :type 'user-error)
    (should-error (press "<C-w>") :type 'user-error)
    (should-error (press "<S-a>") :type 'user-error)
    (should-error (romacs-browser-key-presses "<a> RET") :type 'user-error)
    (should-error (press "<mouse-1>") :type 'user-error)))

(provide 'romacs-agent-browser-keys-tests)
;;; romacs-agent-browser-keys-tests.el ends here
