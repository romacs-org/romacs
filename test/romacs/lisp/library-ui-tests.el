;;; library-ui-tests.el --- The Library screen, used by hand  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; What people do on the Library screen, done with their keys in a window over
;; the real core with a database of its own.  A test says what the screen
;; shows and what the Library then knows, not how the screen keeps it.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'library)
(require 'library-ui)
(require 'library-manuals)
(require 'gnosis)
(require 'gnosis-nodes)
(require 'gnosis-links)
(require 'org-id)
(require 'romacs-editing-style)
(require 'romacs-evil-views)

(defvar manual-program)

;;;; A Library of invented things, on the screen

(defun library-ui-tests--add (items)
  "Put ITEMS, each (PATH TITLE . FIELDS), in the Library.
Of FIELDS, `library-add's, :opened is when it was last opened; :source is
\"Shelf\" by default."
  (pcase-dolist (`(,path ,title . ,fields) items)
    (let ((id (apply #'library-add path title
                     (cl-loop for (key value) on (append fields '(:source "Shelf")) by #'cddr
                              unless (eq key :opened) nconc (list key value)))))
      (when-let* ((opened (plist-get fields :opened)))
        (sqlite-execute (library--database) "UPDATE items SET opened = ? WHERE id = ?"
                        (list opened id))))))

(defun library-ui-tests--books (n &rest fields)
  "N books, `Book 001' and on, each with FIELDS."
  (cl-loop for i from 1 to n
           collect `(,(format "demo:book-%03d" i) ,(format "Book %03d" i) :type book ,@fields)))

(defun library-ui-tests--settle ()
  "Do what the screens would once keys rest, for two seconds at most.
Idle timers run in no batch session by themselves."
  (let ((until (+ (float-time) 2)))
    (while (progn (sit-for 0.02)
                  (and (< (float-time) until)
                       (cl-loop for buffer in (buffer-list)
                                for timer = (buffer-local-value 'romacs-list-rows--timer buffer)
                                when timer
                                do (when (memq timer timer-idle-list) (timer-event-handler timer))
                                and return t))))))

(defun library-ui-tests--keys (&rest keys)
  "Type KEYS, as `kbd' has them, in the selected window; then wait."
  (dolist (key keys)
    (with-current-buffer (window-buffer)
      (condition-case nil (execute-kbd-macro (if (stringp key) (kbd key) key)) (quit nil))))
  (library-ui-tests--settle)
  (set-buffer (window-buffer)))

(defmacro library-ui-tests--with (items &rest body)
  "BODY on the screen, in one window, of a Library that has ITEMS."
  (declare (indent 1) (debug t))
  `(let* ((dir (make-temp-file "library-ui-test-" t))
          (library-database (expand-file-name "library.sqlite" dir))
          (library--connection nil) (library-sources nil) (kill-ring nil)
          (buffers (buffer-list)))
     (unwind-protect
         (with-timeout (30 (ert-fail "The screen hung"))
           (library-ui-tests--add ,items)
           (delete-other-windows)
           (set-frame-size nil 120 44)
           (save-current-buffer
             (library-ui)
             (library-ui-tests--settle)
             ,@body))
       (delete-other-windows)
       (dolist (buffer (buffer-list)) (unless (memq buffer buffers) (kill-buffer buffer)))
       (when (sqlitep (cdr library--connection)) (sqlite-close (cdr library--connection)))
       (delete-directory dir t))))

(defun library-ui-tests--id (path)
  (caar (library--select "SELECT id FROM items WHERE path = ?" path)))

(defun library-ui-tests--tags (path)
  (plist-get (library-item path) :tags))

(defun library-ui-tests--selected ()
  "The title of the selected item, as its copied link has it."
  (library-ui-tests--keys "c")
  (and (string-match "\\]\\[\\(.*\\)\\]\\]" (car kill-ring)) (match-string 1 (car kill-ring))))

(defun library-ui-tests--result-count ()
  "What the screen says of how many results there are, as (N . MORE)."
  (save-excursion
    (goto-char (point-min))
    (when (re-search-forward "\\([0-9,]+\\)\\(\\+\\)? results?" nil t)
      (cons (string-to-number (string-replace "," "" (match-string 1))) (and (match-string 2) t)))))

(defun library-ui-tests--stop (text)
  "Move from one stop of Home to the next until TEXT is at point."
  (library-ui-tests--keys "M-<")
  (cl-loop repeat 200
           until (save-excursion (skip-chars-forward " ")
                                 (looking-at-p (concat "\\(?:[^[:alnum:]\n]* \\)?"
                                                       (regexp-quote text))))
           do (execute-kbd-macro (kbd "TAB"))
           finally (library-ui-tests--settle)))

;;;; What a command acts on

(ert-deftest library-ui-tag-is-the-selected-items ()
  "Also when a scan ends, and draws the screen again, while it asks."
  (library-ui-tests--with '(("demo:one" "First" :type book :tags ("topic") :opened 300.0)
                            ("demo:two" "Second" :type book :tags ("topic") :opened 200.0))
    (library-ui-tests--keys "TAB")
    (should (equal (library-ui-tests--selected) "Second"))
    (let ((minibuffer-setup-hook (cons (lambda ()
                                         (run-hooks 'library-refresh-hook))
                                       minibuffer-setup-hook)))
      (library-ui-tests--keys "t RET topic RET"))
    (should (equal (library-ui-tests--tags "demo:one") '("topic")))
    (should-not (library-ui-tests--tags "demo:two"))
    (should (equal (library-ui-tests--selected) "Second"))))

(ert-deftest library-ui-done-leaves-a-search-for-what-is-not ()
  "Its row goes, the count goes with it, and the next is selected."
  (library-ui-tests--with (library-ui-tests--books 6)
    (library-ui-tests--keys "/ is:new RET" "n n")
    (should (equal (library-ui-tests--result-count) '(6)))
    (should (equal (library-ui-tests--selected) "Book 003"))
    (library-ui-tests--keys "d")
    (should (plist-get (library-item "demo:book-003") :done))
    (should-not (string-search "Book 003" (buffer-string)))
    (should (equal (library-ui-tests--result-count) '(5)))
    (should (equal (library-ui-tests--selected) "Book 004"))))

(ert-deftest library-ui-one-item-changed-is-one-row-drawn ()
  (library-ui-tests--with (library-ui-tests--books 99)
    (library-ui-tests--keys "/ type:book RET" "n n n")
    (let* ((drawn 0) (count (lambda (&rest _) (cl-incf drawn))))
      (advice-add 'library-place-text :before count)
      (unwind-protect (library-ui-tests--keys "t fresh RET RET")
        (advice-remove 'library-place-text count))
      (should (< drawn 5)))
    (should (equal (library-ui-tests--tags "demo:book-004") '("fresh")))
    (should (string-match-p "Book 004.*fresh" (buffer-string)))
    (should (equal (library-ui-tests--selected) "Book 004"))
    (should (equal (library-ui-tests--result-count) '(99)))))

;;;; The first item

(ert-deftest library-ui-first-item-is-added-by-hand ()
  "Of no source, and of no type; the empty screen's keys are those bound."
  (let ((key (key-description (where-is-internal 'library-ui-add library-ui-mode-map t))))
    (library-ui-tests--with nil
      (should (string-search "Your library is empty" (buffer-string)))
      (unwind-protect
          (progn
            (keymap-set library-ui-mode-map "A" #'library-ui-add)
            (keymap-set library-ui-mode-map key nil)
            (with-current-buffer (window-buffer) (run-hooks 'library-refresh-hook))
            (should (string-match-p "press A to add" (buffer-string)))
            (library-ui-tests--keys "A demo:single RET Solo RET RET"))
        (keymap-set library-ui-mode-map key #'library-ui-add)
        (keymap-set library-ui-mode-map "A" nil))
      (should-not (string-search "Your library is empty" (buffer-string)))
      (library-ui-tests--keys "/ solo RET")
      (should (equal (library-ui-tests--selected) "Solo"))
      (library-ui-tests--keys "DEL" "a demo:other RET Pair RET book RET")
      (should (string-search "Books 1" (buffer-string))))))

;;;; Results

(ert-deftest library-ui-results-are-the-items-under-one-search-line ()
  "From the last to the first, and from a refresh deep in them."
  (library-ui-tests--with (library-ui-tests--books 300)
    (library-ui-tests--keys "/ book RET")
    (cl-flet ((check (at)
                (should (= 1 (how-many "[0-9]\\+? results" (point-min) (point-max))))
                (should (equal (library-ui-tests--selected) (format "Book %03d" at)))
                (should (equal (cl-loop for row in (romacs-list-shown-rows)
                                        collect (plist-get row :id))
                               (cl-loop for i from 1 to 300
                                        collect (format "demo:book-%03d" i))))
                (should (equal (library-ui-tests--result-count) '(300)))))
      (library-ui-tests--keys "C-u 199 n")
      (check 200)
      (run-hooks 'library-refresh-hook)
      ;; At once, not only once the rest is there again.
      (should (= 1 (how-many "[0-9]\\+? results" (point-min) (point-max))))
      (library-ui-tests--settle)
      (check 200)
      (library-ui-tests--keys "M->")
      (check 300)
      (library-ui-tests--keys "M-<")
      (check 1)
      (should (= (window-start) (point-min))))))

(ert-deftest library-ui-count-of-a-part-says-there-are-more ()
  (let ((library-ui-filter-limit 100))
    (library-ui-tests--with (library-ui-tests--books 300)
      (library-ui-tests--keys "/ book RET")
      (should (equal (library-ui-tests--result-count) '(100 . t))))))

;;;; Places

(ert-deftest library-ui-quitting-a-search-goes-back ()
  "To the item and the place in each window; from Home too."
  (library-ui-tests--with (library-ui-tests--books 90 :opened 100.0)
    (library-ui-tests--keys "/ type:book RET" "C-u 40 n")
    (let* ((one (selected-window)) (two (split-window-below))
           (selected (library-ui-tests--selected)))
      (with-selected-window two
        (library-ui-tests--keys "C-u 9 n")
        (recenter 4))
      (recenter 2)
      (let ((places (mapcar (lambda (window)
                              (list (window-point window)
                                    (window-start window))) (list one two))))
        (select-window one)
        (library-ui-tests--keys "/ SPC 0 4 C-g")
        (should (equal places
                       (mapcar (lambda (window)
                                 (list (window-point window)
                                       (window-start window)))
                               (list one two))))
        (should (equal selected (library-ui-tests--selected))))
      (delete-window two))
    (library-ui-tests--keys "DEL" "<right>")
    (let ((selected (library-ui-tests--selected)))
      (library-ui-tests--keys "/ b o o C-g")
      (should (string-search "Continue" (buffer-string)))
      (should (equal selected (library-ui-tests--selected)))
      ;; A window that goes while the query is asked for takes its place with it.
      (let ((gone (split-window-below)))
        (minibuffer-with-setup-hook (lambda () (delete-window gone))
          (library-ui-tests--keys "/ b o o C-g")))
      (should (equal selected (library-ui-tests--selected))))))

(ert-deftest library-ui-refresh-keeps-every-screen-at-its-item ()
  "Whatever their buffers are called, and the item where it is now."
  (library-ui-tests--with '(("demo:one" "First" :type book :opened 300.0)
                            ("demo:two" "Second" :type book :opened 200.0))
    (library-ui-tests--keys "<right>")
    (rename-buffer "*Shelf*")
    (split-window-below)
    (other-window 1)
    (library-ui "type:book")
    (library-ui-tests--settle)
    (should (equal (buffer-name) "*Library*"))
    (library-ui-tests--add '(("demo:new" "Newest" :type book :opened 400.0)))
    (run-hooks 'library-refresh-hook)
    (library-ui-tests--settle)
    (should (string-search "Newest" (buffer-string)))
    (should (equal (library-ui-tests--result-count) '(3)))
    (other-window 1)
    (set-buffer (window-buffer))
    (should (string-search "Newest" (buffer-string)))
    (should (equal (library-ui-tests--selected) "Second"))))

(defun library-ui-tests--boxed-p (window)
  "Whether WINDOW alone shows its own selection at its point."
  (with-current-buffer (window-buffer window)
    (cl-some (lambda (overlay)
               (and (overlay-get overlay 'romacs-block) (eq (overlay-get overlay 'window) window)))
             (overlays-at (window-point window)))))

(ert-deftest library-ui-each-window-shows-what-it-has-selected ()
  (library-ui-tests--with (library-ui-tests--books 9 :opened 100.0 :tags '("topic"))
    (dolist (keys '(("<right>") ("/ type:book RET" "n n n")))
      (delete-other-windows)
      (let ((one (selected-window)) (two (split-window-below)))
        (apply #'library-ui-tests--keys keys)
        (let ((selected (library-ui-tests--selected)))
          (select-window two)
          (library-ui-tests--keys "<down>")
          (should-not (equal selected (library-ui-tests--selected)))
          (should (library-ui-tests--boxed-p one))
          (should (library-ui-tests--boxed-p two))
          (select-window one)
          (set-buffer (window-buffer))
          (should (equal selected (library-ui-tests--selected))))))))

;;;; The search line

(ert-deftest library-ui-completes-a-value-among-others ()
  "What comes after it stays, and the core is asked once for each input."
  (library-ui-tests--with '(("demo:one" "One" :type book) ("demo:two" "Two" :type film)
                            ("demo:three" "Three" :type course))
    (let* ((asked nil) (note (lambda (text at) (push (cons text at) asked))))
      (advice-add 'library-query-complete :before note)
      (unwind-protect (library-ui-tests--keys "/ type:b,film C-b C-b C-b C-b C-b TAB RET")
        (advice-remove 'library-query-complete note))
      (should (string-search "type:book,film" (buffer-string)))
      (should (equal (library-ui-tests--result-count) '(2)))
      (should asked)
      ;; One after another the same is one input asked for twice.
      (should-not (cl-loop for (one two) on asked thereis (equal one two))))))

;;;; Home

(ert-deftest library-ui-home-goes-by-stops ()
  "Arrows leave a card at once, and each stop opens what it says."
  (library-ui-tests--with (append (library-ui-tests--books 3 :opened 100.0 :source "Library,One")
                                  '(("demo:film" "Some Film" :type film :source "Library,Two"
                                     :tags ("two words"))))
    (let ((first (library-ui-tests--selected)))
      (library-ui-tests--keys "<right>")
      (should-not (equal first (library-ui-tests--selected)))
      (library-ui-tests--keys "<left>")
      (should (equal first (library-ui-tests--selected))))
    (pcase-dolist (`(,stop . ,count)
                   '(("All" . 4) ("Films" . 1) ("two-words" . 1)
                     ("Library,One" . 3)))
      (library-ui-tests--stop stop)
      (library-ui-tests--keys "RET")
      (should (equal (library-ui-tests--result-count) (list count)))
      (library-ui-tests--keys "DEL"))))

(ert-deftest library-ui-home-with-evil-keys ()
  "`l' goes to the next card and `G' to the last stop."
  (unwind-protect
      (progn
        (romacs-set-editing-style 'vim)
        (library-ui-tests--with (library-ui-tests--books 3 :opened 100.0 :source "Shelf")
          (let ((first (library-ui-tests--selected)))
            (library-ui-tests--keys "l")
            (should-not (equal first (library-ui-tests--selected))))
          (library-ui-tests--keys "G" "RET")
          (should (string-search "in:Shelf" (buffer-string)))))
    (romacs-set-editing-style 'emacs)))

(ert-deftest library-ui-titles-are-links ()
  "On Home and among results; what is beside them is not."
  (library-ui-tests--with (library-ui-tests--books 3 :opened 100.0)
    (dolist (keys '("M-<" "/ type:book RET"))
      (library-ui-tests--keys keys)
      (goto-char (point-min))
      (search-forward "Book 002")
      (should (mouse-on-link-p (1- (point))))
      (should-not (mouse-on-link-p (point-min))))))

;;;; The preview

(ert-deftest library-ui-preview-goes-and-comes-back ()
  (library-ui-tests--with (library-ui-tests--books 6)
    (library-ui-tests--keys "/ type:book RET")
    (cl-flet ((shown () (string-search "· Shelf" (buffer-string))))
      (should (shown))
      (library-ui-tests--keys "v")
      (should-not (shown))
      (library-ui-tests--keys "v")
      (should (shown)))))

;;;; What links to an item

(ert-deftest library-ui-preview-tells-what-gnosis-has-of-an-item ()
  "A note and a card that link to it, from a Gnosis of its own."
  (let* ((dir (file-name-as-directory (make-temp-file "library-ui-gnosis-" t)))
         (gnosis-dir dir) (gnosis-nodes-dir dir) (gnosis-testing t) (gnosis-vc-auto-push nil)
         (gnosis-db--failed-integrity (make-hash-table :test 'equal)) (gnosis--id-cache nil)
         (org-id-locations (make-hash-table :test 'equal)) (org-id-files nil)
         (org-id-locations-file (expand-file-name "org-ids" dir))
         (gnosis-db (gnosis-sqlite-open (expand-file-name "gnosis.db" dir))))
    (unwind-protect
        (library-ui-tests--with (library-ui-tests--books 2)
          (gnosis-db-init)
          (let ((note (expand-file-name "field-notes.org" dir))
                (cite (format "[[library:%s::page=118][Book]]"
                              (library-ui-tests--id "demo:book-002"))))
            (with-temp-file note
              (insert ":PROPERTIES:\n:ID: note-1\n:END:\n#+title: Notes of the Shore\n\nSee "
                      cite ".\n"))
            (gnosis-nodes-update-file note)
            (gnosis-add-thema-fields "basic" "What is there?" nil '("Sand") cite nil 0
                                     (gnosis-extract-id-links cite)))
          (library-ui-tests--keys "/ type:book RET")
          (should-not (string-search "1 note" (buffer-string)))
          (library-ui-tests--keys "n")
          (should (string-match-p "1 note.*Notes of the Shore.*1 card" (buffer-string))))
      (gnosis-sqlite-close gnosis-db)
      (delete-directory dir t))))

;;;; Manuals

(ert-deftest library-ui-opens-a-man-page ()
  "The page is in the window the Library was in, and not the Library."
  (let* ((bin (make-temp-file "library-ui-man-" t)) (program (expand-file-name "man" bin)))
    (unwind-protect
        (progn
          (write-region (concat "#!/bin/sh\ncase \"$*\" in *-k*) echo 'demo (1) - a tool';;"
                                " *) printf 'DEMO(1)\\n\\nNAME\\n       demo - a tool\\n';; esac\n")
                        nil program)
          (set-file-modes program #o755)
          (let* ((process-environment (cons (format "PATH=%s:%s" bin (getenv "PATH"))
                                            process-environment))
                 (exec-path (cons bin exec-path)) (manual-program program)
                 (row (assoc "man:demo(1)"
                             (library-manuals-scan (list :directories nil :program program)))))
            (should row)
            (library-ui-tests--with (list row)
              (library-ui-tests--keys "/ demo RET" "RET")
              (cl-loop repeat 100
                       until (string-search "a tool"
                                            (with-current-buffer
                                                (window-buffer)
                                              (buffer-string)))
                       do (accept-process-output nil 0.05))
              (should (string-prefix-p "*Man"
                                       (buffer-name (window-buffer)))))))
      (delete-directory bin t))))

(provide 'library-ui-tests)
;;; library-ui-tests.el ends here
