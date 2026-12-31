;;; org-table-display-tests.el --- Org tables fitted to each window  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Every window showing an Org buffer gets table rows fitted to its own
;; width, through the `window' overlay property, and the buffer's text and
;; undo stay untouched.  These tests drive `org-table-display--setup' and
;; `--teardown' directly, without the rest of Org's presentation.

;;; Code:

(require 'ert)
(require 'isearch)
(require 'cl-lib)
(require 'org)
(require 'org-table-display)

(defvar org-display--active)

(defmacro org-table-display-tests--with (text &rest body)
  "Run BODY in a lone window on a new Org buffer holding TEXT, tables set up."
  (declare (indent 1))
  `(let ((buf (generate-new-buffer "otd.org")))
     (save-window-excursion
       (unwind-protect
           (progn
             (delete-other-windows)
             (switch-to-buffer buf)
             (insert ,text)
             (let ((org-mode-hook nil)) (org-mode))
             (setq-local org-display--active t)
             (org-table-display--setup)
             (goto-char (point-min))
             ,@body)
         (when (buffer-live-p buf)
           (with-current-buffer buf (org-table-display--teardown))
           (kill-buffer buf))))))

(defun org-table-display-tests--ovs (&optional window)
  "The table overlays of the current buffer, only WINDOW's when non-nil."
  (save-restriction
    (widen)
    (romacs-org-table--overlays-in (point-min) (point-max) window)))

(defun org-table-display-tests--on (text window)
  "WINDOW's table overlay on the first line holding TEXT."
  (save-excursion
    (goto-char (point-min))
    (search-forward text)
    (romacs-org-table--overlay-at (line-beginning-position) window)))

