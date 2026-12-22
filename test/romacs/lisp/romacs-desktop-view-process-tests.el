;;; romacs-desktop-view-process-tests.el --- Every view restored in another process  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; One process saves a session of vc views of a scratch repository and of
;; mail views and an agent board not read yet, as a session image and as a
;; desktop file.  A process for each, with none of the views' libraries
;; loaded, brings it back.  All have a private HOME: no mail, sessions or
;; repository of the user's is read, and mail requests are only noted.

;;; Code:

(require 'ert)
(require 'cl-lib)

(defconst romacs-desktop-view-process-tests--waiting
  '((romacs-mail-home-mode romacs-mail-home "*home*" home . "tag:inbox")
    (romacs-mail-search-mode romacs-mail-search "*search*" "tag:inbox" :filter "ann" :spot (3 0 0 0))
    (romacs-mail-tree-mode romacs-mail-tree "*tree*" (4 "m1@example.org") :query "ann" :filter nil :only nil :row "m2@example.org")
    (romacs-mail-show-mode romacs-mail-show "*show*" (7 "m1@example.org" nil) :terms nil)
    (romacs-agent-board-mode romacs-agent-board "*romacs-agents*" board :words ("parser") :settled nil))
  "Views saved before they were read: (MODE LIBRARY NAME . RECIPE).")

(defconst romacs-desktop-view-process-tests--common
  '(progn
     (require 'cl-lib)
     ;; Loaded, it runs tar to choose an option's default.
     (require 'dired)
     (defvar started nil "The commands run, and the mail requests made.")
     (dolist (fn '(make-process call-process process-file start-process make-network-process))
       (advice-add fn :before (lambda (&rest args) (push args started))))
     (defun view (mode)
       (seq-find (lambda (b) (eq (buffer-local-value 'major-mode b) mode)) (buffer-list)))
     (defun wait-for (done)
       (let ((end (+ (float-time) 20)))
         (while (and (not (funcall done)) (< (float-time) end))
           (accept-process-output nil 0.02)
           (when (fboundp 'romacs--timer-check) (romacs--timer-check)))
         (unless (funcall done) (error "Timed out"))))
     (defun text-has (buffer text)
       (lambda () (with-current-buffer buffer (string-search text (buffer-string)))))
     (defun say (tag value)
       (let ((print-escape-newlines t)) (princ (format "%s %S\n" tag value)))))
  "What each process defines first.")

(defconst romacs-desktop-view-process-tests--save
  '(progn
     (require 'warm-restart)
     (require 'desktop)
     (require 'vc-status)
     (require 'vc-log-graph)
     (let ((status (vc-status repo)) (change (vc-change-show repo "HEAD" :worktree)) (log (vc-log-graph-show repo nil)))
       (wait-for (text-has status "a.txt"))
       (wait-for (text-has change "a.txt"))
       (wait-for (text-has log "first")))
     (pcase-dolist (`(,mode ,library ,name . ,recipe) waiting)
       (require library)
       (let ((desktop-buffer-major-mode mode))
         (funcall (alist-get mode desktop-buffer-mode-handlers) nil name recipe)))
     (switch-to-buffer "*scratch*")
     (delete-other-windows)
     (warm-restart-write nil image)
     (let ((noninteractive nil)) (desktop-save desktop t))
     (say "SAVED" (file-exists-p image)))
  "Make the session and save it both ways.")

(defconst romacs-desktop-view-process-tests--check
  '(progn
     (say "RESTORED" (mapcar (lambda (mode)
                               (when-let* ((b (view mode)))
                                 (with-current-buffer b
                                   (list mode (buffer-name) (romacs-desktop-view-unseen-p) (romacs-desktop-view-save nil)))))
                             modes))
     (accept-process-output nil 0.1)
     (say "STARTED" started)
     (say "AGENTS" (featurep 'romacs-agent-board))
     (dolist (mode modes)
       (setq started nil)
       (when-let* ((b (view mode)))
         (set-window-buffer (selected-window) b)
         (romacs--run-window-change-functions)
         (with-current-buffer b
           (say "SHOWN" (list mode (romacs-desktop-view-unseen-p) (and started t)
                              (and (string-search " tries again." (buffer-string)) t))))))
     (wait-for (text-has (view 'vc-status-mode) "a.txt"))
     (wait-for (text-has (view 'vc-change-mode) "a.txt"))
     (wait-for (text-has (view 'vc-log-graph-mode) "first"))
     (say "BOARD" (with-current-buffer (view 'romacs-agent-board-mode)
                    (list (plist-get (romacs-agent-board--view) :words) (and (romacs-desktop-view-recipe) t))))
     (say "READ" t))
  "Say what came back, then show each view and say what it asked for.")

(defun romacs-desktop-view-process-tests--run (dir form)
  "Run FORM in a batch process whose HOME is DIR; its output."
  (let* ((script (make-temp-file (expand-file-name "script" dir) nil ".el"))
         (print-length nil) (print-level nil)
         (process-environment
          (append (mapcar (lambda (pair) (format "%s=%s" (car pair) (expand-file-name (cdr pair) dir)))
                          '(("HOME" . "") ("XDG_CONFIG_HOME" . "config") ("XDG_CACHE_HOME" . "cache") ("XDG_DATA_HOME" . "data")
                            ("XDG_STATE_HOME" . "state") ("XDG_RUNTIME_DIR" . "run") ("GIT_CONFIG_GLOBAL" . "gitconfig")))
                  '("GIT_CONFIG_NOSYSTEM=1" "DISPLAY" "WAYLAND_DISPLAY")
                  process-environment)))
    (with-temp-file script
      (insert ";;; -*- lexical-binding: t; -*-\n(defvar desktop-buffer-major-mode)\n")
      (prin1 `(setq load-path ',load-path repo ,(file-name-as-directory (expand-file-name "repo" dir))
                    image ,(expand-file-name "s.image" dir) desktop ,(expand-file-name "desktop" dir)
                    waiting ',romacs-desktop-view-process-tests--waiting
                    modes ',(append (mapcar #'car romacs-desktop-view-process-tests--waiting)
                                    '(vc-status-mode vc-change-mode vc-log-graph-mode)))
             (current-buffer))
      (prin1 romacs-desktop-view-process-tests--common (current-buffer))
      (prin1 form (current-buffer)))
    (with-temp-buffer
      (let* ((default-directory dir)
             (status (call-process (expand-file-name invocation-name invocation-directory) nil t nil "-Q" "--batch" "-l" script)))
        (unless (eql status 0) (error "Exit %s: %s" status (buffer-string)))
        (buffer-string)))))

(defun romacs-desktop-view-process-tests--said (output tag)
  "The values OUTPUT says for TAG, in order."
  (let ((start 0) (values-said nil))
    (while (string-match (concat "^" tag " \\(.*\\)$") output start)
      (setq start (match-end 0))
      (push (car (read-from-string (match-string 1 output))) values-said))
    (nreverse values-said)))

(defun romacs-desktop-view-process-tests--repo (dir)
  "Make DIR a repository of one commit with an edit."
  (make-directory dir t)
  (let ((default-directory (file-name-as-directory dir)))
    (write-region "one\n" nil (expand-file-name "a.txt") nil 'silent)
    (dolist (args '(("init" "-q") ("add" "a.txt")
                    ("-c" "user.name=T" "-c" "user.email=t@example.org" "-c" "commit.gpgsign=false" "commit" "-q" "-m" "first")))
      (should (eql 0 (apply #'call-process "git" nil nil nil args))))
    (write-region "two\n" nil (expand-file-name "a.txt") nil 'silent)))

(defun romacs-desktop-view-process-tests--came-back (output)
  "Check OUTPUT, a restoring process's, for every view."
  (let ((restored (car (romacs-desktop-view-process-tests--said output "RESTORED"))))
    (should-not (memq nil restored))
    (should (cl-every (lambda (it) (nth 2 it)) restored))
    ;; Those never read say again what they were made from.
    (pcase-dolist (`(,mode ,_library ,name . ,recipe) romacs-desktop-view-process-tests--waiting)
      (should (equal (assq mode restored) (list mode name t recipe)))))
  (should (equal (romacs-desktop-view-process-tests--said output "STARTED") '(nil)))
  (dolist (shown (romacs-desktop-view-process-tests--said output "SHOWN"))
    ;; Filled, and no fill failed.
    (should-not (or (nth 1 shown) (nth 3 shown)))
    (unless (eq (car shown) 'romacs-agent-board-mode) (should (nth 2 shown))))
  (should (equal (romacs-desktop-view-process-tests--said output "BOARD") '((("parser") nil))))
  (should (equal (romacs-desktop-view-process-tests--said output "READ") '(t))))

(ert-deftest romacs-desktop-view-every-view-comes-back-in-another-process ()
  (let* ((dir (file-name-as-directory (make-temp-file "rdv" t)))
         (note '(advice-add 'romacs-mail-request :override (lambda (&rest args) (push args started) nil)))
         (restore (lambda (form)
                    (romacs-desktop-view-process-tests--run dir `(progn ,note ,form ,romacs-desktop-view-process-tests--check)))))
    (unwind-protect
        (progn
          (dolist (sub '("desktop" "run")) (make-directory (expand-file-name sub dir)))
          (set-file-modes (expand-file-name "run" dir) #o700)
          (romacs-desktop-view-process-tests--repo (expand-file-name "repo" dir))
          (should (equal (romacs-desktop-view-process-tests--said
                          (romacs-desktop-view-process-tests--run dir romacs-desktop-view-process-tests--save) "SAVED")
                         '(t)))
          (ert-info ("session image")
            (let ((output (funcall restore '(progn (require 'warm-restart)
                                                   (let ((report (warm-restart-restore-image image)))
                                                     (say "PROBLEMS" (list (plist-get report :error) (plist-get report :problems))))
                                                   (say "LIBRARY" (locate-library "romacs-desktop-view"))))))
              (should (equal (romacs-desktop-view-process-tests--said output "PROBLEMS") '((nil nil))))
              ;; Unseen, the board has not brought in the agents' code.
              (should (equal (romacs-desktop-view-process-tests--said output "AGENTS") '(nil)))
              (should (equal (romacs-desktop-view-process-tests--said output "LIBRARY") (list (locate-library "romacs-desktop-view"))))
              (romacs-desktop-view-process-tests--came-back output)))
          (ert-info ("desktop file")
            (romacs-desktop-view-process-tests--came-back
             (funcall restore '(progn (require 'desktop)
                                      (let ((noninteractive nil) (desktop-restore-eager t)) (desktop-read desktop)))))))
      (delete-directory dir t))))

(provide 'romacs-desktop-view-process-tests)
;;; romacs-desktop-view-process-tests.el ends here
