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
(require 'romacs-menu-registry)
(require 'romacs-view-keys)
(require 'romacs-list)
(require 'romacs-list-whole)
(require 'romacs-truncate)
(require 'romacs-ui)
(require 'romacs-icons-roles)
(require 'romacs-remote)

(declare-function romacs--remote-connections "remote.rs" ())
(declare-function romacs--remote-disconnect "remote.rs" (key))
(declare-function romacs--remote-disconnect-all "remote.rs" ())
(declare-function romacs--remote-ping "remote.rs" (filename))
(declare-function romacs--remote-tailscale-peers "remote.rs" (status))
(declare-function romacs--remote-ssh-hosts "remote.rs" ())
(declare-function romacs--remote-deploy "remote.rs" (filename &optional local-bin))
(declare-function romacs--remote-grep "remote.rs" (dir pattern &optional case-insensitive max-matches))
(declare-function romacs-remote-open-term "romacs-remote-term" (&optional shell directory arg))

(defface romacs-remote-host '((t :inherit romacs-ui-section-heading))
  "Host names in the `romacs-remote' dashboard.")

(defface romacs-remote-value '((t :inherit romacs-ui-section-heading :weight normal))
  "What is read first after a host's name: its address or round trip.")

(defface romacs-remote-online '((t :inherit romacs-ui-success))
  "Online or active connection indicator.")

(defface romacs-remote-offline '((t :inherit romacs-ui-muted))
  "Offline peer indicator.")

(defface romacs-remote-dim '((t :inherit romacs-ui-muted))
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

;; Not registered by mode: `romacs-remote-mode' is also a global option.
(romacs-mode-menu-annotate-default romacs-remote-mode-map
  :description "Remote" :exit-key "C-g"
  :group "Open"
  romacs-remote-ui-open "Open directory"
  romacs-remote-ui-term "Open terminal"
  :group "Host"
  romacs-remote-ui-ping "Ping host"
  romacs-remote-ui-deploy "Deploy helper"
  romacs-remote-ui-disconnect "Disconnect"
  romacs-remote-disconnect-all "Disconnect all"
  :group "Move"
  romacs-list-next "Next host"
  romacs-list-previous "Previous host"
  :group "List"
  romacs-remote-refresh "Refresh hosts"
  describe-mode "Describe mode"
  quit-window "Close view")

(defvar-local romacs-remote--peers nil "The Tailscale peers last heard of.")
(defvar-local romacs-remote--answered nil "Whether Tailscale answered when last asked.")
(defvar-local romacs-remote--asking nil
  "The request Tailscale has not answered yet, (PROCESS), or nil.")
(defvar-local romacs-remote--layout nil
  "The widths of the columns drawn: (NAME . ((SECTION WIDTH...)...)).
A column that has no room is nil.")

(define-derived-mode romacs-remote-mode romacs-list-mode "Romacs-Remote"
  "Major mode for inspecting and launching `romacs-remote' sessions.
\\{romacs-remote-mode-map}"
  (setq-local romacs-list-redraw-function #'romacs-remote--redraw
              romacs-list-line-function #'romacs-remote--line
              romacs-list-stop-function #'romacs-remote--host-p
              header-line-format '((:eval (romacs-remote--header))))
  (add-hook 'post-command-hook #'romacs-remote--show-heading nil t)
  (add-hook 'kill-buffer-hook #'romacs-remote--stop-asking nil t)
  (add-hook 'change-major-mode-hook #'romacs-remote--stop-asking nil t))

(defun romacs-remote--header ()
  "The dashboard's keys, those that fit."
  (romacs-view-keys-after " " '((romacs-remote-ui-open . "open")
                                (romacs-remote-ui-term . "term")
                                (romacs-remote-ui-ping . "ping")
                                (romacs-remote-ui-deploy . "deploy")
                                (romacs-remote-ui-disconnect . "disconnect")
                                (romacs-remote-refresh . "refresh"))))

(defun romacs-remote--ui-row-target ()
  "The host's row on the current dashboard line, or signal."
  (let ((row (romacs-list-row)))
    (if (romacs-remote--host-p row) row (user-error "Move to a host first"))))

(defconst romacs-remote--none "–" "What stands for a value there is none of.")

(defun romacs-remote--format-rtt (rtt-us)
  "Format microsecond RTT-US as a readable millisecond string."
  (cond ((<= rtt-us 0) romacs-remote--none)
        ((< rtt-us 1000) (format "%.2f ms" (/ (float rtt-us) 1000.0)))
        (t (format "%.1f ms" (/ (float rtt-us) 1000.0)))))

(defun romacs-remote--format-cache (hits misses)
  "Format cache HITS and MISSES as a hit-rate percentage."
  (let ((total (+ hits misses)))
    (if (zerop total) romacs-remote--none (format "%d%%" (/ (* 100 hits) total)))))

;;; Rows, from what is known of the hosts

(defun romacs-remote--host-p (row)
  "Whether ROW is a host, not a section's heading or the note under one."
  (eq (plist-get row :kind) 'host))

(defun romacs-remote--host (id path name mark &rest columns)
  "The row of the host NAME at PATH: MARK before it, COLUMNS after it.
ID is (SECTION KEY . REST), KEY what the host's connection goes by.  Each
of COLUMNS is (RANK VALUE FACE LABEL): VALUE in FACE, and a LABEL before
it, which puts VALUE to the right.  The higher its RANK, the sooner a
column goes where there is no room for all."
  (list :id id :kind 'host :key (cadr id) :path path :name name :mark mark :columns columns))

(defun romacs-remote--mark (up)
  "The mark of a host that is UP, or is not."
  (if up (propertize "●" 'face 'romacs-remote-online) (propertize "○" 'face 'romacs-remote-offline)))

(defun romacs-remote--connection-row (connection)
  "The row of CONNECTION, one of `romacs--remote-connections'."
  (cl-destructuring-bind (&key key home alive transport backend rtt-us rpcs cache-hits cache-misses &allow-other-keys)
      connection
    (romacs-remote--host (list 'connections key) (format "/%s:%s" key home) key (romacs-remote--mark alive)
                         `(2 ,transport romacs-remote-dim) `(3 ,backend romacs-remote-dim)
                         `(1 ,(romacs-remote--format-rtt rtt-us) romacs-remote-value "rtt")
                         `(5 ,(number-to-string rpcs) romacs-remote-dim "rpcs")
                         `(6 ,(romacs-remote--format-cache cache-hits cache-misses) romacs-remote-dim "cache"))))

(defun romacs-remote--peer-row (peer)
  "The row of the Tailscale PEER.  Its address is in its id, as machines
may share a name."
  (cl-destructuring-bind (&key name online ip os relay &allow-other-keys) peer
    (romacs-remote--host (list 'tailscale (concat "tailscale:" name) ip) (format "/tailscale:%s:~/" name)
                         name (romacs-remote--mark online)
                         `(1 ,ip romacs-remote-value) `(2 ,os romacs-remote-dim)
                         `(4 ,(if (string-empty-p relay) "direct" (concat "relay:" relay)) romacs-remote-dim))))

(defun romacs-remote--ssh-row (host)
  "The row of HOST, an alias in `~/.ssh/config'."
  (romacs-remote--host (list 'ssh (concat "ssh:" host)) (format "/ssh:%s:~/" host) host ""))

;; No `romacs-icon' role has a shape for these that is no disc, which
;; beside the marks would read as one more of them.
(defun romacs-remote--glyph (name)
  "The glyph Nerd Fonts names NAME as a heading's icon, or nil without icons."
  (when (romacs-icons-p)
    (propertize (string (romacs-icons-glyph name)) 'face '(romacs-ui-section-heading romacs-icon))))

(defun romacs-remote--section (section title icon hosts note)
  "SECTION's rows: its heading, and HOSTS or without any NOTE.
The heading is TITLE with ICON, a `romacs-icon' role or a string."
  (cons (list :id (list section) :kind 'section :name title :icon icon :count (length hosts))
        (or hosts (list (list :id (list section 'note) :kind 'note :name note)))))

(defun romacs-remote--rows (connections peers hosts note)
  "The dashboard's rows of CONNECTIONS, Tailscale PEERS and ssh HOSTS.
NOTE says why there is no peer."
  (append (romacs-remote--section 'connections "Connections" (romacs-remote--glyph "nf-md-power_plug_outline")
                                  (mapcar #'romacs-remote--connection-row connections) "None")
          '((:id (tailscale gap) :kind gap))
          (romacs-remote--section 'tailscale "Tailscale peers" (romacs-remote--glyph "nf-md-share_variant_outline")
                                  (mapcar #'romacs-remote--peer-row peers) note)
          '((:id (ssh gap) :kind gap))
          (romacs-remote--section 'ssh "SSH config hosts" 'term (mapcar #'romacs-remote--ssh-row hosts) "None")))

;;; Columns

(defconst romacs-remote--head 5 "The columns before a name: its mark's.")
(defconst romacs-remote--gap 2 "The columns between two fields.")

(defun romacs-remote--column-width (column)
  "The columns COLUMN, one of a host's, takes."
  (pcase-let ((`(,_ ,value ,_ ,label) column))
    (+ (string-width value) (if label (1+ (string-width label)) 0))))

(defun romacs-remote--taken (widths)
  "The columns WIDTHS, some of them nil, take with the gap before each."
  (apply #'+ (mapcar (lambda (w) (if w (+ w romacs-remote--gap) 0)) widths)))

(defun romacs-remote--fit (ranks widths room)
  "WIDTHS of columns by their RANKS, nil for each that ROOM has no place for.
The columns go whole, the highest rank first."
  (let ((widths (copy-sequence widths)))
    (while (> (romacs-remote--taken widths) (max 0 room))
      (let ((worst (cl-loop with at = nil for w in widths for rank in ranks for i from 0
                            when (and w (or (null at) (> rank (nth at ranks)))) do (setq at i)
                            finally return at)))
        (setf (nth worst widths) nil)))
    widths))

(defun romacs-remote--section-widths (hosts room)
  "The widths of the columns of HOSTS, each a host's, that fit in ROOM."
  (romacs-remote--fit (mapcar #'car (car hosts))
                      (apply #'cl-mapcar
                             (lambda (&rest column) (apply #'max (mapcar #'romacs-remote--column-width column)))
                             hosts)
                      room))

(defun romacs-remote--lay-out (rows width)
  "The `romacs-remote--layout' of ROWS in lines WIDTH wide.
Names start and end at one place in every section: they take as much as
the longest, or what the columns leave.  Columns go only where they would
leave names less than a third of the line.  A host without columns has
the line for its name, and no say here."
  (let* ((hosts (seq-filter (lambda (row) (plist-get row :columns)) rows))
         (longest (apply #'max 1 (mapcar (lambda (row) (string-width (plist-get row :name))) hosts)))
         (room (max 0 (- width romacs-remote--head)))
         (sections (mapcar (lambda (group)
                             (cons (car group)
                                   (romacs-remote--section-widths (mapcar (lambda (row) (plist-get row :columns)) (cdr group))
                                                                  (- room (min longest (max 16 (/ width 3)))))))
                           (seq-group-by (lambda (row) (car (plist-get row :id))) hosts))))
    (cons (min longest (- room (apply #'max 0 (mapcar (lambda (section) (romacs-remote--taken (cdr section))) sections))))
          sections)))

(defun romacs-remote--column (column width)
  "COLUMN, one of a host's, as text WIDTH wide.
After a label numbers end at one place, and what is none starts there."
  (pcase-let* ((`(,_ ,value ,face ,label) column)
               (value (propertize value 'face face)))
    (if label
        (concat (propertize label 'face 'romacs-remote-dim)
                (if (equal value romacs-remote--none) (concat " " value)
                  (string-pad value (- width (string-width label)) nil t)))
      value)))

(defun romacs-remote--host-line (row width)
  "The host's ROW as a line WIDTH wide, in the columns of its section."
  (pcase-let* ((columns (plist-get row :columns))
               (`(,shared . ,sections) romacs-remote--layout)
               (room (max 0 (- width romacs-remote--head)))
               (name-width (if columns shared room))
               (widths (alist-get (car (plist-get row :id)) sections))
               (more (1- romacs-remote--gap)))
    (romacs-list-cells
     (cons (cons (lambda (_) (propertize (romacs-truncate (plist-get row :name) name-width) 'face 'romacs-remote-host))
                 (min (+ name-width more) room))
           (cl-loop for column in columns for w in widths
                    when w collect (let ((text (romacs-remote--column column w))) (cons (lambda (_) text) (+ w more)))))
     ;; The last column's gap is past the line, where it says nothing.
     row (+ width more)
     (concat "  " (plist-get row :mark)
             ;; Marks differ in width: names start where the columns say.
             (propertize " " 'display `(space :align-to ,romacs-remote--head))))))

(defun romacs-remote--line (row width)
  "ROW as a line WIDTH wide."
  (pcase row
    ((map (:kind 'gap)) "")
    ((map (:kind 'section) :name :icon :count) (romacs-ui-section-heading name :icon icon :count count :open t :rule t))
    ((map (:kind 'note) :name) (romacs-truncate (propertize (concat (make-string romacs-remote--head ?\s) name) 'face 'romacs-remote-dim) width))
    (_ (romacs-remote--host-line row width))))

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
  (cond (romacs-remote--asking "Asking Tailscale...")
        (romacs-remote--answered "No peers")
        (t "Tailscale does not answer")))

;;; Drawing

(defun romacs-remote--heir (id old new)
  "The host among the ids NEW for one that was on ID, among the ids OLD.
ID itself when it is still there.  Else the row that took its place in its
section, else the one before, else the nearest in another section."
  (let ((at (seq-position old id)))
    (if (or (member id new) (null at)) id
      (cdr (seq-find (lambda (place) (member (cdr place) new))
                     (sort (seq-map-indexed (lambda (other i) (cons i other)) old)
                           :key (lambda (place)
                                  (pcase-let ((`(,i . (,section . ,_)) place))
                                    (list (if (eq section (car id)) 0 1)
                                          (if (and (eq section (car id)) (< i at)) 1 0)
                                          (abs (- i at)))))))))))

(defun romacs-remote--place (id old new)
  "Move to the host for one that was on the row ID.
OLD and NEW are the ids of the hosts before and now.  Point is never left
on a heading while there is a host."
  (goto-char (point-min))
  (romacs-list-goto (romacs-remote--heir id old new))
  (unless (romacs-remote--host-p (romacs-list-row))
    (romacs-list-next 1)
    (unless (romacs-remote--host-p (romacs-list-row)) (romacs-list-previous 1))))

(defun romacs-remote--host-ids (rows)
  "The ids of the hosts in ROWS."
  (mapcar (lambda (row) (plist-get row :id)) (seq-filter #'romacs-remote--host-p rows)))

(defun romacs-remote--redraw (&optional refresh)
  "Draw the dashboard anew, each window showing it on the host it was on.
With REFRESH, ask Tailscale for its peers too; until it answers, those
last heard of stay."
  (when refresh (romacs-remote--ask))
  (let* ((rows (romacs-remote--rows (romacs--remote-connections) romacs-remote--peers
                                    (romacs--remote-ssh-hosts) (romacs-remote--peers-note)))
         (old (romacs-remote--host-ids (romacs-list-shown-rows)))
         (new (romacs-remote--host-ids rows))
         (here (plist-get (romacs-list-row) :id))
         (selection (romacs-list-selection)))
    (setq romacs-remote--layout (romacs-remote--lay-out rows (romacs-list-columns (current-buffer))))
    (romacs-list-keep-places (lambda (_window) (plist-get (romacs-list-row) :id))
                             (lambda (_window id) (romacs-remote--place id old new))
                             (lambda () (romacs-list-render (current-buffer) rows)))
    (romacs-remote--place here old new)
    (romacs-list-reselect selection)
    (romacs-list-highlight)))

(defun romacs-remote--show-heading ()
  "After row motion, show the heading over a section's first host."
  (when (memq this-command '(romacs-list-next romacs-list-previous)) (romacs-list-show-whole 0)))

(defun romacs-remote-refresh ()
  "Refresh the `*romacs-remote*' dashboard buffer."
  (interactive nil romacs-remote-mode)
  (romacs-remote--redraw t))

;;; Commands

(defun romacs-remote--act (function)
  "Call FUNCTION with the host's row at point, refresh, return its value.
FUNCTION may wait for the host, and the dashboard be killed meanwhile,
or its buffer be put to another use."
  (let ((dashboard (current-buffer)))
    (prog1 (funcall function (romacs-remote--ui-row-target))
      (when (buffer-live-p dashboard)
        (with-current-buffer dashboard
          (when (derived-mode-p 'romacs-remote-mode) (romacs-remote-refresh)))))))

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
