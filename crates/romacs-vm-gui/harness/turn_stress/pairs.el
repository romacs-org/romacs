;;; pairs.el --- Operations that must not lose each other's work -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Each keeps state in a file or a buffer that another turn may change
;; while it waits (`turn-stress-start').

;;; Code:
(require 'romacs-agent)
(require 'romacs-agent-store)
(require 'romacs-agent-watch)
(require 'romacs-agent-objective)
(require 'romacs-agent-issues)
(require 'romacs-agent-launch)
(require 'romacs-agent-room)
(require 'romacs-agent-sent)
(require 'romacs-agent-calls)
(require 'romacs-agent-service-commands)
(require 'romacs-attach)
(require 'romacs-browser-url)
(require 'vc-change-marks)
(require 'dired)

(defvar turn-stress-pairs--made 0)

(defun turn-stress-pairs--id ()
  (format "e115b000-0000-4000-8000-%012d" (cl-incf turn-stress-pairs--made)))

(defun turn-stress-pairs--file (name)
  "A path of its own ending in NAME, in a new directory."
  (expand-file-name name (make-temp-file "turn-stress-" t)))

(defun turn-stress-pairs--lines (file)
  (when (file-exists-p file)
    (with-temp-buffer (insert-file-contents file) (split-string (buffer-string) "\n" t))))

;; Agent sessions: the queue, the manifest and the watches.

(defun turn-stress-pairs--put (name position)
  (lambda (id) (romacs-agent-store-queued-put id (romacs-agent-item name :position position :id name))))

(defun turn-stress-pairs--queue (id) (mapcar #'romacs-agent-item-id (romacs-agent-store-queued id)))

(defun turn-stress-pairs--session ()
  (let* ((id (turn-stress-pairs--id)) (dir (expand-file-name id (romacs-agent--state-root)))
         (file (expand-file-name "manifest.json" dir)))
    (make-directory dir t)
    (romacs-agent--write-json
     file (romacs-mcp--object "id" id "harness" "claude" "provider" "claude" "cwd" "/var/tmp/" "title" "Old"
                              "titleAuto" :false "argv" [] "options" (romacs-mcp--object "effort" "high")))
    (let ((session (romacs-agent--of-manifest dir (romacs-agent--read-json file))))
      (setf (romacs-agent-state session) 'idle)
      (puthash id session romacs-agent--sessions)
      (romacs-agent--summary-stale id)
      session)))

(defun turn-stress-pairs--rename (session) (romacs-agent-rename (romacs-agent-id session) "New"))

(defun turn-stress-pairs--objective (session) (romacs-agent-set-objective session "Engine"))

(defun turn-stress-pairs--manifest (session)
  "SESSION's title and objective as a restart would read them."
  (let* ((dir (romacs-agent-dir session))
         (kept (romacs-agent--of-manifest dir (romacs-agent--read-json (expand-file-name "manifest.json" dir)))))
    (list (romacs-agent-title kept) (plist-get (romacs-agent-options kept) :objective))))

(defun turn-stress-pairs--watch (name)
  (lambda (session) (romacs-agent-watch--add session (romacs-agent-watch--interval name 900 "look" 9e9 0 nil))))

(defun turn-stress-pairs--watches (session)
  "SESSION's watches in memory and on disk."
  (list (sort (mapcar (lambda (watch) (plist-get watch :interval))
                      (gethash (romacs-agent-id session) romacs-agent-watch--watches))
              #'string<)
        (sort (mapcar (lambda (watch) (gethash "interval" watch))
                      (append (romacs-agent--read-json (romacs-agent-watch--file session)) nil))
              #'string<)))

;; The numbers a task gives its parent's messages.

(defvar turn-stress-pairs--numbers nil "The numbers given, newest first.")

(defun turn-stress-pairs--numbering ()
  (setq turn-stress-pairs--numbers nil)
  (turn-stress-pairs--session))

(defun turn-stress-pairs--send (session)
  (push (plist-get (romacs-agent-sent-numbered session (list :kind "parent" :text "x")) :number) turn-stress-pairs--numbers))

;; The commands the agent service keeps.

(defun turn-stress-pairs--commands ()
  (let ((file (romacs-agent-service--commands-file)))
    (clrhash romacs-agent-service--commands)
    (clrhash romacs-agent-service--commands-json)
    (when (file-exists-p file) (delete-file file))
    (romacs-agent-service--commands-load)
    file))

(defun turn-stress-pairs--command (key)
  (lambda (_file) (romacs-agent-service--command-put key "digest" "{}" (float-time))))

;; A session's call log, long enough to be compacted as it is read.

(defun turn-stress-pairs--call-log ()
  (let ((session (turn-stress-pairs--id)))
    (make-directory (romacs-agent-tools--dir session) t)
    (setq romacs-agent-tools--kept 2)
    (write-region (mapconcat (lambda (n) (format "{\"key\":\"r:%d\",\"state\":\"running\"}\n" n)) '(1 2 3) "")
                  nil (romacs-agent-tools--log-file session) nil 'silent)
    session))

(defun turn-stress-pairs--call-ends (session)
  (romacs-agent-tools--note session "r:3" (romacs-mcp--object "state" "done" "failed" :false "result" "ok")))

(defun turn-stress-pairs--call-state (session)
  "The state of the call that ended, as SESSION's log has it."
  (let ((table (make-hash-table :test #'equal)))
    (romacs-agent-tools--read-log (romacs-agent-tools--log-file session) table)
    (gethash "state" (gethash "r:3" table))))

;; What is known of an account's limits.

(defun turn-stress-pairs--room ()
  ;; A trial before may have left a write waiting for the file's lock.
  (cancel-function-timers #'romacs-agent--with-lock)
  (clrhash romacs-agent--room)
  (setq romacs-agent--room-loaded t)
  (when (file-exists-p (romacs-agent--room-file)) (delete-file (romacs-agent--room-file)))
  "claude")

(defun turn-stress-pairs--room-of-another ()
  "As if another server had kept codex's limits."
  (turn-stress-pairs--room)
  (with-temp-file (romacs-agent--room-file)
    (prin1 `(("codex" :time 1 :windows (,(romacs-agent-usage-window "five_hour" 10.0 4100000000)))) (current-buffer)))
  "codex")

