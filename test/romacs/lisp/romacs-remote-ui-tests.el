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

(ert-deftest romacs-remote-ui-gone-host-leaves-its-neighbour ()
  "A host gone from under point hands it to the next of its section, else
the one before, else the nearest other host, in every window."
  (romacs-remote-ui-tests--with (list "ssh:a" "ssh:b" "ssh:c") (list "x" "y")
    (let ((other (split-window)))
      (set-window-buffer other (current-buffer))
      (dolist (window (list (selected-window) other))
        (set-window-point window (save-excursion (romacs-list-goto '(connections "ssh:b")) (point))))
      (dolist (step '(("ssh:b" connections "ssh:c") ("ssh:c" connections "ssh:a") ("ssh:a" ssh "ssh:x")))
        (execute-kbd-macro "x")
        (should (equal (car romacs-remote-ui-tests--did) (car step)))
        (dolist (window (list (selected-window) other))
          (should (equal (romacs-remote-ui-tests--id window) (cdr step)))))
      ;; None is left: no key acts.
      (setq romacs-remote-ui-tests--hosts nil romacs-remote-ui-tests--did nil)
      (execute-kbd-macro "g")
      (dolist (command '(romacs-remote-ui-deploy romacs-remote-ui-disconnect romacs-remote-ui-open))
        (should-error (call-interactively command) :type 'user-error))
      (should-not romacs-remote-ui-tests--did)
      (setq romacs-remote-ui-tests--hosts (list "z"))
      (execute-kbd-macro "g")
      (should (equal (romacs-remote-ui-tests--id) '(ssh "ssh:z"))))))

(ert-deftest romacs-remote-ui-columns-go-whole ()
  "Names start at one column in every section, two columns part any two
fields, and a narrower line loses whole columns, never a part of one.  A
name is cut only for want of room."
  (let* ((long "Αθήνα-with-a-name-longer-than-its-room")
         (alias (make-string 55 ?x))
         (peers (list (list :name "far" :ip "100.64.0.7" :os "linux" :online t :relay "fra")
                      (list :name long :ip "100.64.0.18" :os "android"
                            :online nil :relay "")))
         (rows (romacs-remote--rows (list (romacs-remote-ui-tests--connection "ssh:a")) peers (list alias) ""))
         (whole '("100.64.0.7" "linux" "relay:fra" "ssh" "native" "rtt" "0.84" "ms" "rpcs" "3" "cache" "50%"
                  "far" "ssh:a" "●"))
         (line (lambda (id width) (romacs-remote--line (seq-find (lambda (row) (equal id (nth 1 (plist-get row :id)))) rows) width)))
         (shown (lambda (width)
                  (let ((romacs-remote--layout (romacs-remote--lay-out rows width)))
                    (mapcar (lambda (id)
                              (let ((line (substring-no-properties (funcall line (car id) width))))
                                (should (<= (string-width (string-trim-right line)) width))
                                (should (string-search (concat " " (cdr id)) line))
                                (string-trim line)))
                            '(("ssh:a" . "ssh:a") ("tailscale:far" . "far")))))))
    (dolist (width (number-sequence 24 100))
      (dolist (line (funcall shown width))
        (dolist (word (split-string line)) (should (member word whole)))))
    (pcase-let ((`(,connection ,peer) (funcall shown 100)))
      (should (string-match-p "  ssh  native  rtt 0.84 ms  rpcs 3  cache 50%\\'" connection))
      (should (string-match-p "  100.64.0.7   linux    relay:fra\\'" peer)))
    ;; The names take what the columns leave: whole, then cut.
    (cl-flet ((names (width) (car (romacs-remote--lay-out rows width))))
      (should (= (names 88) (string-width long)))
      (should (= (names 87) (1- (string-width long)))))
    (should (string-match-p "cache 50%\\'" (car (funcall shown 87))))
    ;; An alias has no column to leave room for.
    (should (string-search alias (funcall line (concat "ssh:" alias) 60)))
    ;; What goes first: the cache, the calls, the route.
    (should (string-match-p "rpcs 3\\'" (car (funcall shown 62))))
    (should (string-match-p "linux\\'" (cadr (funcall shown 51))))))

(ert-deftest romacs-remote-ui-draws-in-a-sliver ()
  "A window too narrow for a name still draws, as a resize must not fail."
  (romacs-remote-ui-tests--with (list "ssh:a") (list "x")
    (dolist (width (number-sequence 1 23))
      (cl-letf (((symbol-function 'romacs-list-columns) (lambda (_) width)))
        (romacs-remote--redraw)
        (dolist (line (split-string (buffer-string) "\n"))
          (unless (get-text-property 0 'romacs-list-row line) (should (string-empty-p line))))
        (should (equal (romacs-remote-ui-tests--id) '(connections "ssh:a")))))))

(ert-deftest romacs-remote-ui-late-answer-leaves-another-mode-alone ()
  "A host that answers once the buffer has another use changes nothing in it."
  (romacs-remote-ui-tests--with (list "ssh:a") nil
    (cl-letf (((symbol-function 'romacs--remote-ping)
               (lambda (_path)
                 (let ((inhibit-read-only t)) (erase-buffer) (text-mode) (insert "notes"))
                 840)))
      (setq romacs-remote-ui-tests--asked nil)
      (romacs-remote-ui-ping)
      (should (equal (buffer-string) "notes"))
      (should-not romacs-remote-ui-tests--asked))))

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
      (should (string-search "Asking Tailscale" (buffer-string)))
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

(ert-deftest romacs-remote-ui-late-peers-keep-or-drop-the-selection ()
  "The dashboard puts point on a host after the draw: what is selected in
that one is selected still, and goes with a host that is gone."
  (let ((transient-mark-mode t) (interprogram-cut-function nil))
    (pcase-dolist (`(,now . ,copied) '((("p0" "peer2") "peer2") (("p0"))))
      (romacs-remote-ui-tests--with (list "ssh:a") nil
        (let ((kill-ring nil))
          (funcall (pop romacs-remote-ui-tests--asked) (romacs-remote-ui-tests--peers "peer2") t)
          (execute-kbd-macro "g")
          (goto-char (point-min))
          (search-forward "peer2")
          (push-mark (- (point) 5) t t)
          (funcall (pop romacs-remote-ui-tests--asked) (apply #'romacs-remote-ui-tests--peers now) t)
          (should (eq (region-active-p) (and copied t)))
          (ignore-errors (execute-kbd-macro (kbd "M-w")))
          (should (equal (mapcar #'substring-no-properties kill-ring) copied)))))))

(provide 'romacs-remote-ui-tests)
;;; romacs-remote-ui-tests.el ends here
