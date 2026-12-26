;;; warm-restart-launch-tests.el --- Relaunch and checkpoint identity  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'cl-lib)
(require 'warm-restart)
(require 'romacs-checkpoint)
(require 'romacs-live)
(require 'romacs-usage-log)

(defvar romacs-server-name)

(ert-deftest warm-restart-launch-uses-the-guis-repeatable-options ()
  (let ((process-environment (copy-sequence process-environment))
        (romacs-restart-command nil)
        (romacs--restart-flags '("--loadup" "--geometry" "900x640" "-Q")))
    (setenv "ROMACS_RESTART_COMMAND" nil)
    (should (equal (cdr (car (romacs-restart-successor-command))) romacs--restart-flags))
    (let ((romacs-restart-command '("/tmp/other" "--live")))
      (should (equal (romacs-restart-successor-command) '(("/tmp/other" "--live") . t))))))

(ert-deftest warm-restart-launch-darwin-checkpoint-owner ()
  (let ((system-type 'darwin))
    (cl-letf (((symbol-function 'process-attributes)
               (lambda (pid) (when (= pid 123) '((state . "S") (start 123456789000 . 1000000000)))))
              ((symbol-function 'list-system-processes) (lambda () '(1 123))))
      (should (equal (romacs-checkpoint--proc-start 123) "123456789"))
      (should (plist-get (romacs-checkpoint--proc-info 1) :alive))
      (should-not (plist-get (romacs-checkpoint--proc-info 456) :alive)))))

(ert-deftest warm-restart-launch-makes-a-private-directory ()
  (let* ((dir (file-name-as-directory (make-temp-file "restart-plan-" t))) (image (concat dir "a.image"))
         (process-environment (cons (concat "XDG_STATE_HOME=" dir) process-environment)))
    (unwind-protect
        (let ((modes (default-file-modes)))
          (set-default-file-modes #o755)
          (unwind-protect
              (progn
                (write-region "text" nil image nil 'silent)
                (let ((plan (romacs-restart--plan image (list :exe "/bin/romacs" :flags nil :set nil :unset nil) "work")))
                  (should (= (file-modes (file-name-directory plan)) #o700))
                  (should (= (file-modes plan) #o600))))
            (set-default-file-modes modes)))
      (delete-directory dir t))))

;; The restore has said "Session restored" by then.
(ert-deftest warm-restart-launch-a-verdict-shows-only-when-the-restart-failed ()
  (dolist (case '(("verified" nil " verified: /new/romacs")
                  ("rolled-back" t " rolled back to /old/romacs: no socket")
                  ("failed" t "failed no socket")))
    (pcase-let ((`(,verdict ,shows ,says) case)
                (file (make-temp-file "restart-record")) (inhibit-message nil) (said nil) (told nil))
      (unwind-protect
          (progn
            (with-temp-file file
              (insert (json-serialize
                       (list :verdict verdict :failed "no socket" :phases [(:at 2.5)]
                             :plan '(:id "r1" :requester "asker" :target (:exe "/new/romacs") :old (:exe "/old/romacs"))))))
            (cl-letf (((symbol-function 'message)
                       (lambda (&rest args) (push (cons (apply #'format args) (not inhibit-message)) said)))
                      ((symbol-function 'require) #'always)
                      ((symbol-function 'romacs-agent-load-session) #'identity)
                      ((symbol-function 'romacs-agent-tools--deliver) (lambda (_session text &rest _) (push text told))))
              (romacs-restart-verdict file))
            (should (equal (mapcar #'cdr said) (list shows)))
            (should (string-search says (caar said)))
            ;; The agent that asked is told either way, in full.
            (should (equal told (list (format "%s\nRecord: %s" (caar said) file)))))
        (delete-file file)))))

;; The successor's launch screen came up black under a light theme.
(ert-deftest warm-restart-launch-gives-the-successor-this-sessions-colours ()
  (let* ((colours '((default :background "#eff1f5") (default :foreground "#4c4f69")
                    (romacs-landing-mark :foreground "#1e66f5") (romacs-landing-word :foreground "#4c4f69")))
         (entry "ROMACS_LAUNCH_COLOURS=#eff1f5 #4c4f69 #1e66f5 #4c4f69")
         (side '(:exe "/bin/romacs" :flags nil :set ("KEPT=1") :unset nil :inherited ("OLD=1"))) (checked (copy-tree side))
         (given nil))
    (cl-letf (((symbol-function 'face-attribute)
               (lambda (face attribute &rest _)
                 (or (nth 2 (cl-find-if (lambda (c) (and (eq (car c) face) (eq (cadr c) attribute))) colours)) 'unspecified)))
              ((symbol-function 'color-values)
               (lambda (colour &optional _)
                 (and (stringp colour) (string-prefix-p "#" colour)
                      (mapcar (lambda (at) (* 257 (string-to-number (substring colour at (+ at 2)) 16))) '(1 3 5)))))
              ((symbol-function 'romacs-restart--side-to-launch) (lambda () side))
              ((symbol-function 'romacs-restart--start) (lambda (&rest _) (setq given process-environment)))
              ((symbol-function 'romacs-restart--plan) (lambda (_image side _server) (setq given (plist-get side :set))))
              ((symbol-function 'romacs-restart--supervise) #'ignore))
      (dolist (romacs-server-name '(nil "work"))
        (romacs-restart--spawn "/tmp/x.image")
        (should (member entry given))
        (should (member "KEPT=1" given)))
      ;; One without a colour, as on a frame with none: none are given.
      (dolist (missing '(unspecified "unspecified-bg"))
        (setf (nth 2 (car colours)) missing)
        (romacs-restart--spawn "/tmp/x.image")
        (should-not (cl-find-if (lambda (e) (string-prefix-p "ROMACS_LAUNCH_COLOURS=" e)) given))
        (should (member "KEPT=1" given)))
      ;; The side is what the restart was checked with.
      (should (equal side checked)))))

(ert-deftest warm-restart-launch-an-unusable-state-directory-is-the-default ()
  ;; Taken as it is, an empty or relative one is a directory below whatever
  ;; buffer is current, and the client that starts a server reads elsewhere.
  (dolist (given '("" "state"))
    (let* ((process-environment (cons (concat "XDG_STATE_HOME=" given) process-environment))
           (default-directory temporary-file-directory)
           (warm-restart-directory nil) (romacs-live-directory nil)
           (state (expand-file-name "~/.local/state/romacs/")))
      (dolist (place (list (warm-restart--base-directory) (romacs-restart--directory) (romacs-live--store)
                           (romacs-usage-log-sessions) (romacs-usage-log--session-pointer "work")))
        (should (string-prefix-p state place))))))

;;; warm-restart-launch-tests.el ends here