(defun org-table-display-tests--widest (window)
  "The widest display line among WINDOW's table rows."
  (cl-loop for ov in (org-table-display-tests--ovs window)
           for disp = (overlay-get ov 'display)
           when (stringp disp)
           maximize (cl-loop for line in (split-string disp "\n") maximize (string-width line))))

(defun org-table-display-tests--same (a b)
  "Non-nil when overlay lists A and B hold the same live objects."
  (and (cl-every #'overlay-buffer a) (seq-set-equal-p a b #'eq)))

(defun org-table-display-tests--command (&optional command)
  "Run the command hooks as around COMMAND."
  (let ((this-command (or command 'next-line)))
    (run-hooks 'pre-command-hook)
    (run-hooks 'post-command-hook)))

(defconst org-table-display-tests--wide
  (concat "| Name | Description that runs long enough to wrap in a narrow pane | N |\n"
          "|------+------------------------------------------------------------+---|\n"
          "| a    | a fairly long cell of prose that should wrap when narrow  | 1 |\n"
          "| b    | short                                                      | 22 |\n")
  "A table wider than a half-width window.")

;; Defect: a row drawn without its cells' places losing the cells.
(ert-deftest romacs-org-table-a-row-without-places-has-its-cells ()
  (should (equal (split-string (substring-no-properties (romacs-org-table-render-row '("one" "two") '(3 3)))) '("one" "two"))))

(defconst org-table-display-tests--fold
  (concat "* One\n| a | b |\n|---+---|\n| 1 | 2 |\n\nneedle\n\n"
          "| c | d |\n|---+---|\n| 3 | 4 |\n\n"
          "| e | f |\n|---+---|\n| 5 | 6 |\n* Two\n"))

(defun org-table-display-tests--search-fold (windows)
  "Check the rows in WINDOWS when isearch opens the first subtree."
  (let* ((rows (lambda (w) (sort (mapcar #'overlay-start (org-table-display-tests--ovs w)) #'<)))
         (expected (mapcar rows windows)))
    (dolist (starts expected) (should (= (length starts) 9)))
    (org-cycle)
    (run-hook-with-args 'pre-redisplay-functions (selected-window))
    (search-forward "needle")
    (should (invisible-p (point)))
    (dolist (ov (overlays-at (point)))
      (when (overlay-get ov 'isearch-open-invisible-temporary)
        (isearch-open-overlay-temporary ov)))
    (should-not (invisible-p (point)))
    (run-window-scroll-functions (selected-window))
    (let ((opened (mapcar rows windows)))
      (romacs-org-table-refresh)
      (should (equal (mapcar rows windows) expected))
      (should (equal opened expected)))))

(ert-deftest org-table-display-search-opens-all-rows ()
  (org-table-display-tests--with org-table-display-tests--fold
    (org-table-display-tests--search-fold (list (selected-window)))))

(ert-deftest org-table-display-search-opens-both-views ()
  (org-table-display-tests--with org-table-display-tests--fold
    (let* ((left (selected-window)) (right (split-window left 30 'right)))
      (set-window-buffer (split-window left nil 'below) (other-buffer))
      (romacs-org-table-refresh)
      (org-table-display-tests--search-fold (list left right)))))

(ert-deftest org-table-display-scroll-inside-table-and-source ()
  "A clipped table keeps its column layout and offscreen fences stay effective."
  (org-table-display-tests--with
      (concat "| widest | col |\n" (apply #'concat (make-list 160 "| X | Y |\n"))
              "#+begin_src text\n" (make-string 120 ?\n) "| raw |\n#+end_src\n")
    (let* ((w (selected-window))
           (layout (lambda ()
                     (let ((row (overlay-get (romacs-org-table--overlay-at (point) w) 'display)))
                       (cl-loop for at below (length row)
                                for gap = (get-text-property at 'display row)
                                when gap return (plist-get (cdr gap) :align-to)))))
           (first (funcall layout)))
      (should first)
      (forward-line 100)
      (set-window-start w (point))
      (run-window-scroll-functions w)
      (should (equal first (funcall layout)))
      (should (<= (length (org-table-display-tests--ovs w)) (+ 16 (window-body-height w))))
      (search-forward "| raw")
      (beginning-of-line)
      (set-window-start w (point))
      (run-window-scroll-functions w)
      (should-not (org-table-display-tests--ovs w)))))

(ert-deftest org-table-display-indexed-block-context ()
  "Structural lookup returns character positions and defers on incomplete blocks."
  (org-table-display-tests--with "λβ\n#+begin_src text\n| raw |\n#+end_src\n| real |\n"
    (search-forward "| raw")
    (should (= 4 (romacs-org--heading-nav 'block-start (line-beginning-position))))
    (should (romacs-org-table--in-block-p (line-beginning-position)))
    (search-forward "| real")
    (should-not (romacs-org--heading-nav 'block-start (line-beginning-position)))
    (forward-line -1)
    (delete-region (point) (line-end-position))
    (forward-line 1)
    (should (eq 'fallback (romacs-org--heading-nav 'block-start (point))))
    (should (romacs-org-table--in-block-p (point)))))

(ert-deftest org-table-display-scroll-reuses-widths-and-index ()
  "Repeated scrolls across a large table only visit the requested rows."
  (dolist (n '(128 512))
    (org-table-display-tests--with
        (concat (make-string n ?\n) (apply #'concat (make-list n "| X | Y |\n")))
      (forward-line n)
      (set-window-start nil (point))
      (run-window-scroll-functions (selected-window))
      (let ((layout (car romacs-org-table--layouts))
            (visits 0)
            (render (symbol-function 'romacs-org-table--make-overlay)))
        (should layout)
        (cl-letf (((symbol-function 'romacs-org-table--prepare)
                   (lambda (&rest _) (ert-fail "remeasured unchanged table")))
                  ((symbol-function 'romacs-org-table--in-block-p)
                   (lambda (&rest _) (ert-fail "rescanned unchanged table")))
                  ((symbol-function 'romacs-org-table--make-overlay)
                   (lambda (&rest args) (cl-incf visits) (apply render args))))
          (forward-line (/ n 2))
          (set-window-start nil (point))
          (run-window-scroll-functions (selected-window))
          (should (<= 1 visits (+ 16 (window-body-height))))
          (should (eq layout (car romacs-org-table--layouts))))
        (insert "x")
        (romacs-org-table-refresh)
        (should-not (memq layout romacs-org-table--layouts))))))

;;;; Per-window fitting

(ert-deftest org-table-display-fits-each-window-to-its-width ()
  "Two windows on one buffer each get rows fitted to their own width."
  (org-table-display-tests--with org-table-display-tests--wide
    (let* ((w1 (selected-window)) (w2 (split-window w1 30 'right)))
      (romacs-org-table--sync)
      (should (org-table-display-tests--ovs w1))
      (should (org-table-display-tests--ovs w2))
      (dolist (w (list w1 w2))
        (should (<= (org-table-display-tests--widest w) (window-body-width w))))
      (should (< (org-table-display-tests--widest w1) (org-table-display-tests--widest w2)))
      (search-forward "| a")
      (should-not (equal (get-char-property (point) 'display w1)
                         (get-char-property (point) 'display w2)))
      (should (equal (sort (mapcar #'cadr romacs-org-table--views) #'<)
                     (sort (mapcar #'window-max-chars-per-line (list w1 w2)) #'<))))))

(ert-deftest org-table-display-scroll-fits-each-view ()
  "Scrolling unequal windows gives each the rows and wrapping of a full refresh."
  (org-table-display-tests--with
      (apply #'concat (make-list 50 (concat org-table-display-tests--wide "\n")))
    (let* ((left (selected-window)) (right (split-window left 30 'right))
           (rows (lambda (window)
                   (cl-loop for ov in (sort (org-table-display-tests--ovs window)
                                            :key #'overlay-start)
                            collect (list (overlay-start ov) (overlay-end ov)
                                          (overlay-get ov 'display)
                                          (overlay-get ov 'invisible))))))
      (set-window-buffer (split-window left nil 'below) (other-buffer))
      (romacs-org-table-refresh)
      (forward-line 60)
      (set-window-start left (point))
      (forward-line 80)
      (set-window-start right (point))
      (run-window-scroll-functions left)
      (let ((a (funcall rows left)) (b (funcall rows right)))
        (should (and a b (not (equal a b))))
        (romacs-org-table-refresh)
        (should (equal a (funcall rows left)))
        (should (equal b (funcall rows right)))))))

(ert-deftest org-table-display-resizing-one-window-keeps-the-others ()
  "Resizing a window re-fits its rows alone: another view's overlays stay."
  (org-table-display-tests--with org-table-display-tests--wide
    (let* ((w1 (selected-window))
           (w3 (split-window w1 nil 'right))
           (mid (split-window w1 nil 'right))
           (other (get-buffer-create " otd-other")))
      (unwind-protect
          (progn
            (set-window-buffer mid other)
            (romacs-org-table--sync)
            (let ((kept (org-table-display-tests--ovs w3))
                  (width (window-body-width w3))
                  (old (org-table-display-tests--ovs w1)))
              (window-resize w1 6 t)
              (should (= width (window-body-width w3)))
              (romacs-org-table--windows-changed nil)
              (should (org-table-display-tests--same kept (org-table-display-tests--ovs w3)))
              (should-not (cl-some #'overlay-buffer old))
              (should (= (car (alist-get w1 romacs-org-table--views)) (window-max-chars-per-line w1)))
              (should (<= (org-table-display-tests--widest w1) (window-body-width w1)))))
        (kill-buffer other)))))

(ert-deftest org-table-display-new-split-and-deleted-window ()
  "A new split gets its own rows; a deleted window's rows go."
  (org-table-display-tests--with org-table-display-tests--wide
    (let* ((w1 (selected-window)) (kept (org-table-display-tests--ovs w1))
           (w2 (split-window-below))
           (shown (org-table-display-tests--ovs w2)))
      ;; Splitting runs the scroll hook before the window-state hook.
      (should shown)
      (romacs-org-table--windows-changed nil)
      (should (org-table-display-tests--same shown (org-table-display-tests--ovs w2)))
      (should (org-table-display-tests--same kept (org-table-display-tests--ovs w1)))
      (should (= (length kept) (length (org-table-display-tests--ovs w2))))
      (delete-window w2)
      (romacs-org-table--windows-changed nil)
      (should-not (org-table-display-tests--ovs w2))
      (should-not (assq w2 romacs-org-table--views))
      (should (org-table-display-tests--same kept (org-table-display-tests--ovs w1))))))

(ert-deftest org-table-display-hidden-buffer-renders-when-shown ()
  "A buffer no window shows holds no rows; showing it fits them."
  (org-table-display-tests--with "| a | b |\n| 1 | 2 |\n"
    (let ((buf (current-buffer)) (w (selected-window)))
      (switch-to-buffer (get-buffer-create "*scratch*"))
      (romacs-org-table--windows-changed nil)
      (with-current-buffer buf
        (should-not (org-table-display-tests--ovs))
        (should-not romacs-org-table--views))
      (switch-to-buffer buf)
      (romacs-org-table--windows-changed nil)
      (should (org-table-display-tests--on "| 1" w)))))

(ert-deftest org-table-display-setup-in-undisplayed-buffer ()
  "Setting up a buffer no window shows renders nothing until shown."
  (let ((buf (generate-new-buffer "otd-hidden.org")))
    (unwind-protect
        (with-current-buffer buf
          (insert "| a | b |\n")
          (let ((org-mode-hook nil)) (org-mode))
          (setq-local org-display--active t)
          (org-table-display--setup)
          (should-not (org-table-display-tests--ovs))
          (save-window-excursion
            (switch-to-buffer buf)
            (romacs-org-table--windows-changed nil)
            (should (org-table-display-tests--ovs (selected-window)))))
      (with-current-buffer buf (org-table-display--teardown))
      (kill-buffer buf))))

(ert-deftest org-table-display-narrowing ()
  "Narrowing neither hides tables outside it from fitting nor from teardown."
  (org-table-display-tests--with "| a | b |\n\nprose\n\n| c | d |\n"
    (narrow-to-region (point-min) (line-end-position))
    (romacs-org-table-refresh)
    (widen)
    (should (org-table-display-tests--on "| c" (selected-window)))
    (narrow-to-region (point-min) (line-end-position))
    (org-table-display--teardown)
    (widen)
    (should-not (org-table-display-tests--ovs))))

(ert-deftest org-table-display-indirect-clone-owns-its-views ()
  "An indirect clone drops copied state, fits its own windows, and leaves
the base's rows alone; an edit in it re-fits the base on idle."
  (org-table-display-tests--with "| a | b |\n| 1 | 2 |\n"
    (let* ((base (current-buffer))
           (w1 (selected-window))
           (kept (org-table-display-tests--ovs w1))
           (clone (clone-indirect-buffer "otd-clone.org" nil)))
      (unwind-protect
          (let ((w2 (split-window-below)))
            (with-current-buffer clone
              (should (eq romacs-org-table--owner clone))
              (should-not (org-table-display-tests--ovs)))
            (set-window-buffer w2 clone)
            (romacs-org-table--windows-changed nil)
            (with-current-buffer clone
              (should (org-table-display-tests--ovs w2))
              (should (cl-every (lambda (ov) (eq (overlay-get ov 'window) w2))
                                (org-table-display-tests--ovs))))
            (should (org-table-display-tests--same kept (org-table-display-tests--ovs)))
            (with-current-buffer clone
              (goto-char (point-min))
              (search-forward "| 1")
              (insert "Z"))
            (let ((timer (buffer-local-value 'romacs-org-table--refresh-timer base)))
              (should (timerp timer))
              (apply (timer--function timer) (timer--args timer))
              (cancel-timer timer))
            (should (string-match-p "1Z" (overlay-get (org-table-display-tests--on "| 1Z" w1) 'display))))
        (with-current-buffer clone (org-table-display--teardown))
        (kill-buffer clone)))))

;;;; Raw editing

(ert-deftest org-table-display-raw-edit-in-two-windows ()
  "Editing a table opens it raw in every window; leaving re-fits both."
  (org-table-display-tests--with "| a | b |\n| 1 | 2 |\n\nprose\n\n| c | d |\n"
    (let ((w1 (selected-window)) (w2 (split-window-below)))
      (romacs-org-table--sync)
      (search-forward "| 1")
      (let ((this-command 'org-self-insert-command)) (run-hooks 'pre-command-hook))
      (should romacs-org-table--editing)
      (dolist (w (list w1 w2))
        (should-not (org-table-display-tests--on "| a" w))
        (should (org-table-display-tests--on "| c" w)))
      (insert "0")
      (run-hooks 'post-command-hook)
      (should romacs-org-table--editing)
      (search-forward "prose")
      (org-table-display-tests--command)
      (should-not romacs-org-table--editing)
      (dolist (w (list w1 w2))
        (should (string-match-p "10" (overlay-get (org-table-display-tests--on "| 10" w) 'display)))))))

(ert-deftest org-table-display-crystallize-keeps-other-tables ()
  "Leaving one raw-edited table re-renders it alone."
  (org-table-display-tests--with "| a | b |\n|---+---|\n| 1 | 2 |\n\nprose\n\n| c | d |\n| 3 | 4 |\n"
    (let* ((w (selected-window)) (other (org-table-display-tests--on "| 3" w)))
      (should other)
      (search-forward "| 1")
      (insert "0")
      (should-not (org-table-display-tests--on "| a" w))
      (search-forward "prose")
      (org-table-display-tests--command)
      (should (org-table-display-tests--on "| a" w))
      (should (eq other (org-table-display-tests--on "| 3" w))))))

(ert-deftest org-table-display-prose-typing-arms-nothing ()
  "Typing prose arms no refresh; opening a table raw clears it alone."
  (org-table-display-tests--with "prose\n\n| a | b |\n\n| c | d |\n"
    (end-of-line)
    (insert "more prose")
    (should-not romacs-org-table--refresh-timer)
    (should-not (romacs-org-table--overlay-at (point)))
    (search-forward "| c")
    (romacs-org-table-toggle-raw)
    (should-not (org-table-display-tests--on "| c" (selected-window)))
    (should (org-table-display-tests--on "| a" (selected-window)))))

(ert-deftest org-table-display-row-end-and-mode-menu ()
  "A row is found at its end too, and the mode menu leaves it rendered."
  (org-table-display-tests--with "| a | b |\n| c | d |\n"
    (end-of-line)
    (should (romacs-org-table--overlay-at (point)))
    (let ((this-command 'romacs-mode-menu)) (run-hooks 'pre-command-hook))
    (should-not romacs-org-table--editing)
    (romacs-org-table-toggle-raw)
    (should romacs-org-table--editing)
    (should-not (org-table-display-tests--on "| a" (selected-window)))))

(ert-deftest org-table-display-split-renders-both-halves ()
  "RET at a row's start splits a raw table; leaving renders both parts."
  (org-table-display-tests--with "| a | b |\n| c | d |\n\nprose\n"
    (search-forward "| c")
    (beginning-of-line)
    (let ((this-command 'org-return))
      (run-hooks 'pre-command-hook)
      (org-return)
      (run-hooks 'post-command-hook))
    (should (equal (buffer-substring-no-properties 1 21) "| a | b |\n\n| c | d |"))
    (should romacs-org-table--editing)
    (search-forward "prose")
    (org-table-display-tests--command)
    (should-not romacs-org-table--editing)
    (should (org-table-display-tests--on "| a" (selected-window)))
    (should (org-table-display-tests--on "| c" (selected-window)))))

(ert-deftest org-table-display-table-in-block-stays-raw ()
  "A table inside a `#+begin_' block is never rendered."
  (org-table-display-tests--with "#+begin_example\n| a | b |\n#+end_example\nprose\n"
    (should-not (org-table-display-tests--ovs))
    (search-forward "| a")
    (insert "z")
    (search-forward "prose")
    (org-table-display-tests--command)
    (should-not (org-table-display-tests--ovs))))

;; Review r1: a table merged into the raw one goes raw too.
(ert-deftest org-table-display-merged-table-goes-raw ()
  "Joining the next table to a raw one clears the joined rows."
  (org-table-display-tests--with "| a |\n\n| b |\n"
    (end-of-line)
    (romacs-org-table-toggle-raw)
    (delete-char 1)
    (should (equal (buffer-substring-no-properties 1 (point-max)) "| a |\n| b |\n"))
    (should-not (org-table-display-tests--on "| b" (selected-window)))))

;; A raw table's neighbour is no part of it, however the point gets there.
(ert-deftest org-table-display-typing-leaves-the-next-table-rendered ()
  "Typing in one table never opens the next, and typing there closes the first."
  (org-table-display-tests--with "| a |\n| b |\n\n| c |\n\nprose\n"
    (let ((type (lambda (text)
                  (search-forward text)
                  (let ((this-command 'org-self-insert-command))
                    (run-hooks 'pre-command-hook)
                    (insert "Z")
                    (run-hooks 'post-command-hook)))))
      (funcall type "| a")
      (should (equal (marker-position (cdr romacs-org-table--editing)) 13))
      (should (org-table-display-tests--on "| c" (selected-window)))
      (goto-char (point-min))
      (search-forward "| c")
      ;; No command moved there: the change itself finds another table raw.
      (insert "Z")
      (should (equal (marker-position (car romacs-org-table--editing)) 15))
      (should (timerp romacs-org-table--refresh-timer))
      (cancel-timer romacs-org-table--refresh-timer)
      (romacs-org-table-refresh)
      (should (org-table-display-tests--on "| aZ" (selected-window)))
      (should-not (org-table-display-tests--on "| cZ" (selected-window))))))

(ert-deftest org-table-display-typing-reads-no-more-of-a-longer-table ()
  "A key in a raw table reads the lines around it, not the table."
  (cl-flet ((lines-read (rows)
              (org-table-display-tests--with (apply #'concat (make-list rows "| cell | 12 |\n"))
                (forward-line (/ rows 2))
                (search-forward "cell")
                (let ((count 0) (read (symbol-function 'looking-at-p))
                      (type (lambda ()
                              (let ((this-command 'org-self-insert-command))
                                (run-hooks 'pre-command-hook)
                                (insert "x")
                                (run-hooks 'post-command-hook)))))
                  (funcall type)
                  (cl-letf (((symbol-function 'looking-at-p)
                             (lambda (&rest args) (setq count (1+ count)) (apply read args))))
                    (funcall type)
                    (funcall type))
                  (should romacs-org-table--editing)
                  count))))
    (let ((short (lines-read 20)))
      (should (> short 0))
      (should (= short (lines-read 400))))))

;; Review r1: narrowing never cuts a raw table short.
(ert-deftest org-table-display-raw-while-narrowed ()
  "Opening a table raw inside a narrowing opens all of it."
  (org-table-display-tests--with "| a |\n| b |\n| c |\n"
    (forward-line 1)
    (narrow-to-region (point) (line-end-position))
    (romacs-org-table-toggle-raw)
    (widen)
    (should-not (org-table-display-tests--ovs))))

;; Review r1: an idle refresh runs while another table is raw.
(ert-deftest org-table-display-refresh-while-another-table-is-raw ()
  "An edit elsewhere re-fits its table though another one stays raw."
  (org-table-display-tests--with "| a |\n\nprose\n\n| b |\n"
    (romacs-org-table-toggle-raw)
    (search-forward "| b")
    (let ((inhibit-read-only t))
      (save-selected-window
        (with-selected-window (split-window-below)
          (switch-to-buffer (get-buffer-create "*scratch*"))
          (with-current-buffer (window-buffer (previous-window))
            (insert "Z")))))
    (let ((timer romacs-org-table--refresh-timer))
      (should (timerp timer))
      (apply (timer--function timer) (timer--args timer))
      (cancel-timer timer))
    (should romacs-org-table--editing)
    (should-not (org-table-display-tests--on "| a" (selected-window)))
    (should (string-match-p "bZ" (overlay-get (org-table-display-tests--on "| bZ" (selected-window))
                                              'display)))))

;; Review r1: deleting a fence's `#' re-fits the table it enclosed.
(ert-deftest org-table-display-broken-fence-arms-refresh ()
  "Deleting one character of a block fence arms a refresh."
  (org-table-display-tests--with "#+begin_example\n| a |\n#+end_example\n"
    (delete-char 1)
    (should (timerp romacs-org-table--refresh-timer))
    (cancel-timer romacs-org-table--refresh-timer)))

;; Review r2: a narrowing inside a cell keeps the table raw while typing.
(ert-deftest org-table-display-typing-in-a-narrowed-cell-stays-raw ()
  "Typing inside a cell narrowed to keeps the table raw."
  (org-table-display-tests--with "| abc | d |\n\nprose\n"
    (search-forward "ab")
    (narrow-to-region (point) (+ (point) 1))
    (let ((this-command 'org-self-insert-command)) (run-hooks 'pre-command-hook))
    (insert "Z")
    (run-hooks 'post-command-hook)
    (widen)
    (should romacs-org-table--editing)
    (should-not (org-table-display-tests--ovs))))

;; Review r2: deleting a table's only pipe in a sibling re-fits the base.
(ert-deftest org-table-display-sibling-deletion-arms-base-refresh ()
  "Any deletion in an indirect buffer re-fits the buffers sharing its text."
  (org-table-display-tests--with "| abc\n"
    (let* ((base (current-buffer))
           (clone (clone-indirect-buffer "otd-clone2.org" nil)))
      (unwind-protect
          (progn
            (with-current-buffer clone
              (goto-char (point-min))
              (delete-char 1))
            (let ((timer (buffer-local-value 'romacs-org-table--refresh-timer base)))
              (should (timerp timer))
              (apply (timer--function timer) (timer--args timer))
              (cancel-timer timer))
            (should-not (org-table-display-tests--ovs)))
        (with-current-buffer clone (org-table-display--teardown))
        (kill-buffer clone)))))

(ert-deftest org-table-display-deletion-visits-only-indirect-buffers ()
  "Deleting prose looks at no unrelated buffer, and still finds a clone."
  (org-table-display-tests--with "prose\n\n| abc\n"
    (let ((base (current-buffer)) (others nil) (visits 0) (clone nil))
      (unwind-protect
          (cl-flet ((delete-a-letter ()
                      (setq visits 0)
                      (cl-letf* ((live (symbol-function 'buffer-live-p))
                                 ((symbol-function 'buffer-live-p)
                                  (lambda (b) (setq visits (1+ visits)) (funcall live b))))
                        (goto-char (point-min))
                        (delete-char 1))
                      visits))
            (dotimes (_ 20)
              (push (generate-new-buffer "otd-other.org") others)
              (with-current-buffer (car others)
                (setq-local org-display--active t)
                (org-table-display--setup)))
            (should (= (delete-a-letter) 0))
            (setq clone (clone-indirect-buffer "otd-clone3.org" nil))
            (should (equal (romacs-org-table--siblings) (list clone)))
            (should (equal (with-current-buffer clone (romacs-org-table--siblings)) (list base)))
            (should (<= 1 (delete-a-letter) 4))
            (should (timerp (buffer-local-value 'romacs-org-table--refresh-timer clone)))
            (with-current-buffer clone (org-table-display--teardown))
            (should-not romacs-org-table--indirects)
            (should-not (romacs-org-table--siblings)))
        (dolist (b (cons clone others))
          (when (buffer-live-p b)
            (with-current-buffer b (org-table-display--teardown))
            (kill-buffer b)))))))

;;;; Text, undo and lifecycle

(ert-deftest org-table-display-leaves-text-and-undo-alone ()
  "Setup, fitting, fontifying and teardown never touch text, the modified
flag or undo."
  (org-table-display-tests--with org-table-display-tests--wide
    (org-table-display--teardown)
    (should (listp buffer-undo-list))
    (set-buffer-modified-p nil)
    (let ((tick (buffer-chars-modified-tick)) (mod (buffer-modified-tick))
          (undo buffer-undo-list) (text (buffer-string)))
      (org-table-display--setup)
      (split-window-right)
      (romacs-org-table--windows-changed nil)
      (romacs-org-table-refresh)
      (should (= mod (buffer-modified-tick)))
      ;; Faces bump `buffer-modified-tick', as font-lock's do; nothing else.
      (org-table-display--fontify (point-min) (point-max))
      (org-table-display--teardown)
      (should-not (buffer-modified-p))
      (should (= tick (buffer-chars-modified-tick)))
      (should (eq undo buffer-undo-list))
      (should (equal text (buffer-string))))))

(ert-deftest org-table-display-teardown-removes-everything ()
  "Teardown drops overlays, hooks, the registry entry and the face remap."
  (org-table-display-tests--with "| a | b |\n"
    (should (memq (current-buffer) romacs-org-table--buffers))
    (should romacs-org-table--raw-remap)
    (org-table-display--teardown)
    (should-not (org-table-display-tests--ovs))
    (should-not (memq (current-buffer) romacs-org-table--buffers))
    (should-not romacs-org-table--raw-remap)
    (should-not (memq #'romacs-org-table--post-command post-command-hook))
    (should-not (memq #'romacs-org-table--schedule-refresh after-change-functions))
    (unless romacs-org-table--buffers
      (should-not (memq #'romacs-org-table--windows-changed
                        (default-value 'window-state-change-functions))))))

(ert-deftest org-table-display-inactive-renders-nothing ()
  "Without `org-display--active' a refresh or sync renders nothing."
  (org-table-display-tests--with "| a | b |\n"
    (setq-local org-display--active nil)
    (romacs-org-table--clear)
    (romacs-org-table-refresh)
    (split-window-below)
    (romacs-org-table--windows-changed nil)
    (should-not (org-table-display-tests--ovs))))

(ert-deftest org-table-display-fontify-quiets-pipes ()
  "Raw pipes and rules take the rule face; cell text keeps its own."
  (with-temp-buffer
    (insert "| a | b |\n|---+---|\nprose | here\n")
    (org-table-display--fontify (point-min) (point-max))
    (should (eq (get-text-property 1 'face) 'romacs-ui-rule-label))
    (should-not (get-text-property 3 'face))
    (should (eq (get-text-property 15 'face) 'romacs-ui-rule-label))
    (should-not (get-text-property (- (point-max) 7) 'face))))

;;;; Rendering

(ert-deftest org-table-display-solves-fitting-and-overflowing-widths ()
  "Fitting tables keep natural widths; wide ones wrap overflowing columns."
  (should (equal (romacs-org-table-solve-widths '(10 12 15) '(10 12 15) 80) '(10 12 15)))
  (should (= (romacs-org-table--span (romacs-org-table-solve-widths '(13 5 7 6 9) '(7 4 3 3 6) 44)) 44))
  (let ((fitted (romacs-org-table-solve-widths '(28 54 55) '(16 6 41) 108)))
    (should (<= (apply #'+ fitted) 100))
    (should (= (nth 0 fitted) 28))
    (should (>= (nth 1 fitted) 18))
    (should (>= (nth 2 fitted) 35))))

(ert-deftest org-table-display-breaks-no-word-it-has-room-for ()
  "Columns are as wide as without their words, unless that would break one and
all of them fit.  Then none is narrower than its longest."
  (let ((prose "sow it thin and then move the best of it out in May"))
    (org-table-display-tests--with (format "| Strawberries | %s | %s |\n" prose prose)
      (split-window nil 40 'right)
      (romacs-org-table--sync)
      (should (string-search "Strawberries" (overlay-get (org-table-display-tests--on "Straw" (selected-window))
                                                         'display)))))
  (random "words")
  (dotimes (_ 300)
    (let* ((ncols (1+ (random 7))) (budget (+ 10 (random 120)))
           (words (cl-loop repeat ncols collect (1+ (random 20))))
           (natural (mapcar (lambda (word) (+ word (random 60))) words))
           (typical (mapcar (lambda (width) (1+ (random width))) natural))
           (loose (romacs-org-table-solve-widths natural typical budget))
           (widths (romacs-org-table-solve-widths natural typical budget words)))
      (ert-info ((format "%S" (list natural typical words budget)))
        (if (or (cl-every #'<= words loose)
                (> (+ (apply #'+ words) (romacs-org-table--overhead ncols)) budget))
            (should (equal widths loose))
          (should (= (apply #'+ widths) (apply #'+ loose)))
          (should (cl-every #'<= words widths))
          (should (cl-every #'<= widths natural))))))
  ;; What is over goes to the longer cells.
  (should (equal (romacs-org-table-solve-widths '(24 120 60) '(24 120 60) (+ 60 (romacs-org-table--overhead 3)) '(24 5 5))
                 '(24 24 12))))

(ert-deftest org-table-display-formats-inline-and-wraps-preserving-faces ()
  "Cells hide emphasis markers, prettify arrows, and keep faces when wrapped."
  (let* ((cell (romacs-org-table-format-cell "*Superior oblique* -> CN IV"))
         (lines (romacs-org-table-wrap-cell cell 12)))
    (should-not (string-match-p "\\*" cell))
    (should (string-match-p "→" cell))
    (should (eq (get-text-property 0 'face cell) 'bold))
    (should (cl-every (lambda (l) (<= (string-width l) 12)) lines))
    (should (eq (get-text-property 0 'face (car lines)) 'bold)))
  (should (equal (substring-no-properties (romacs-org-table-format-cell "CPU / GTK / X11 and a + b + c"))
                 "CPU / GTK / X11 and a + b + c")))

(ert-deftest org-table-display-aligns-numbers-and-folds-rules ()
  "Numeric columns stay aligned through highlighting and section breaks."
  (org-table-display-tests--with (concat "| Item | Count | Rate |\n|--+--+--|\n| A | 123 | -2.5% |\n"
                                         "| 2 | 4 | 8% |\n|--+--+--|\n| Total | 127 | |\n")
    (forward-line 3)
    (let ((ov (romacs-org-table--overlay-at (point))))
      (dolist (active '(nil t nil))
        (romacs-org-table--set-row-active ov active)
        (should (plist-get (cdr (overlay-get ov 'romacs-block)) :rule))
        (should (equal (overlay-get ov 'display) " 2           4      8% ")))
      (should (plist-get (overlay-get ov 'romacs-org-table-meta) :ruled)))
    (forward-line 1)
    (should (overlay-get (romacs-org-table--overlay-at (point)) 'invisible))
    (goto-char (point-min))
    (should (plist-get (cdr (overlay-get (romacs-org-table--overlay-at (point)) 'romacs-block)) :rule))
    (should (eq (plist-get (overlay-get (romacs-org-table--overlay-at (point)) 'romacs-org-table-meta) :kind)
                'header))))

(ert-deftest org-table-display-columns-align-without-grid-lines ()
  "Columns stay aligned with and without indentation, without vertical rules."
  (dolist (indent '("" "    "))
    (org-table-display-tests--with (replace-regexp-in-string "^|" (concat indent "|") "| Item | Count | Of |\n|--+--+--|\n| Apple -> pear | 7 | x |\n")
      (forward-line 2)
      (let* ((ov (romacs-org-table--overlay-at (point))) (row (overlay-get ov 'display))
             (columns (mapcar #'car (plist-get (cdr (overlay-get ov 'romacs-block)) :columns))))
        ;; An arrow is given two columns, for a font that draws it wider.
        (should (equal row (concat indent " Apple → pear       7   x  ")))
        (should-not columns)
        ;; What follows a cell ends at the next one's start, however wide it is.
        (should (equal (cl-loop for at from 0 below (length row)
                                for space = (get-text-property at 'display row)
                                when (and space (not (equal space (and (> at 0) (get-text-property (1- at) 'display row)))))
                                collect (caadr (memq :align-to space)))
                       (mapcar (lambda (at) (+ at (length indent))) '(17 25 28)))))
      ;; Only the row at point gets a fill, without changing its text.
      (let* ((ov (romacs-org-table--overlay-at (point))) (text (overlay-get ov 'display)))
        (should-not (overlay-get ov 'romacs-block))
        (romacs-org-table--set-row-active ov t)
        (should (eq (plist-get (cdr (overlay-get ov 'romacs-block)) :face) 'romacs-org-table-row-active))
        ;; As wide as over a rule, or it changes width as point goes there.
        (should (eq (plist-get (cdr (overlay-get ov 'romacs-block)) :extent) 'fit))
        (romacs-org-table--set-row-active ov nil)
        (should-not (overlay-get ov 'romacs-block))
        (should (eq text (overlay-get ov 'display)))))))

(provide 'org-table-display-tests)
;;; org-table-display-tests.el ends here
