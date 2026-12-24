;;; romacs-remote-ui-tests.el --- The remote hosts dashboard  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;; No host is asked: the connections, the ssh hosts and Tailscale's
;; answers are the tests' own.

(require 'ert)
(require 'cl-lib)
(require 'romacs-remote-ui)

(defvar romacs-remote-ui-tests--up nil "The keys of the connections there are.")
(defvar romacs-remote-ui-tests--hosts nil "The ssh hosts there are.")
(defvar romacs-remote-ui-tests--asked nil "What is to be called with each answer of Tailscale, newest first.")
(defvar romacs-remote-ui-tests--did nil "What was asked of a host, newest first.")

(defun romacs-remote-ui-tests--connection (key)
  (list :key key :home "/home/me" :alive t :transport "ssh" :backend "native"
        :rtt-us 840 :rpcs 3 :cache-hits 1 :cache-misses 1))

(defun romacs-remote-ui-tests--peers (&rest names)
  (mapcar (lambda (name) (list :name name :ip (concat "100.64.0." (substring name -1)) :os "linux" :online t :relay ""))
          names))

(defmacro romacs-remote-ui-tests--with (up hosts &rest body)
  "Run BODY in the dashboard, with connections UP and ssh HOSTS."
  (declare (indent 2))
  `(let ((romacs-remote-ui-tests--up ,up) (romacs-remote-ui-tests--hosts ,hosts)
         (romacs-remote-ui-tests--asked nil) (romacs-remote-ui-tests--did nil))
     (cl-letf (((symbol-function 'romacs--remote-connections)
                (lambda () (mapcar #'romacs-remote-ui-tests--connection romacs-remote-ui-tests--up)))
               ((symbol-function 'romacs--remote-ssh-hosts) (lambda () romacs-remote-ui-tests--hosts))
               ((symbol-function 'romacs-remote--ask-tailscale)
                (lambda (done)
                  (push done romacs-remote-ui-tests--asked)
                  (make-pipe-process :name "no tailscale" :noquery t)))
               ((symbol-function 'romacs--remote-disconnect)
                (lambda (key)
                  (push key romacs-remote-ui-tests--did)
                  (setq romacs-remote-ui-tests--up (delete key romacs-remote-ui-tests--up))))
               ((symbol-function 'romacs--remote-deploy)
                (lambda (path &rest _) (push path romacs-remote-ui-tests--did) "done")))
       (save-window-excursion
         (delete-other-windows)
         (unwind-protect (progn (romacs-remote) ,@body)
           (when (get-buffer "*romacs-remote*") (kill-buffer "*romacs-remote*")))))))

(defun romacs-remote-ui-tests--id (&optional window)
  "The id of the row at WINDOW's point."
  (save-excursion (goto-char (window-point window)) (plist-get (romacs-list-row) :id)))

(ert-deftest romacs-remote-ui-refresh-keeps-each-windows-host ()
  "Hosts that come and go above point leave it on its host, in every window."
  (romacs-remote-ui-tests--with (list "ssh:b" "ssh:d") (list "x" "y")
    (let ((other (split-window)))
      (set-window-buffer other (current-buffer))
      (romacs-list-goto '(connections "ssh:d"))
      (set-window-point other (save-excursion (romacs-list-goto '(ssh "ssh:y")) (point)))
      (dolist (up '(("ssh:a" "ssh:b" "ssh:c" "ssh:d") ("ssh:d")))
        (setq romacs-remote-ui-tests--up up)
        (execute-kbd-macro "g")
        (should (equal (romacs-remote-ui-tests--id) '(connections "ssh:d")))
        (should (equal (romacs-remote-ui-tests--id other) '(ssh "ssh:y")))))))

(ert-deftest romacs-remote-ui-keys-never-reach-another-host ()
  "A host gone from under point leaves no other one to `D' and `x'."
  (romacs-remote-ui-tests--with (list "ssh:a" "ssh:b" "ssh:c") (list "x")
    (let ((other (split-window)))
      (set-window-buffer other (current-buffer))
      (dolist (window (list (selected-window) other))
        (set-window-point window (save-excursion (romacs-list-goto '(connections "ssh:b")) (point))))
      (execute-kbd-macro "x")
      (should (equal romacs-remote-ui-tests--did '("ssh:b")))
      (dolist (window (list (selected-window) other))
        (with-selected-window window
          (dolist (command '(romacs-remote-ui-deploy romacs-remote-ui-disconnect romacs-remote-ui-open))
            (should-error (call-interactively command) :type 'user-error))))
      (should (equal romacs-remote-ui-tests--did '("ssh:b")))
      ;; Motion goes on from there.
      (execute-kbd-macro "nD")
      (should (equal (car romacs-remote-ui-tests--did) "/ssh:a:/home/me")))))

(ert-deftest romacs-remote-ui-motion-stops-on-hosts-alone ()
  (romacs-remote-ui-tests--with (list "ssh:a") (list "x")
    (should (equal (romacs-remote-ui-tests--id) '(connections "ssh:a")))
    (execute-kbd-macro "n")
    (should (equal (romacs-remote-ui-tests--id) '(ssh "ssh:x")))
    (execute-kbd-macro "n")
    (should (equal (romacs-remote-ui-tests--id) '(ssh "ssh:x")))
    (execute-kbd-macro "pp")
    (should (equal (romacs-remote-ui-tests--id) '(connections "ssh:a")))))

(ert-deftest romacs-remote-ui-peers-come-late ()
  "The dashboard shows before Tailscale answers, keeps the peers while it
asks again, and takes the newest request's answer alone."
  (romacs-remote-ui-tests--with nil nil
    (let ((first (pop romacs-remote-ui-tests--asked)))
      (should (string-search "asking tailscale" (buffer-string)))
      (funcall first (romacs-remote-ui-tests--peers "p1" "p2") t)
      ;; The first host there is takes point.
      (should (equal (romacs-remote-ui-tests--id) '(tailscale "tailscale:p1" "100.64.0.1")))
      (execute-kbd-macro "ng")
      (should (equal (romacs-remote-ui-tests--id) '(tailscale "tailscale:p2" "100.64.0.2")))
      (let ((second (pop romacs-remote-ui-tests--asked)))
        (execute-kbd-macro "g")
        (funcall second (romacs-remote-ui-tests--peers "old9") t)
        (should-not (string-search "old9" (buffer-string)))
        (let ((third (pop romacs-remote-ui-tests--asked)) (dashboard (current-buffer)))
          (funcall third (romacs-remote-ui-tests--peers "p0" "p2") t)
          (should (equal (romacs-remote-ui-tests--id) '(tailscale "tailscale:p2" "100.64.0.2")))
          (execute-kbd-macro "g")
          (kill-buffer dashboard)
          (funcall (pop romacs-remote-ui-tests--asked) (romacs-remote-ui-tests--peers "p3") t)
          (should-not (get-buffer "*romacs-remote*")))))))

(provide 'romacs-remote-ui-tests)
;;; romacs-remote-ui-tests.el ends here
