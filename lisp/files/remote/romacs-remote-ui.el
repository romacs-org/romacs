;;; romacs-remote-ui.el --- Remote host dashboard, discovery, and commands -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Interactive dashboard (`M-x romacs-remote') showing live multiplexed
;; connections, Tailscale peers, and `~/.ssh/config' hosts, plus fast
;; remote find-file, grep, ping, deploy, and disconnect commands.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-key-hint)
(require 'romacs-list)
(require 'romacs-remote)

(declare-function romacs--remote-connections "remote.rs" ())
(declare-function romacs--remote-disconnect "remote.rs" (key))
(declare-function romacs--remote-disconnect-all "remote.rs" ())
(declare-function romacs--remote-ping "remote.rs" (filename))
(declare-function romacs--remote-tailscale-peers "remote.rs" (status))
(declare-function romacs--remote-ssh-hosts "remote.rs" ())
(declare-function romacs--remote-deploy "remote.rs" (filename &optional local-bin))
(declare-function romacs--remote-grep "remote.rs" (dir pattern &optional case-insensitive max-matches))
(declare-function romacs-truncate "romacs-truncate" (string width &optional padding))
(declare-function romacs-remote-open-term "romacs-remote-term" (&optional shell directory arg))

(defface romacs-remote-heading '((t :inherit font-lock-keyword-face :weight bold))
  "Section headings in the `romacs-remote' dashboard.")

(defface romacs-remote-host '((t :inherit font-lock-function-name-face :weight bold))
  "Host names in the `romacs-remote' dashboard.")

(defface romacs-remote-online '((t :inherit success))
  "Online or active connection indicator.")

(defface romacs-remote-offline '((t :inherit shadow))
  "Offline peer indicator.")

(defface romacs-remote-dim '((t :inherit shadow))
  "Secondary metadata and hints in the `romacs-remote' dashboard.")

(defvar romacs-remote-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'romacs-remote-ui-open)
    (define-key map (kbd "d") #'romacs-remote-ui-open)
    (define-key map (kbd "t") #'romacs-remote-ui-term)
    (define-key map (kbd "D") #'romacs-remote-ui-deploy)
    (define-key map (kbd "x") #'romacs-remote-ui-disconnect)
    (define-key map (kbd "X") #'romacs-remote-disconnect-all)
    (define-key map (kbd "g") #'romacs-remote-refresh)
    (define-key map (kbd "P") #'romacs-remote-ui-ping)
    map)
  "Keymap for `romacs-remote-mode'.")

(defvar-local romacs-remote--peers nil "The Tailscale peers last heard of.")
(defvar-local romacs-remote--answered nil "Whether Tailscale answered when last asked.")
(defvar-local romacs-remote--asking nil
  "The request Tailscale has not answered yet, (PROCESS), or nil.")
(defvar-local romacs-remote--name-widths nil "The columns of a host's name, by section.")
(defvar-local romacs-remote--landed nil "Whether point was put on a host once.")

(define-derived-mode romacs-remote-mode romacs-list-mode "Romacs-Remote"
  "Major mode for inspecting and launching `romacs-remote' sessions.
\\{romacs-remote-mode-map}"
  (setq-local romacs-list-redraw-function #'romacs-remote--redraw
              romacs-list-line-function #'romacs-remote--line
              romacs-list-group-kind 'section
              romacs-list-stop-function #'romacs-remote--host-p
              header-line-format '((:eval (romacs-remote--header))))
  (add-hook 'kill-buffer-hook #'romacs-remote--stop-asking nil t)
  (add-hook 'change-major-mode-hook #'romacs-remote--stop-asking nil t))

(defun romacs-remote--header ()
  "The dashboard's keys, those that fit."
  (romacs-key-hints-after " " '((romacs-remote-ui-open . "open")
                                (romacs-remote-ui-term . "term")
                                (romacs-remote-ui-ping . "ping")
                                (romacs-remote-ui-deploy . "deploy")
                                (romacs-remote-ui-disconnect . "disconnect")
                                (romacs-remote-refresh . "refresh"))
                          'romacs-remote-dim))

(defun romacs-remote--ui-row-target ()
  "The host's row on the current dashboard line, or signal."
  (let ((row (romacs-list-row)))
    (if (romacs-remote--host-p row) row (user-error "No remote host on this line"))))

(defun romacs-remote--format-rtt (rtt-us)
  "Format microsecond RTT-US as a readable millisecond string."
  (cond ((<= rtt-us 0) "-")
        ((< rtt-us 1000) (format "%.2f ms" (/ (float rtt-us) 1000.0)))
        (t (format "%.1f ms" (/ (float rtt-us) 1000.0)))))

(defun romacs-remote--format-cache (hits misses)
  "Format cache HITS and MISSES as a hit-rate percentage."
  (let ((total (+ hits misses)))
    (if (zerop total) "-" (format "%d%% (%d/%d)" (/ (* 100 hits) total) hits total))))

;;; Rows, from what is known of the hosts

(defun romacs-remote--host-p (row)
  "Whether ROW is a host, not a section's heading or the note under one."
  (eq (plist-get row :kind) 'host))

(defun romacs-remote--host (id path name mark &rest cells)
  "The row of the host NAME at PATH: MARK before it, CELLS after it.
ID is (SECTION KEY . REST), KEY what the host's connection goes by.
Each of CELLS is (TEXT . WIDTH), as `romacs-list-cells' takes a WIDTH."
  (list :id id :kind 'host :key (cadr id) :path path :name name :mark mark :columns cells))

(defun romacs-remote--mark (up)
  "The mark of a host that is UP, or is not."
  (if up (propertize "●" 'face 'romacs-remote-online) (propertize "○" 'face 'romacs-remote-offline)))

(defun romacs-remote--connection-row (connection)
  "The row of CONNECTION, one of `romacs--remote-connections'."
  (cl-destructuring-bind (&key key home alive transport backend rtt-us rpcs cache-hits cache-misses &allow-other-keys)
      connection
    (romacs-remote--host (list 'connections key) (format "/%s:%s" key home) key (romacs-remote--mark alive)
                         (cons transport 16) (cons backend 16)
                         (cons (concat "rtt " (romacs-remote--format-rtt rtt-us)) 13)
                         (cons (format "rpcs %d" rpcs) 11)
                         (cons (concat "cache " (romacs-remote--format-cache cache-hits cache-misses)) 'fill))))

(defun romacs-remote--peer-row (peer)
  "The row of the Tailscale PEER.  Its address is in its id, as machines
may share a name."
  (cl-destructuring-bind (&key name online ip os relay &allow-other-keys) peer
    (romacs-remote--host (list 'tailscale (concat "tailscale:" name) ip) (format "/tailscale:%s:~/" name)
                         name (romacs-remote--mark online)
                         (cons ip 16) (cons os 8)
                         (cons (propertize (if (string-empty-p relay) "direct" (concat "relay:" relay))
                                           'face 'romacs-remote-dim)
                               'fill))))

(defun romacs-remote--ssh-row (host)
  "The row of HOST, an alias in `~/.ssh/config'."
  (romacs-remote--host (list 'ssh (concat "ssh:" host)) (format "/ssh:%s:~/" host) host "·"))

(defun romacs-remote--section (section title hosts note)
  "SECTION's rows: its heading, TITLE, and HOSTS or without any NOTE."
  (cons (list :id (list section) :kind 'section :name title)
        (or hosts (list (list :id (list section 'note) :kind 'note :name note)))))

(defun romacs-remote--rows (connections peers hosts note)
  "The dashboard's rows of CONNECTIONS, Tailscale PEERS and ssh HOSTS.
NOTE says why there is no peer."
  (append (romacs-remote--section 'connections "Active Connections"
                                  (mapcar #'romacs-remote--connection-row connections) "(none)")
          (romacs-remote--section 'tailscale "Tailscale Peers" (mapcar #'romacs-remote--peer-row peers) note)
          (romacs-remote--section 'ssh "SSH Config Hosts" (mapcar #'romacs-remote--ssh-row hosts) "(none)")))

(defun romacs-remote--line (row width)
  "ROW as a line WIDTH wide."
  (let ((name (plist-get row :name)))
    (pcase (plist-get row :kind)
      ('section (romacs-truncate (propertize name 'face 'romacs-remote-heading) width))
      ('note (romacs-truncate (propertize (concat "  " name) 'face 'romacs-remote-dim) width))
      (_ (romacs-list-cells
          (cons (cons (lambda (_) (propertize name 'face 'romacs-remote-host))
                      (alist-get (car (plist-get row :id)) romacs-remote--name-widths))
                (mapcar (lambda (cell) (cons (lambda (_) (car cell)) (cdr cell))) (plist-get row :columns)))
          row width (concat "  " (plist-get row :mark) " "))))))

(defun romacs-remote--name-widths (rows width)
  "The columns of a name in each section of ROWS, in lines WIDTH wide.
An alist by section: its longest name's, up to a third of the line."
  (mapcar (lambda (group)
            (cons (car group)
                  (min (apply #'max 22 (mapcar (lambda (row) (string-width (plist-get row :name))) (cdr group)))
                       (max 22 (/ width 3)))))
          (seq-group-by (lambda (row) (car (plist-get row :id))) (seq-filter #'romacs-remote--host-p rows))))

;;; Asking Tailscale

(defvar romacs-remote--tailscale-timeout 5
  "Seconds to wait for `tailscale status'.")

(defun romacs-remote--ask-tailscale (done)
  "Ask the local Tailscale daemon for its peers, and return the process.
As it ends, call DONE with the peers it knows, as plists, and whether it
answered: it has `romacs-remote--tailscale-timeout' seconds."
  (let* ((default-directory "/")
         (output (generate-new-buffer " *tailscale-status*" t))
         (timer nil)
         (process
          (make-process
           :name "tailscale-status" :buffer output :noquery t :connection-type 'pipe :coding 'utf-8
           :command '("/bin/sh" "-c" "exec tailscale status --json 2>/dev/null")
           :sentinel
           (lambda (process _event)
             (when (and (not (process-live-p process)) (buffer-live-p output))
               (when timer (cancel-timer timer))
               (let ((status (with-current-buffer output (buffer-string))))
                 (kill-buffer output)
                 (funcall done (romacs--remote-tailscale-peers status)
                          (and (eq (process-status process) 'exit) (zerop (process-exit-status process))))))))))
    (setq timer (run-at-time romacs-remote--tailscale-timeout nil #'delete-process process))
    process))

(defun romacs-remote--tailscale-peers ()
  "Return the peers the local Tailscale daemon knows, as plists.
None when it does not answer within `romacs-remote--tailscale-timeout'.
Other turns run during the wait, and \\[keyboard-quit] ends it."
  (let* ((answer nil)
         (process (romacs-remote--ask-tailscale (lambda (peers _answered) (setq answer (list peers))))))
    (unwind-protect
        (while (not answer) (accept-process-output process 0.1))
      (delete-process process))
    (car answer)))

(put 'romacs-remote--tailscale-peers 'romacs-lint-cost '(wait . "waits for tailscale"))

(defun romacs-remote--stop-asking ()
  "Wait for Tailscale no more: an answer still to come is dropped."
  (when-let* ((request romacs-remote--asking))
    (setq romacs-remote--asking nil)
    (delete-process (car request))))

(defun romacs-remote--ask ()
  "Ask Tailscale for the dashboard's peers: they are drawn as they come."
  (romacs-remote--stop-asking)
  (let ((dashboard (current-buffer))
        (request (list nil)))
    (setq romacs-remote--asking request)
    (setcar request
            (romacs-remote--ask-tailscale
             (lambda (peers answered)
               (when (and (buffer-live-p dashboard)
                          (eq request (buffer-local-value 'romacs-remote--asking dashboard)))
                 (with-current-buffer dashboard
                   (setq romacs-remote--asking nil
                         romacs-remote--peers peers
                         romacs-remote--answered answered)
                   (romacs-remote--redraw))))))))

(defun romacs-remote--peers-note ()
  "Why the dashboard shows no Tailscale peer."
  (cond (romacs-remote--asking "(asking tailscale...)")
        (romacs-remote--answered "(no peers)")
        (t "(tailscale unavailable)")))

;;; Drawing

(defun romacs-remote--place (id)
  "Move to the host's row ID.
A host that is gone leaves point on its section's heading, never on the
host that took its line: the keys here deploy to and disconnect the host
at point, and none acts on a heading."
  (cond ((not romacs-remote--landed)
         (goto-char (point-min))
         (romacs-list-next 1))
        ((romacs-list-goto id))
        ((romacs-list-goto (and id (list (car id)))))
        (t (goto-char (point-min)))))

(defun romacs-remote--redraw (&optional refresh)
  "Draw the dashboard anew, each window showing it on the host it was on.
With REFRESH, ask Tailscale for its peers too; until it answers, those
last heard of stay."
  (when refresh (romacs-remote--ask))
  (let* ((rows (romacs-remote--rows (romacs--remote-connections) romacs-remote--peers
                                    (romacs--remote-ssh-hosts) (romacs-remote--peers-note)))
         (at (lambda (position) (save-excursion (goto-char position) (plist-get (romacs-list-row) :id))))
         (here (funcall at (point)))
         (windows (mapcar (lambda (window) (cons window (funcall at (window-point window))))
                          (romacs-list-windows (current-buffer)))))
    (setq romacs-remote--name-widths
          (romacs-remote--name-widths rows (romacs-list-columns (current-buffer))))
    (romacs-list-render (current-buffer) rows)
    (pcase-dolist (`(,window . ,id) windows)
      (set-window-point window (save-excursion (romacs-remote--place id) (point))))
    (romacs-remote--place here)
    (setq romacs-remote--landed (or romacs-remote--landed (and (seq-some #'romacs-remote--host-p rows) t)))
    (romacs-list-highlight)))

(defun romacs-remote-refresh ()
  "Refresh the `*romacs-remote*' dashboard buffer."
  (interactive nil romacs-remote-mode)
  (romacs-remote--redraw t))

;;; Commands

(defun romacs-remote--act (function)
  "Call FUNCTION with the host's row at point, refresh, return its value.
FUNCTION may wait for the host, and the dashboard be killed meanwhile."
  (let ((dashboard (current-buffer)))
    (prog1 (funcall function (romacs-remote--ui-row-target))
      (when (buffer-live-p dashboard)
        (with-current-buffer dashboard (romacs-remote-refresh))))))

(defun romacs-remote-ui-open ()
  "Open the remote directory on the current dashboard line."
  (interactive nil romacs-remote-mode)
  (find-file (plist-get (romacs-remote--ui-row-target) :path)))

(defun romacs-remote-ui-term ()
  "Open a native GPU `romacs-term' on the remote host on the current line."
  (interactive nil romacs-remote-mode)
  (romacs-remote-open-term nil (plist-get (romacs-remote--ui-row-target) :path)))

(defun romacs-remote-ui-ping ()
  "Measure live RPC round-trip latency to the host on the current line."
  (interactive nil romacs-remote-mode)
  (message "%s" (romacs-remote--act
                 (lambda (host)
                   (let ((path (plist-get host :path)))
                     (format "Ping %s: %s" path (romacs-remote--format-rtt (romacs--remote-ping path))))))))

(defun romacs-remote-ui-deploy ()
  "Deploy the native `romacs-remote' binary to the host on the current line."
  (interactive nil romacs-remote-mode)
  (message "Deployed native agent: %s"
           (romacs-remote--act (lambda (host) (romacs--remote-deploy (plist-get host :path))))))

(defun romacs-remote-ui-disconnect ()
  "Disconnect the remote connection on the current dashboard line."
  (interactive nil romacs-remote-mode)
  (message "Disconnected %s"
           (romacs-remote--act (lambda (host)
                                 (let ((key (plist-get host :key)))
                                   (romacs--remote-disconnect key)
                                   key)))))

;;;###autoload
(defun romacs-remote ()
  "Open the `*romacs-remote*' session dashboard."
  (interactive)
  (let ((buf (get-buffer-create "*romacs-remote*")))
    (with-current-buffer buf
      (unless (derived-mode-p 'romacs-remote-mode) (romacs-remote-mode))
      (romacs-remote-refresh))
    (pop-to-buffer buf)))

(defun romacs-remote--read-host ()
  "Read a Tailscale peer or SSH host, and return its home directory's name."
  (let ((ts (mapcar (lambda (p) (format "/tailscale:%s:~/" (plist-get p :name)))
                    (romacs-remote--tailscale-peers)))
        (ssh (mapcar (lambda (h) (format "/ssh:%s:~/" h)) (romacs--remote-ssh-hosts))))
    (completing-read "Remote host: " (delete-dups (append ts ssh)) nil nil)))

;;;###autoload
(defun romacs-remote-find-file ()
  "Pick a Tailscale peer or SSH host and open `find-file' there."
  (interactive)
  (let ((default-directory (romacs-remote--read-host)))
    (call-interactively #'find-file)))

;;;###autoload
(defun romacs-remote-grep (pattern &optional directory)
  "Search for PATTERN inside remote DIRECTORY on the remote host."
  (interactive (list (read-string "Remote grep: ") default-directory))
  (let* ((dir (expand-file-name (or directory default-directory)))
         (matches (romacs--remote-grep dir pattern t 2000))
         (buf (get-buffer-create "*romacs-remote-grep*")))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (setq default-directory (file-name-as-directory dir))
        (insert (format "-*- mode: grep; default-directory: %S -*-\n\n" default-directory))
        (dolist (m matches)
          (insert (format "%s:%d:%d:%s\n" (nth 0 m) (nth 1 m) (nth 2 m) (nth 3 m))))
        (grep-mode)))
    (pop-to-buffer buf)))

;;;###autoload
(defun romacs-remote-disconnect-all ()
  "Close all active `romacs-remote' connections."
  (interactive)
  (let ((n (romacs--remote-disconnect-all)))
    (when (derived-mode-p 'romacs-remote-mode) (romacs-remote-refresh))
    (message "Closed %d remote connection%s" n (if (= n 1) "" "s"))))

;;;###autoload
(defun romacs-remote-deploy (&optional directory)
  "Deploy the native `romacs-remote' binary to the remote host of DIRECTORY.
Interactively, that is `default-directory', or a host read outside a
remote one."
  (interactive (list (if (file-remote-p default-directory) default-directory
                       (romacs-remote--read-host))))
  ;; Unexpanded: expanding "~" asks the agent that this may have to replace.
  (let ((res (romacs--remote-deploy (or directory default-directory))))
    (message "Deployed native agent: %s" res)))

(provide 'romacs-remote-ui)
;;; romacs-remote-ui.el ends here