(defun turn-stress-pairs--report (window &optional provider)
  (lambda (own)
    (romacs-agent-note-room (or provider own) (list :time 1 :windows (list (romacs-agent-usage-window window 10.0 4100000000))))))

(defun turn-stress-pairs--limits (provider)
  "The windows known of PROVIDER."
  (sort (mapcar #'car (plist-get (gethash provider romacs-agent--room) :windows)) #'string<))

;; A tray of attachments.

(defun turn-stress-pairs--tray ()
  (let ((directory (file-name-directory (turn-stress-pairs--file "x"))))
    (dolist (name '("a" "b")) (write-region "x" nil (expand-file-name name directory) nil 'silent))
    (with-current-buffer (generate-new-buffer "tray")
      (setq default-directory directory)
      (romacs-attach-tray-setup :consumer (car (hash-table-keys romacs-attach--consumers)) :redisplay #'ignore)
      (current-buffer))))

(defun turn-stress-pairs--attach (name)
  (lambda (buffer) (with-current-buffer buffer (romacs-attach-files (list (expand-file-name name))))))

(defun turn-stress-pairs--attached (buffer)
  (sort (mapcar (lambda (item) (plist-get item :name)) (buffer-local-value 'romacs-attach-items buffer)) #'string<))

;; The issue log, just over the size it is put aside at.

(defun turn-stress-pairs--issue-log ()
  (let ((file (romacs-agent-issues--file)))
    (make-directory (file-name-directory file) t)
    (when (file-exists-p (concat file ".1")) (delete-file (concat file ".1")))
    (setq romacs-agent-issues--limit 200)
    (write-region (mapconcat (lambda (n) (format "{\"kind\":\"old%d\",\"text\":\"%s\"}\n" n (make-string 90 ?x))) '(1 2 3) "")
                  nil file nil 'silent)
    file))

(defun turn-stress-pairs--issue (kind) (lambda (_file) (romacs-agent-issues-record kind nil)))

(defun turn-stress-pairs--issues (file)
  (sort (mapcar (lambda (line) (gethash "kind" (json-parse-string line)))
                (append (turn-stress-pairs--lines file) (turn-stress-pairs--lines (concat file ".1"))))
        #'string<))

;; The browser's history, about to be compacted.

(defun turn-stress-pairs--history ()
  (let ((file (turn-stress-pairs--file "history")))
    (setq romacs-browser-history-file file romacs-browser-history-max 5 romacs-browser--history-loaded nil)
    (write-region (mapconcat (lambda (n) (format "http://old/%d\tOld\n" n)) (number-sequence 1 10) "") nil file nil 'silent)
    (romacs-browser--history-candidates)
    file))

(defun turn-stress-pairs--visit (url) (lambda (_file) (romacs-browser-history-add url "New")))

(defun turn-stress-pairs--visited (file)
  "Which of the two new visits FILE has."
  (let ((lines (turn-stress-pairs--lines file)))
    (mapcar (lambda (url) (and (member (concat url "\tNew") lines) t)) '("http://a/" "http://b/"))))

;; Reviewed marks.

(defun turn-stress-pairs--file-of-marks () (turn-stress-pairs--file "reviewed"))

(defun turn-stress-pairs--mark (key)
  (lambda (file) (vc-change-marks-update file (lambda (marks) (vc-change-marks-set marks key t)))))

(defun turn-stress-pairs--marks (file)
  "FILE's marks as a view has them and as they are on disk."
  (mapcar (lambda (marks) (sort (mapcar #'car (hash-table-keys (plist-get marks :reviewed))) #'string<))
          (list (vc-change-marks-read file) (vc-change-marks-parse (vc-change-marks--text file)))))

;; Dired, with one file marked.

(defun turn-stress-pairs--dired ()
  (let ((file (turn-stress-pairs--file "marked")))
    (write-region "x" nil file nil 'silent)
    (with-current-buffer (dired-noselect (file-name-directory file))
      (dired-goto-file file)
      (dired-mark 1)
      (current-buffer))))

(defun turn-stress-pairs--revert (buffer) (with-current-buffer buffer (revert-buffer)))

(defun turn-stress-pairs--marked (buffer)
  (with-current-buffer buffer (mapcar #'file-name-nondirectory (dired-get-marked-files nil 'marked))))

(defconst turn-stress-pairs
  `(("queue: put, put" turn-stress-pairs--id ,(turn-stress-pairs--put "a" 1) ,(turn-stress-pairs--put "b" 2)
     turn-stress-pairs--queue)
    ("manifest: rename, objective" turn-stress-pairs--session turn-stress-pairs--rename turn-stress-pairs--objective
     turn-stress-pairs--manifest atomic)
    ("manifest: objective, rename" turn-stress-pairs--session turn-stress-pairs--objective turn-stress-pairs--rename
     turn-stress-pairs--manifest atomic)
    ("manifest: launch, rename" turn-stress-pairs--session ,(lambda (session) (romacs-agent--manifest session nil))
     turn-stress-pairs--rename turn-stress-pairs--manifest atomic)
    ("watch: add, add" turn-stress-pairs--session ,(turn-stress-pairs--watch "a") ,(turn-stress-pairs--watch "b")
     turn-stress-pairs--watches atomic)
    ("numbers: send, send" turn-stress-pairs--numbering turn-stress-pairs--send turn-stress-pairs--send
     ,(lambda (_session) (sort (copy-sequence turn-stress-pairs--numbers) #'<)) atomic)
    ("commands: put, put" turn-stress-pairs--commands ,(turn-stress-pairs--command "a") ,(turn-stress-pairs--command "b")
     ,(lambda (file) (sort (hash-table-keys (romacs-agent--read-json file)) #'string<)) atomic)
    ("call log: compact, end" turn-stress-pairs--call-log romacs-agent-tools--load turn-stress-pairs--call-ends
     turn-stress-pairs--call-state atomic)
    ("usage: report, report" turn-stress-pairs--room ,(turn-stress-pairs--report "five_hour") ,(turn-stress-pairs--report "seven_day")
     turn-stress-pairs--limits)
    ("usage: merge, report" turn-stress-pairs--room-of-another ,(turn-stress-pairs--report "five_hour" "claude")
     ,(turn-stress-pairs--report "seven_day")
     turn-stress-pairs--limits)
    ("tray: attach, attach" turn-stress-pairs--tray ,(turn-stress-pairs--attach "a") ,(turn-stress-pairs--attach "b")
     turn-stress-pairs--attached)
    ("issue log: full, full" turn-stress-pairs--issue-log ,(turn-stress-pairs--issue 'a) ,(turn-stress-pairs--issue 'b)
     turn-stress-pairs--issues)
    ("browser history: visit, visit" turn-stress-pairs--history ,(turn-stress-pairs--visit "http://a/")
     ,(turn-stress-pairs--visit "http://b/") turn-stress-pairs--visited)
    ("vc marks: set, set" turn-stress-pairs--file-of-marks ,(turn-stress-pairs--mark '("a" . 1))
     ,(turn-stress-pairs--mark '("b" . 1)) turn-stress-pairs--marks)
    ("dired: revert, revert" turn-stress-pairs--dired turn-stress-pairs--revert turn-stress-pairs--revert
     turn-stress-pairs--marked))
  "The pairs `turn_stress_live.py' checks.")

(provide 'pairs)
;;; pairs.el ends here
