;;; romacs-manuals-tests.el --- The list of manuals  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Code:

(require 'ert)
(require 'ert-x)
(require 'romacs-manuals)
(require 'romacs-manuals-read)

(defconst romacs-manuals-tests--directory "\
File: dir,	Node: Top	This is the top of the INFO tree

* Menu:

Basics
* Coreutils: (coreutils).       Core (file, text) utilities.
* Editor: (editor)Top.          Edits text, and
                                  more text.

Emacs
* Other: (other).               Another program's guide.

Individual utilities
* ls: (coreutils)ls invocation.       List directory contents.
* config.status: (autoconf)config.status Invocation. Recreating configurations.
* dir: (coreutils)ls invocation.      List directories briefly.
"
  "An Info directory: a text on two lines and two names for one node.")

(defconst romacs-manuals-tests--pages "\
ls (1)               - list directory contents
els (1)              - about something else
false (1)            - do nothing
lsof (8)             - list open files
fclose, fcloseall (3p) - close a stream
exit(1), quit(1)     - leave the shell
nothing (1)          - (unknown subject)
"
  "What `man -k' prints, on Linux and on macOS.")

(defun romacs-manuals-tests--read ()
  "The manuals of a system with that directory and those pages."
  (ert-with-temp-directory directory
    (let ((man (expand-file-name "man" directory)))
      (write-region romacs-manuals-tests--directory nil (expand-file-name "dir" directory))
      (write-region (concat "#!/bin/sh\ncat <<'END'\n" romacs-manuals-tests--pages "END\n") nil man)
      (set-file-modes man #o700)
      (let ((read (romacs-manuals-read (list directory "/nonexistent/") man)))
        (should-not (romacs-manuals-read (list directory) man (car read)))
        read))))

(ert-deftest romacs-manuals-reads-guides-and-pages ()
  (let ((groups (cdr (romacs-manuals-tests--read))))
    (cl-flet ((rows (group) (mapcar (lambda (row) (list (cadr (aref row 0)) (substring-no-properties (aref row 4)) (aref row 3))) (cdr (assq group groups)))))
      (should (equal (rows 'guides) '(("(coreutils)Top" "Coreutils" "Core (file, text) utilities")
                                      ("(editor)Top" "Editor" "Edits text, and more text"))))
      (should (equal (rows 'more-guides) '(("(other)Top" "Other" "Another program's guide"))))
      (should (equal (rows 'chapters) '(("(autoconf)config.status Invocation" "config.status(autoconf)" "Recreating configurations")
                                        ("(coreutils)ls invocation" "dir(coreutils)" "List directories briefly")
                                        ("(coreutils)ls invocation" "ls(coreutils)" "List directory contents"))))
      (should (equal (mapcar #'car (rows 'commands)) '("els(1)" "exit(1)" "false(1)" "ls(1)" "nothing(1)" "quit(1)")))
      (should (equal (rows 'administration) '(("lsof(8)" "lsof(8)" "list open files"))))
      (should (equal (rows 'programming) '(("fclose(3p)" "fclose(3p)" "close a stream")
                                           ("fcloseall(3p)" "fcloseall(3p)" "close a stream")))))))

(ert-deftest romacs-manuals-filters-best-first-and-opens ()
  (let ((romacs-manuals--installed (romacs-manuals-tests--read)) opened)
    (cl-letf (((symbol-function 'man) (lambda (page) (push page opened)))
              ((symbol-function 'romacs-tutorial) (lambda () (push 'tutorial opened))))
      (save-window-excursion
        (with-temp-buffer
          (switch-to-buffer (current-buffer))
          (romacs-manuals-mode)
          (romacs-manuals--show)
          ;; Point is past the heading, and motion skips headings.
          (romacs-manuals-open)
          (romacs-manuals-next-group)
          (should (equal (plist-get (romacs-list-row) :id) '(info "(coreutils)Top" "Coreutils")))
          (romacs-list-previous)
          (should (equal (plist-get (romacs-list-row) :id) '(romacs "Reporting a bug" "Reporting a bug")))
          (should-not (string-search "fclose" (buffer-string)))
          (romacs-list-rows--filter "ls" nil)
          (should (equal (plist-get (romacs-list-row) :id) '(man "ls(1)" "ls")))
          (romacs-manuals-open)
          (romacs-list-next)
          (should (equal (plist-get (romacs-list-row) :id) '(man "els(1)" "els")))
          (should (string-search "Guide chapters" (buffer-string)))
          (romacs-list-rows-last)
          (should (romacs-manuals--stop-p (plist-get (romacs-list-row) :cells)))
          ;; The top is this window's to go to, not the others'.
          (let ((other (split-window)) (here (point)))
            (set-window-point other here)
            (romacs-list-rows-first)
            (should (equal (plist-get (romacs-list-row) :id) '(man "ls(1)" "ls")))
            (should (= (window-point other) here))))))
    (should (equal opened '("ls(1)" tutorial)))))

(provide 'romacs-manuals-tests)
;;; romacs-manuals-tests.el ends here
