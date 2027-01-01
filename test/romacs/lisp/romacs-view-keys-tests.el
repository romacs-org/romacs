;;; romacs-view-keys-tests.el --- Keys of a view  -*- lexical-binding: t; -*-

(require 'ert)
(require 'romacs-mode-menu)
(require 'compile)
(require 'dired)
(require 'help-mode)
(require 'proced)
(require 'replace)

(define-derived-mode romacs-view-keys-test-mode special-mode "View")
(define-derived-mode romacs-view-keys-test-help-mode help-mode "Child"
  (setq-local header-line-format "Columns"))

(ert-deftest romacs-view-keys-full-menu-beside-a-personal-menu ()
  (require 'vc-status)
  (with-temp-buffer
    (vc-status-mode)
    (use-local-map (copy-keymap (current-local-map)))
    (let ((romacs-mode-menu--modes (cons (make-hash-table) (cdr romacs-mode-menu--modes))))
      (romacs-mode-menu-register major-mode (define-keymap "z" #'ignore))
      (keymap-local-set "h" #'ignore)
      (keymap-local-set "H" #'vc-status-mode-map-popup)
      (should (equal (romacs-view-keys-after "" nil t) "H full menu · ? keys"))
      (keymap-local-unset "H")
      (should (equal (romacs-view-keys-after "" nil t) "? keys")))))

(ert-deftest romacs-view-keys-keep-an-early-menu-setting ()
  (dolist (setting '(nil ((ignore . "custom"))))
    (let ((romacs-view-keys-menu setting))
      (load "romacs-mode-menu" nil t)
      (should (equal romacs-view-keys-menu setting)))))

(ert-deftest romacs-view-keys-without-a-menu-reserve-no-action ()
  (let ((romacs-view-keys--modes (romacs-menu-registry-make)) (romacs-view-keys-menu nil))
    (with-temp-buffer
      (romacs-view-keys-test-mode)
      (local-set-key "m" #'dired-mark)
      (romacs-view-keys-register 'romacs-view-keys-test-mode '((dired-mark . "mark")))
      (dolist (line (list (romacs-view-keys--header)
                          (romacs-view-keys-after "" '((dired-mark . "mark")))))
        (should (string-search "mark" line))
        (should-not (text-property-not-all 0 (length line) 'romacs-pane-reserve nil line))))))

(ert-deftest romacs-view-keys-automatic-menu ()
  (with-temp-buffer
    (romacs-view-keys-test-mode)
    (let (menu)
      (should (eq (key-binding "?") 'romacs-mode-menu))
      (cl-letf (((symbol-function 'keymap-popup) (lambda (map) (setq menu map))))
        (call-interactively (key-binding "?")))
      (should (keymapp menu))
      (should (eq (lookup-key menu "q") 'quit-window)))
    (should (eq (key-binding "h") 'describe-mode))
    (use-local-map (copy-keymap (current-local-map)))
    (local-set-key "?" #'ignore)
    (should (eq (key-binding "?") 'ignore))))

(defun romacs-view-keys-tests--menu (mode)
  "What opens MODE's menu, by its own registration."
  (caar (last (let ((major-mode mode)) (romacs-view-keys--current)))))

(ert-deftest romacs-view-keys-question-mark-opens-every-menu ()
  "In a buffer of each mode with a menu or header keys, unless `?' is text there."
  (mapc #'require '(ibuffer proced bookmark xref debug info package vc-dir log-edit image-mode
                    romacs-browser-mode romacs-services-ui romacs-term-attention
                    romacs-agent-limits-view))
  (defvar use-vc-backend)
  (defvar image-mode-map)
  (let ((use-vc-backend 'Git)
        (others '((vc-dir-mode . vc-dir-toggle-hints)             ; Its only key.
                  (romacs-browser-mode . romacs-browser-send-key) ; The page's.
                  (romacs-term-mode . self-insert-command))))     ; The program's.
    (dolist (mode (mapcan #'hash-table-keys (list (car romacs-view-keys--modes) (cdr romacs-view-keys--modes)
                                                 (car romacs-mode-menu--modes) (cdr romacs-mode-menu--modes))))
      (when (fboundp mode)              ; Markdown's modes may not be installed.
        (with-temp-buffer
          (if (eq mode 'image-mode)     ; It needs a display.
              (progn (use-local-map image-mode-map) (setq buffer-read-only t))
            (delay-mode-hooks (funcall mode)))
          (ert-info ((symbol-name mode))
            (should (memq (key-binding "?")
                          (cond ((assq mode others) (list (alist-get mode others)))
                                ((or buffer-read-only (derived-mode-p 'special-mode))
                                 (list (or (romacs-view-keys-tests--menu mode)
                                           'romacs-mode-menu)))
                                (t '(self-insert-command org-self-insert-command)))))))))))

(ert-deftest romacs-view-keys-gnosis-menu-keys ()
  (require 'gnosis-dashboard)
  (require 'gnosis-study)
  (dolist (mode '(gnosis-dashboard-mode gnosis-study-mode))
    (with-temp-buffer
      (delay-mode-hooks (funcall mode))
      (should (string-suffix-p "? keys" (romacs-view-keys--header)))
      (use-local-map (copy-keymap (current-local-map)))
      (local-set-key "Z" (key-binding "?"))
      (local-set-key "?" #'ignore)
      (should (string-suffix-p "Z keys" (romacs-view-keys--header))))))

(ert-deftest romacs-view-keys-respect-local-header ()
  (with-temp-buffer
    (help-mode)
    (should header-line-format)
    (romacs-view-keys-test-help-mode)
    (should (equal header-line-format "Columns"))
    (let ((help-mode-hook (list (lambda () (setq-local header-line-format nil)))))
      (help-mode)
      (should-not header-line-format))
    (let ((saved (default-value 'header-line-format)))
      (unwind-protect
          (progn
            (setq-default header-line-format "Default")
            (help-mode)
            (should (equal header-line-format "Default"))
            (should-not (local-variable-p 'header-line-format)))
        (setq-default header-line-format saved)))))

(ert-deftest romacs-view-keys-standalone-line-fits-its-window ()
  (with-temp-buffer
    (dired-mode)
    (setq-local romacs-pane-header-return "C-c C-c back  ")
    (cl-letf (((symbol-function 'window-header-line-height) (lambda () 25)))
      (dolist (width '(32 41))
        (cl-letf (((symbol-function 'window-width) (lambda () width)))
          (let ((keys (romacs-view-keys--header)))
            (should (string-suffix-p "? keys" keys))
            (should (<= (string-width keys) width))
            (when (= width 41) (should (string-search "rename" keys)))))))))

(ert-deftest romacs-view-keys-lists-with-a-header-of-their-own-keep-the-menu ()
  "In a narrow window their other keys go first, and the menu's is there."
  (require 'recentf)
  (require 'romacs-authenticator)
  (require 'romacs-remote-ui)
  (require 'vc-review)
  (require 'vc-reflog)
  (require 'romacs-agent-history)
  (require 'vc-status)
  (dolist (view '((recentf-dialog-mode . "open") (romacs-authenticator-mode . "copy")
                  (romacs-remote-mode . "open") (vc-review-mode . "against")
                  (vc-log-graph-mode . "change") (vc-reflog-mode . "Reflog") (vc-change-mode . "reviewed")
                  (vc-status-mode . "harbor") (romacs-agent-history-mode . "resumes")))
    (with-temp-buffer
      (funcall (car view))
      (cl-letf (((symbol-function 'window-header-line-height) (lambda (&rest _) 25))
                ((symbol-function 'window-width) (lambda (&rest _) 42)))
        (when (eq (car view) 'romacs-agent-history-mode)
          (setq romacs-agent-log--session
                (romacs-agent--make :id "tides" :harness 'claude :state 'history
                                    :tools (make-hash-table :test #'equal) :streamed (make-hash-table :test #'equal)))
          (romacs-agent-log--header-show))
        (when (eq (car view) 'vc-status-mode)
          (setq vc-change--change (vc-change--make :root "/tmp/harbor/" :backend-name 'Git))
          (vc-status--show-header-line))
        (let ((line (if (stringp header-line-format) header-line-format
                      (funcall (seq-find #'functionp (flatten-tree header-line-format))))))
          (ert-info ((symbol-name (car view)))
            (while (and (> (string-width line) 42) (get-text-property 0 'romacs-header-narrower line))
              (setq line (get-text-property 0 'romacs-header-narrower line)))
            (should (string-search (cdr view) line))
            (should (string-suffix-p "? keys" line))
            (should (<= (string-width line) 42))))))))

(ert-deftest romacs-view-keys-reserve-menu-beside-a-long-prefix ()
  (mapc #'require '(vc-review vc-log-graph vc-reflog))
  (dolist (view '((vc-review-mode vc-review--root vc-review--header)
                  (vc-log-graph-mode vc-log-graph--title vc-log-graph--header)
                  (vc-reflog-mode vc-reflog--ref vc-reflog--header)))
    (with-temp-buffer
      (funcall (car view))
      (set (make-local-variable (cadr view)) (concat "/tmp/" (make-string 120 ?x)))
      (cl-letf (((symbol-function 'window-width) (lambda (&rest _) 20)))
        (let ((line (funcall (nth 2 view))))
          (ert-info ((symbol-name (car view)))
            (while (and (> (string-width line) 20) (get-text-property 0 'romacs-header-narrower line))
              (setq line (get-text-property 0 'romacs-header-narrower line)))
            (should (string-suffix-p "? keys" line))
            (should (get-text-property (- (length line) 6) 'romacs-pane-reserve line))))))))

(defun romacs-view-keys-tests--fit (line room)
  "Select the first form of LINE that fits in ROOM beside a pane name."
  (while (and (> (string-width line) room) (get-text-property 0 'romacs-header-narrower line))
    (setq line (get-text-property 0 'romacs-header-narrower line)))
  (substring-no-properties line))

(ert-deftest romacs-view-keys-status-keeps-visit-before-branch ()
  (require 'vc-status)
  (with-temp-buffer
    (vc-status-mode)
    (setq vc-change--change (vc-change--make :root "/tmp/other/Seminar/" :backend-name 'Git)
          vc-status--data '(:branch "course-notes" :files ((:file "x" :section unstaged :added 10 :deleted 3))))
    (let ((line (vc-status--header-line)))
      (cl-loop for room from 20 to 120 do
               (let ((text (romacs-view-keys-tests--fit line room)))
                 (ert-info ((format "%d: %s" room text))
                   (should (string-search "Seminar" text))
                   (should (string-suffix-p "? keys" text))
                   (when (>= room 35) (should (string-search "RET visit" text)))
                   (when (= room 35) (should-not (string-search "course-notes" text)))
                   (when (string-search "  1 file" text) (should (string-search "/tmp/other/" text)))
                   (when (string-search "/tmp/other/" text) (should (string-search "s stage" text)))
                   (when (string-search "s stage" text) (should (string-search "course-notes" text)))))))))

(ert-deftest romacs-view-keys-status-shortens-a-long-branch-after-visit ()
  (require 'vc-status)
  (with-temp-buffer
    (vc-status-mode)
    (setq vc-change--change (vc-change--make :root "/tmp/Seminar/" :backend-name 'Git)
          vc-status--data '(:branch "σημειώσεις-μαθήματος-δοκιμαστικό-τέλος"))
    (let ((line (vc-status--header-line)))
      (dolist (room (list (- 80 26 2) 60))
        (let ((text (romacs-view-keys-tests--fit line room)))
          (should (<= (string-width text) room))
          (if (= room 60) (should (string-match-p "σημ.*….*έλος" text))
            (should-not (string-search "…" text)))
          (should (string-suffix-p "RET visit · ? keys" text)))))))

(ert-deftest romacs-view-keys-log-filter-survives-a-long-pane-name ()
  (require 'vc-log-graph)
  (require 'romacs-pane-header)
  (save-window-excursion
    (delete-other-windows)
    (split-window-right 60)
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (vc-log-graph-mode)
      (setq vc-log-graph--title "main..course-notes/worked-examples"
            vc-log-graph--scope '(:author "Thanos" :since "2026-01-01"))
      (rename-buffer (vc-log-graph--buffer-name "~/Seminar/" vc-log-graph--title) t)
      ;; The batch bar gives us the tab alone. Check the room beside it
      ;; and the final form, which embed.rs uses even when none fits.
      (let* ((romacs-pane-header-segments '(tab))
             (room (- (window-total-width) (string-width (romacs--pane-header-text)) 2))
             (romacs-icons--font t)
             (mark (vc-icon 'filter)))
        (should (< 0 room 30))
        (dolist (state '(to-end done running failed))
          (setq vc-log-graph--to-end (eq state 'to-end)
                vc-log-graph--feed (pcase state
                                     ((or 'running 'to-end) (vc-log-graph--feed-make))
                                     ('failed (vc-log-graph--feed-make :count 3 :done t :error "failed"))))
          (run-hook-with-args 'pre-redisplay-functions nil)
          (dolist (width (list room 0))
            (let ((text (romacs-view-keys-tests--fit header-line-format width)))
              (should (string-search (concat mark "  ") text))
              (should (string-suffix-p "? keys" text))
              (when (eq state 'to-end) (should (string-search "lines read" text)))
              (when (eq state 'failed) (should (string-search "failed" text)))
              (when (eq state 'running) (should (string-search "..." text))))))
        (let ((romacs-icons-mode nil))
          (run-hook-with-args 'pre-redisplay-functions nil)
          (should (string-search "[F]" (romacs-view-keys-tests--fit header-line-format 0)))
          (should (string-search "author: Thanos" header-line-format))
          (should-not (string-search "filtered" header-line-format)))
        (setq vc-log-graph--scope nil)
        (run-hook-with-args 'pre-redisplay-functions nil)
        (should-not (string-search mark header-line-format))))))

(ert-deftest romacs-view-keys-log-shows-filter-values-before-the-range ()
  (require 'vc-log-graph)
  (with-temp-buffer
    (vc-log-graph-mode)
    (setq vc-log-graph--title "main..course-notes/worked-examples")
    ;; At 100 columns the long tab takes 48, with two more for the gap.
    (let ((room (- 100 48 2)) (romacs-icons--font t))
      (dolist (case '(((:author "Thanos" :since "2026-01-01") "Thanos" "since 2026-01-01")
                      ((:file "notes/Lecture.org") "Lecture.org")
                      ((:file "notes/Lecture.org" :author "Study group" :since "2026-01-01") "Lecture.org")))
        (setq vc-log-graph--scope (car case))
        (run-hook-with-args 'pre-redisplay-functions nil)
        (let ((text (romacs-view-keys-tests--fit header-line-format room)))
          (dolist (value (cdr case)) (should (string-search value text)))
          (should-not (string-search "main.." text))
          (should (string-suffix-p "RET change · ? keys" text)))))))

(ert-deftest romacs-view-keys-log-marks-only-a-path-added-to-the-original-scope ()
  (require 'vc-log-graph)
  (with-temp-buffer
    (vc-log-graph-mode)
    (let ((romacs-icons-mode nil) (revert-buffer-function #'ignore))
      (dolist (base '(nil (:file "a.el")))
        (setq vc-log-graph--base-scope base vc-log-graph--scope base)
        (should-not (string-search "[F]" (vc-log-graph--header)))
        (vc-log-filter--apply :file "b.el")
        (should (string-search "[F]" (vc-log-graph--header)))
        (vc-log-filter-clear)
        (should (equal vc-log-graph--scope base))
        (should-not (string-search "[F]" (vc-log-graph--header)))))))

(ert-deftest romacs-view-keys-log-keeps-failure-before-filter-before-title ()
  (require 'vc-log-graph)
  (with-temp-buffer
    (vc-log-graph-mode)
    (setq vc-log-graph--title "main..course-notes/worked-examples-for-chapter-05"
          vc-log-graph--scope '(:grep "fix")
          vc-log-graph--feed (vc-log-graph--feed-make :count 3 :done t :error "read failed"))
    (let* ((line (vc-log-graph--header))
           (small (romacs-view-keys-tests--fit line 31))
           (medium (romacs-view-keys-tests--fit line 43)))
      (should (string-search "failed  RET change · ? keys" small))
      (let ((i (string-search (vc-icon 'filter) line)))
        (should (memq 'default (ensure-list (get-text-property i 'face line)))))
      (should (string-search "msg: fix" medium))
      (should (string-search (concat (vc-icon 'filter) "  failed") medium))
      (should (string-suffix-p "RET change · ? keys" medium)))
    (setq vc-log-graph--feed nil)
    (let ((text (romacs-view-keys-tests--fit (vc-log-graph--header) 35)))
      (should (string-search "msg: fix" text))
      (should (string-suffix-p "RET change · ? keys" text)))))

(ert-deftest romacs-view-keys-log-shortens-its-branch-before-losing-change ()
  (require 'vc-log-graph)
  (with-temp-buffer
    (vc-log-graph-mode)
    (setq vc-log-graph--title "main..course-notes/worked-examples-for-chapter-05")
    (run-hook-with-args 'pre-redisplay-functions nil)
    (let ((line header-line-format))
      (should (string-search "chapter-05" line))
      (dolist (room (list (- 80 38 2) 56))
        (let ((text (romacs-view-keys-tests--fit line room)))
          (should (<= (string-width text) room))
          (should (string-suffix-p "RET change · ? keys" text))
          (if (= room 56) (should (string-search "course" text))
            (should-not (string-search "…" text))))))
    (use-local-map (copy-keymap (current-local-map)))
    (keymap-local-unset "RET")
    (keymap-local-set "v" #'vc-log-graph-show-commit)
    (run-hook-with-args 'pre-redisplay-functions nil)
    (should (string-suffix-p "v change · ? keys" (romacs-view-keys-tests--fit header-line-format 35)))))

(ert-deftest romacs-view-keys-review-keeps-change-before-the-path ()
  (require 'vc-review)
  (with-temp-buffer
    (vc-review-mode)
    (setq vc-review--root "/tmp/other/Seminar/" vc-review--trunk "main" vc-review--tally '(5 1 3))
    (run-hook-with-args 'pre-redisplay-functions nil)
    (let* ((line header-line-format)
           (short (romacs-view-keys-tests--fit line 39)))
      (should (string-search "Seminar" line))
      (should-not (string-search "Seminar" short))
      (should (string-suffix-p "RET change · ? keys" short)))))

(ert-deftest romacs-view-keys-status-stage-needs-files ()
  (require 'vc-status)
  (with-temp-buffer
    (vc-status-mode)
    (dolist (section '(nil staged untracked unstaged conflict))
      (setq vc-status--data (list :branch "main" :files (and section (list (list :file "x" :section section)))))
      (should (eq (not (null (string-search "s stage" (vc-status--header-line))))
                  (not (memq section '(nil staged))))))))

(ert-deftest romacs-view-keys-status-refresh-in-another-window ()
  (require 'vc-status)
  (save-window-excursion
    (delete-other-windows)
    (with-temp-buffer
      (vc-status-mode)
      (setq vc-status--data '(:branch "main" :files ((:file "x" :section unstaged))))
      (set-window-buffer (split-window-right 25) (current-buffer))
      (vc-status--show-header-line)
      (should (string-search "s stage" header-line-format))
      (should (string-search "s stage" (romacs-view-keys-after "Working tree · " '((vc-status-stage . "stage"))))))))

(ert-deftest romacs-view-keys-percent-in-a-live-binding ()
  (require 'vc-status)
  (with-temp-buffer
    (vc-status-mode)
    (use-local-map (copy-keymap (current-local-map)))
    (keymap-local-unset "s")
    (keymap-local-set "%" #'vc-status-stage)
    (setq vc-status--data '(:branch "main" :files ((:file "x" :section unstaged))))
    (should (string-suffix-p " · %% stage · ? keys" (vc-status--header-line)))))

(ert-deftest romacs-view-keys-status-follows-stage-binding ()
  (require 'vc-status)
  (with-temp-buffer
    (vc-status-mode)
    (use-local-map (copy-keymap (current-local-map)))
    (setq vc-status--data '(:branch "main" :files ((:file "x" :section unstaged))))
    (vc-status--show-header-line)
    (should (string-search "s stage" header-line-format))
    (keymap-local-unset "s")
    (keymap-local-set "v" #'vc-status-stage)
    (run-hook-with-args 'pre-redisplay-functions nil)
    (should (string-search "v stage" header-line-format))))

(ert-deftest romacs-view-keys-compile-actions-follow-output ()
  (with-temp-buffer
    (compilation-mode)
    (let ((proc (make-pipe-process :name "build" :buffer (current-buffer)
                                   :sentinel #'ignore :noquery t)))
      (unwind-protect
          (progn
            (should-not (string-search "open" (romacs-view-keys--header)))
            (should (string-search "C-c C-k stop" (romacs-view-keys--header)))
            (compilation-filter proc "main.c:4:2: warning: missing return\n")
            (should (string-search "open" (romacs-view-keys--header))))
        (delete-process proc))
      (should-not (string-search "stop" (romacs-view-keys--header)))
      (should (string-search "again" (romacs-view-keys--header))))))

(ert-deftest romacs-view-keys-grep-needs-a-match-to-edit ()
  (require 'grep)
  (with-temp-buffer
    (grep-mode)
    (should-not (string-search "edit" (romacs-view-keys--header)))
    (let ((inhibit-read-only t))
      (insert "main.c:4:return 0;\n")
      (compilation--ensure-parse (point-max)))
    (should (string-search "edit" (romacs-view-keys--header)))))

(ert-deftest romacs-view-keys-gives-embedded-header-all-build-segments ()
  ;; The renderer needs all the counts and keys to fit the actual tab.
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (compilation-mode)
      (let ((noninteractive nil) (compilation--start-time (float-time)) (inhibit-read-only t))
        (insert "main.c:4:2: error: missing return\nmain.c:5:2: warning: unused\n")
        (compilation-handle-exit 'exit 1 "failed")
        (setq-local romacs-pane-header-return "C-c C-c back  ")
        (cl-letf (((symbol-function 'window-width) (lambda (&rest _) 31))
                  ((symbol-function 'window-header-line-height) (lambda () 0)))
          (should (equal (format-mode-line mode-line-process) "failed · 1 error · 1 warning"))
          (let ((hints (format-mode-line header-line-format)))
            (should (string-search "open" hints))
            (should (string-search "again" hints))
            (should (string-suffix-p "? keys" hints))
            (let ((raw (romacs-view-keys--header)))
              (should-not (get-text-property 0 'romacs-pane-reserve raw))
              (should (get-text-property (string-search "? keys" raw) 'romacs-pane-reserve raw)))
            (should (eq (get-text-property 0 'face hints) 'help-key-binding))))))))

(ert-deftest romacs-view-keys-registered-commands-have-keys ()
  (dolist (library '(gnosis-dashboard gnosis-dashboard-nodes gnosis-study package grep ibuffer bookmark flymake romacs-problems-list xref replace debug romacs-services-ui
                     romacs-term-attention romacs-agent-limits-view))
    (require library))
  (should-not (hash-table-empty-p (cdr romacs-view-keys--modes)))
  (let ((was-on romacs-mode-menu-mode) next-error-last-buffer)
    (unwind-protect
        (progn
          (romacs-mode-menu-mode 1)
          (dolist (mode (mapcan #'hash-table-keys (list (car romacs-view-keys--modes) (cdr romacs-view-keys--modes))))
            (with-temp-buffer
              (funcall mode)
              (dolist (spec (romacs-view-keys--current))
                (ert-info ((format "%s in %s" (car spec) major-mode))
                  (should (romacs-key-hint-key (car spec))))))))
      (romacs-mode-menu-mode (if was-on 1 -1)))))

(ert-deftest romacs-view-keys-registered-first-stay-after-the-view-loads ()
  (require 'romacs-services-ui)
  (let ((romacs-view-keys--modes (romacs-menu-registry-make)))
    (romacs-view-keys-register 'romacs-services-mode '((romacs-services-close . "hang up")))
    (load "romacs-services-ui" nil t)
    (with-temp-buffer
      (romacs-services-mode)
      (should (equal (cdar (romacs-view-keys--current)) "hang up")))))

;; Red when a hint is settled as it is registered, or its view keeps the old ones.
(ert-deftest romacs-view-keys-show-what-is-registered-now ()
  (require 'ibuffer)
  (let ((menu romacs-view-keys-menu) (romacs-view-keys--modes (romacs-menu-registry-make)) (romacs-view-keys-menu nil))
    (romacs-view-keys-register 'ibuffer-mode '((ibuffer-visit-buffer . "board")))
    (setq romacs-view-keys-menu menu)
    (with-temp-buffer
      (ibuffer-mode)
      (romacs-view-keys--columns)
      (should (string-search "board" romacs-view-keys-first))
      (should (string-search "? keys" romacs-view-keys-help))
      (with-temp-buffer (romacs-view-keys-register 'ibuffer-mode '((ibuffer-visit-buffer . "embark"))))
      (romacs-view-keys--columns)
      (should (string-search "embark" romacs-view-keys-first)))))

;; Red when only a view opened after shows what is registered for it or its parent.
(ert-deftest romacs-view-keys-reach-open-views ()
  (let ((romacs-view-keys--modes (romacs-menu-registry-make)) (map (make-sparse-keymap)))
    (keymap-set map "o" #'next-line)
    (dolist (mode '(special-mode help-mode))
      (dolist (header '(nil "Mine"))
        (with-temp-buffer
          (setq major-mode 'help-mode)
          (use-local-map map)
          (when header (setq-local header-line-format header))
          (with-temp-buffer (romacs-view-keys-register mode '((next-line . "tide"))))
          (if header (should (equal header-line-format "Mine"))
            (should (string-search "tide" (or (romacs-view-keys--header) "")))
            (should (local-variable-p 'header-line-format))))
        (remhash mode (car romacs-view-keys--modes))))
    (with-temp-buffer
      (setq major-mode 'text-mode)
      (with-temp-buffer (romacs-view-keys-register 'special-mode '((next-line . "tide"))))
      (should-not (local-variable-p 'header-line-format)))))

(ert-deftest romacs-view-keys-table-actions ()
  (mapc #'require '(romacs-pane-header gnosis-dashboard gnosis-dashboard-nodes package))
  (pcase-dolist (`(,mode ,first ,second)
                 '((gnosis-dashboard-mode "r review" "s study")
                   (gnosis-dashboard-nodes-mode "RET visit" "f links")
                   (package-menu-mode "RET open" "i mark")))
    (with-temp-buffer
      (funcall mode)
      (run-hook-with-args 'pre-redisplay-functions nil)
      (ert-info ((symbol-name mode))
        (should (string-search first romacs-view-keys-first))
        (should (string-search second romacs-view-keys-second))
        (should (string-search "? keys" romacs-view-keys-help))
        (when (eq mode 'package-menu-mode)
          (should (string-search "x execute" romacs-view-keys-third)))))))

(ert-deftest romacs-view-keys-column-menus ()
  (dolist (lib '(romacs-pane-header bookmark flymake romacs-problems-list)) (require lib))
  (dolist (mode '(proced-mode bookmark-bmenu-mode flymake-project-diagnostics-mode))
    (with-temp-buffer
      (funcall mode)
      (run-hook-with-args 'pre-redisplay-functions nil)
      (should romacs-view-keys-first)
      (should (string-search "? keys" romacs-view-keys-help))
      (let* ((map (romacs-mode-menu--target-keymap (romacs-mode-menu--registered-major)))
             (rows (keymap-popup--collect-descriptions map)))
        (should rows)
        ;; An unbound annotation disappears when the popup resolves keys.
        (dolist (entry (keymap-popup--flatten-with-groups rows))
          (should (commandp (plist-get entry :command))))))))

(defun romacs-view-keys-tests--check-failure (log fail)
  (let (menu)
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-mode-menu) (lambda () (setq menu t))))
          (funcall fail)
          (call-interactively (key-binding "?"))
          (should (get-buffer-window log))
          (should-not menu)
          (call-interactively (key-binding "?"))
          (should menu))
      (when (get-buffer log) (kill-buffer log)))))

(ert-deftest romacs-view-keys-dired-shows-new-failures-once ()
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (dired-mode)
      (should (string-search "? keys" (romacs-view-keys--header)))
      (let ((dired-log-buffer (generate-new-buffer-name "*Dired test log*")))
        (romacs-view-keys-tests--check-failure
         dired-log-buffer (lambda () (dired-log-summary "Copy failed" nil)))))))

(ert-deftest romacs-view-keys-proced-shows-new-failures-once ()
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (proced-mode)
      (let ((proced-log-buffer (generate-new-buffer-name "*Proced test log*")))
        (romacs-view-keys-tests--check-failure
         proced-log-buffer (lambda () (proced-log-summary "TERM" "Permission denied")))))))

(ert-deftest romacs-view-keys-next-error-moves-the-results-box ()
  (save-window-excursion
    (delete-other-windows)
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (insert "hit one\ngap\nhit two\n")
      (let ((source (current-buffer)) next-error-last-buffer
            (results (generate-new-buffer "*View matches*")))
        (unwind-protect
            (progn
              (occur-1 "hit" 0 (list source) (buffer-name results))
              (next-error 1 t)
              (with-current-buffer results (romacs-list-highlight))
              (should (eq (window-buffer) source))
              (next-error 1)
              (should (= (line-number-at-pos) 3))
              (with-current-buffer results
                (let* ((window (get-buffer-window results))
                       (box (seq-find (lambda (ov) (overlay-get ov 'romacs-block))
                                      (overlays-in (point-min) (point-max)))))
                  (should box)
                  (should (= (line-number-at-pos (overlay-start box))
                             (line-number-at-pos (window-point window)))))))
          (kill-buffer results))))))

(provide 'romacs-view-keys-tests)
;;; romacs-view-keys-tests.el ends here
