;;; romacs-agent-board-project-tests.el --- Projects told apart on the board  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'cl-lib)
(require 'romacs-agent)
(require 'romacs-agent-board)

(defun romacs-agent-board-project-tests--row (id cwd &optional key)
  "A thread's row named ID of project directory CWD in state KEY."
  (list :kind 'thread :id id :cwd cwd :project (file-name-nondirectory cwd) :key (or key 'idle)))

(defun romacs-agent-board-project-tests--hues (rows)
  "The hue of each of ROWS on this buffer's board."
  (mapcar (lambda (row) (plist-get row :hue)) (romacs-agent-board--with-hues rows)))

(ert-deftest romacs-agent-board-project-hues-differ-and-stay ()
  (with-temp-buffer
    (let* ((rows (cl-loop for name in '("romacs" "gnosis" "forge" "nix" "tracker" "site" "dotfiles")
                          repeat 6 collect (romacs-agent-board-project-tests--row name (concat "~/src/" name))))
           (hues (romacs-agent-board-project-tests--hues rows)))
      ;; As many projects as hues: none shares one, none looks like an
      ;; error or an approval.
      (should (= (length (delete-dups (copy-sequence hues))) (length rows)))
      (should-not (memq (aref romacs-ui-hue-faces 0) hues))
      (should-not (memq (aref romacs-ui-hue-faces 1) hues))
      ;; Reordered, with one more project before them, each keeps its own.
      (should (equal (cdr (romacs-agent-board-project-tests--hues
                           (cons (romacs-agent-board-project-tests--row "new" "~/src/new") (reverse rows))))
                     (reverse hues))))))

(ert-deftest romacs-agent-board-project-hue-is-left-off-other-rows ()
  (with-temp-buffer
    (should (equal (romacs-agent-board--with-hues '((:kind more :id more :count 3)))
                   '((:kind more :id more :count 3))))))

(ert-deftest romacs-agent-board-project-chips-count-the-active ()
  (with-temp-buffer
    (let ((rows (romacs-agent-board--with-hues
                 (list (romacs-agent-board-project-tests--row "a" "~/src/gnosis" 'approval)
                       (romacs-agent-board-project-tests--row "b" "~/src/romacs" 'working)
                       (romacs-agent-board-project-tests--row "c" "~/src/romacs" 'completed)
                       (romacs-agent-board-project-tests--row "d" "~/src/forge" 'failed)
                       (romacs-agent-board-project-tests--row "e" "~/src/romacs")
                       (romacs-agent-board-project-tests--row "f" "~/src/nix")))))
      (cl-flet ((chips (rows room) (substring-no-properties (romacs-agent-board--project-chips rows room))))
        ;; What waits leads, though another has more; those at rest are out.
        (should (equal (chips rows 40) "gnosis 1  romacs 2  forge 1"))
        (should (eq (get-text-property 0 'face (romacs-agent-board--project-chips rows 40))
                    (plist-get (car rows) :hue)))
        (should (equal (chips rows 26) "gnosis 1  romacs 2 +1"))
        (should (equal (chips rows 11) "gnosis 1 +2"))
        (should (equal (chips rows 10) ""))
        (should (equal (chips (last rows 2) 40) ""))
        ;; One project: the header's total says it.
        (should (equal (chips (list (nth 1 rows) (nth 2 rows)) 40) ""))))))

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
             do (puthash id (romacs-agent--make :id id :harness 'claude :provider "claude" :title id :state 'idle :done-seq 1
                                                :cwd (expand-file-name cwd) :last-time (- (float-time) age))
                         romacs-agent--sessions))
    (with-temp-buffer
      (romacs-agent-board-mode)
      (cl-letf (((symbol-function 'romacs-list-columns) (lambda (_) 80)))
        (romacs-agent-board--redraw)
        (cl-flet ((ids () (mapcar (lambda (row) (plist-get row :id)) (romacs-list-shown-rows))))
          (should (equal (ids) '("a" "b" "c")))
          (should (string-search "one 2  one-more 1" (substring-no-properties header-line-format)))
          (romacs-list-goto "c")
          (call-interactively (keymap-lookup romacs-agent-board-mode-map "."))
          ;; The project alone, not one whose name starts as its does.
          (should (equal (ids) '("a" "c")))
          (should (string-search "Agents › one " (substring-no-properties header-line-format)))
          ;; The header names it, so its cards do not.
          (should-not (string-search "one" (buffer-string)))
          (should (equal (plist-get (romacs-list-row) :id) "c"))
          (call-interactively (keymap-lookup romacs-agent-board-mode-map "."))
          (should (equal (ids) '("a" "b" "c")))
          (should (string-search "one · " (buffer-string)))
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
                                                :done-seq 1 :cwd cwd :last-time (float-time))
                         romacs-agent--sessions))
    (with-temp-buffer
      (romacs-agent-board-mode)
      (cl-letf (((symbol-function 'romacs-list-columns) (lambda (_) 80)))
        (romacs-agent-board--redraw)
        (romacs-list-goto "a")
        (romacs-agent-board-narrow-project)
        (should (equal (mapcar (lambda (row) (plist-get row :id)) (romacs-list-shown-rows)) '("a")))
        (should (string-search "Agents › a/api " (substring-no-properties header-line-format)))
        (should (equal (nth 2 (romacs-agent-board--scope romacs-agent-log-local)) '(("/mnt/src/a/api"))))))))

(ert-deftest romacs-agent-board-project-is-quiet-at-rest ()
  (cl-flet ((face (key) (romacs-agent-board--project-face (list :hue 'romacs-ui-hue-3 :key key))))
    (should (eq (car (face 'working)) 'romacs-ui-hue-3))
    (should (eq (car (face 'completed)) 'romacs-ui-hue-3))
    (should (eq (car (face 'idle)) 'romacs-ui-hue-3-quiet))
    (should (facep 'romacs-ui-hue-3-quiet))))

(ert-deftest romacs-agent-board-project-lead-keeps-a-wide-mark ()
  (let ((romacs-agent-glyphs t) (mark (romacs-agent-glyph 'limited)))
    (should (= (string-width mark) 2))
    (should (string-prefix-p mark (romacs-agent-board--lead mark '(:key limited))))))

;;; romacs-agent-board-project-tests.el ends here
