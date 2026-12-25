;;; romacs-agent-board-project-tests.el --- Projects told apart on the board  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-agent-test-state))
(require 'cl-lib)
(require 'romacs-agent)
(require 'romacs-agent-board)

(defun romacs-agent-board-project-tests--row (id cwd &optional key)
  "A thread's row named ID of project directory CWD in state KEY."
  (list :kind 'thread :id id :cwd cwd :project (file-name-nondirectory cwd) :key (or key 'idle)))

(defun romacs-agent-board-project-tests--shown (rows &optional sections folds keep)
  "ROWS arranged under SECTIONS, by default their own: a heading's as its
section, a fold's as (more N), a thread's as its id."
  (let ((rows (mapcar (lambda (row) (append row (list :section (romacs-agent-board--own-section row)))) rows)))
    (mapcar (lambda (row)
              (pcase (plist-get row :kind)
                ('section (list (plist-get row :section) (plist-get row :counts)))
                ('fold (list 'more (plist-get row :count)))
                (_ (plist-get row :id))))
            (romacs-agent-board--arranged rows (or sections (romacs-agent-board--sections-of rows nil)) folds keep))))

(ert-deftest romacs-agent-board-project-sections-put-what-needs-you-first ()
  (let ((rows (list (romacs-agent-board-project-tests--row "w" "/one" 'working)
                    (romacs-agent-board-project-tests--row "d" "/two" 'completed)
                    (romacs-agent-board-project-tests--row "ask" "/two" 'approval)
                    (romacs-agent-board-project-tests--row "i" "/two")
                    (romacs-agent-board-project-tests--row "l" "/one" 'limited)
                    (romacs-agent-board-project-tests--row "r" "/one"))))
    (should (equal (romacs-agent-board-project-tests--shown rows)
                   '((needs nil) "d" "ask" ("/one" (1 1 1)) "w" "l" "r" ("/two" (0 0 1)) "i")))
    (should (equal (romacs-agent-board-project-tests--shown rows nil '(("/one" . closed)))
                   '((needs nil) "d" "ask" ("/one" (1 1 1)) ("/two" (0 0 1)) "i")))))

(ert-deftest romacs-agent-board-project-inbox-holds-what-ended-unread ()
  "A root's end waits on top until read, a delegated thread's is its parent's."
  (cl-flet ((row (id key &optional parent)
              (append (romacs-agent-board-project-tests--row id "/one" key)
                      (list :summary (romacs-agent-summary--make :id id :parent parent)))))
    (let ((rows (romacs-agent-board--grouped
                 (list (row "w" 'working) (row "d" 'completed) (row "child" 'completed "w")
                       (row "never" 'unstarted) (row "ask" 'approval) (row "read" 'idle)))))
      (should (equal (romacs-agent-board-project-tests--shown rows)
                     '((needs nil) "ask" "d" "never" ("/one"(1 0 2)) "w" "child" "read")))
      (should (equal (romacs-agent-board--asks (seq-filter #'romacs-agent-board--needs-you-p rows)) '(1 1 1))))))

(ert-deftest romacs-agent-board-project-folds-what-ended-but-the-newest ()
  (let ((romacs-agent-board-finished-limit 2)
        (rows (cons (romacs-agent-board-project-tests--row "w" "/one" 'working)
                    (cl-loop for i below 5 collect (romacs-agent-board-project-tests--row (format "d%d" i) "/one")))))
    (cl-flet ((shown (rows &rest more) (cdr (apply #'romacs-agent-board-project-tests--shown rows nil more))))
      (should (equal (shown rows) '("w" "d0" "d1" (more 3))))
      (should (equal (shown rows '(("/one" . open))) '("w" "d0" "d1" "d2" "d3" "d4" (more 0))))
      ;; The row at point stays, and one row more takes no row to say so.
      (should (equal (shown rows nil "d3") '("w" "d0" "d1" "d3" (more 2))))
      (should (equal (shown (butlast rows 2)) '("w" "d0" "d1" "d2"))))))

(ert-deftest romacs-agent-board-project-news-is-a-state-that-concerns-the-user ()
  (cl-flet ((row (id key) (romacs-agent-board-project-tests--row id "/p" key)))
    (let ((before (romacs-agent-board--states-of
                   (list (row "a" 'working) (row "b" 'working) (row "c" 'approval)))))
      (should-not (romacs-agent-board--news (list (row "a" 'working) (row "c" 'question)) before))
      (should-not (romacs-agent-board--news (list (row "a" 'idle)) before))
      ;; A thread not drawn before is no news.
      (should-not (romacs-agent-board--news (list (row "new" 'approval)) before))
      (dolist (key '(approval question failed limited completed))
        (should (equal (plist-get (romacs-agent-board--news (list (row "c" 'approval) (row "b" key)) before) :id)
                       "b"))))))

(ert-deftest romacs-agent-board-project-key-narrows-and-widens ()
  (let ((romacs-agent--sessions (make-hash-table :test #'equal))
        (romacs-agent--summaries (make-hash-table :test #'equal))
        (romacs-agent--children (make-hash-table :test #'equal))
        (romacs-agent-event-functions nil))
    (cl-loop for (id . cwd) in '(("a" . "~/src/one/") ("b" . "~/src/one-more/") ("c" . "~/src/one/"))
             for age from 1
             do (puthash id (romacs-agent--make :id id :harness 'claude :provider "claude" :title id :state 'idle :done-seq 1 :seen-seq 1
                                                :cwd (expand-file-name cwd) :last-time (- (float-time) age))
                         romacs-agent--sessions))
    (with-temp-buffer
      (romacs-agent-board-mode)
      (cl-letf (((symbol-function 'romacs-list-columns) (lambda (_) 80)))
        (romacs-agent-board--redraw)
        (cl-flet ((ids () (mapcar (lambda (row) (or (car-safe (plist-get row :id)) (plist-get row :id))) (romacs-list-shown-rows))))
          (should (equal (ids) '(section "a" "c" section "b")))
          ;; From project to project, each of which folds and unfolds.
          (romacs-list-goto "c")
          (call-interactively (keymap-lookup romacs-agent-board-mode-map "M-n"))
          (should (equal (plist-get (romacs-list-row) :id) "b"))
          (call-interactively (keymap-lookup romacs-agent-board-mode-map "M-p"))
          (should (equal (plist-get (romacs-list-row) :id) "a"))
          ;; A click puts point on a heading: that is still this project.
          (romacs-list-goto (cons 'section "~/src/one"))
          (call-interactively (keymap-lookup romacs-agent-board-mode-map "M-n"))
          (should (equal (plist-get (romacs-list-row) :id) "b"))
          ;; Gone from the board, it leaves point on a thread, no heading.
          (romacs-list-goto "c")
          (setf (romacs-agent-settled-seq (gethash "c" romacs-agent--sessions)) romacs-agent--inactive-settlement)
          (romacs-agent--summary-stale "c")
          (romacs-agent-board--redraw t)
          (should (equal (plist-get (romacs-list-row) :id) "b"))
          (setf (romacs-agent-settled-seq (gethash "c" romacs-agent--sessions)) nil)
          (romacs-agent--summary-stale "c")
          (romacs-agent-board--redraw t)
          (romacs-list-goto "a")
          (call-interactively (keymap-lookup romacs-agent-board-mode-map "TAB"))
          (should (equal (ids) '(section section "b")))
          (should (eq (plist-get (romacs-list-row) :kind) 'section))
          (call-interactively (keymap-lookup romacs-agent-board-mode-map "RET"))
          (should (equal (ids) '(section "a" "c" section "b")))
          (should (equal (plist-get (romacs-list-row) :id) "a"))
          (romacs-list-goto "c")
          (call-interactively (keymap-lookup romacs-agent-board-mode-map "."))
          ;; The project alone, not one whose name starts as its does.
          (should (equal (ids) '("a" "c")))
          (should (string-search "Agents › one " (substring-no-properties header-line-format)))
          ;; The header names it, so no heading does.
          (should-not (string-search "one" (buffer-string)))
          (should (equal (plist-get (romacs-list-row) :id) "c"))
          (call-interactively (keymap-lookup romacs-agent-board-mode-map "."))
          (should (equal (ids) '(section "a" "c" section "b")))
          (should (equal (plist-get (romacs-list-row) :id) "c")))))))

(ert-deftest romacs-agent-board-project-alone-is-the-one-its-sessions-record ()
  "It keeps the label that told it from a namesake, and is asked for by the
directory recorded, which the abbreviation shown may not expand back to."
  (let ((romacs-agent--sessions (make-hash-table :test #'equal))
        (romacs-agent--summaries (make-hash-table :test #'equal))
        (romacs-agent--children (make-hash-table :test #'equal))
        (romacs-agent-event-functions nil)
        (directory-abbrev-alist '(("\\`/mnt/src/" . "/s/"))))
    (cl-loop for (id . cwd) in '(("a" . "/mnt/src/a/api") ("b" . "/mnt/src/b/api"))
             do (puthash id (romacs-agent--make :id id :harness 'claude :provider "claude" :title id :state 'idle
                                                :done-seq 1 :seen-seq 1 :cwd cwd :last-time (float-time))
                         romacs-agent--sessions))
    (with-temp-buffer
      (romacs-agent-board-mode)
      (cl-letf (((symbol-function 'romacs-list-columns) (lambda (_) 80)))
        (romacs-agent-board--redraw)
        (dolist (from '("a" (section . "/s/a/api")))
          (should (romacs-list-goto from))
          (romacs-agent-board-narrow-project)
          (should (equal (mapcar (lambda (row) (plist-get row :id)) (romacs-list-shown-rows)) '("a")))
          (should (string-search "Agents › a/api " (substring-no-properties header-line-format)))
          (should (equal (nth 2 (romacs-agent-board--scope romacs-agent-log-local)) '(("/mnt/src/a/api"))))
          (romacs-agent-board-narrow-project))
        ;; A directory of it recorded since is asked for once drawn anew.
        (romacs-agent-board-narrow-project)
        (cl-letf (((symbol-function 'romacs-agent-index-directories) (lambda () '(("/mnt/src/a/api") ("/mnt/src/a/api-two") ("/mnt/src/b"))))
                  ((symbol-function 'romacs-agent-project-home) (lambda (cwd) (if (string-search "/a/" cwd) "/mnt/src/a/api" cwd))))
          (romacs-agent-board--start-over)
          (should (equal (cddr romacs-agent-board--project) '("/mnt/src/a/api" "/mnt/src/a/api-two"))))))))

;;; romacs-agent-board-project-tests.el ends here
