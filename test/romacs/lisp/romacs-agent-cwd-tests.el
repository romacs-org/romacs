;;; romacs-agent-cwd-tests.el --- A task whose directory is gone -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
(require 'ert)
(require 'cl-lib)
(require 'romacs-agent-test-state)
(require 'romacs-mcp)

;; Loading romacs-agent installs romacs-agent-tools: the endpoint's
;; registrations are left as they were.
(let ((romacs-mcp-call-function romacs-mcp-call-function)
      (romacs-mcp-tools (copy-alist romacs-mcp-tools)))
  (require 'romacs-agent)
  (require 'romacs-agent-claude)
  (require 'romacs-agent-codex))

(require 'romacs-agent-test-attached)

(defconst romacs-agent-cwd-tests--id "cccccccc-0000-4000-8000-000000000000")

(defmacro romacs-agent-cwd-tests--with (&rest body)
  "BODY with `root' a directory removed after, `home' a Claude Code
configuration directory under it, `gone' a task directory under `parent',
which exists, and `session' a Claude session last run in `gone', which
no longer does; `notes' collects what it journals."
  (declare (indent 0))
  `(let* ((root (file-truename (make-temp-file "romacs-cwd-" t)))
          (home (expand-file-name "claude" root))
          (parent (expand-file-name "repo" root))
          (gone (expand-file-name "agent-1" parent))
          (session (romacs-agent--make :id romacs-agent-cwd-tests--id :harness 'claude :config-dir home
                                       :cwd gone :dir (expand-file-name "session" root) :turns 1))
          (notes nil))
     (make-directory parent t)
     (unwind-protect
         (cl-letf (((symbol-function 'romacs-agent--note) (lambda (_session note) (push note notes))))
           ,@body)
       (delete-directory root t))))

(defun romacs-agent-cwd-tests--project (home directory &optional name)
  "DIRECTORY's Claude Code project under HOME, or NAME in it."
  (let ((project (expand-file-name (concat "projects/" (romacs-agent--claude-project directory)) home)))
    (if name (expand-file-name name project) project)))

(defun romacs-agent-cwd-tests--write (file text)
  (make-directory (file-name-directory file) t)
  (with-temp-file file (insert text)))

(defun romacs-agent-cwd-tests--read (file)
  (with-temp-buffer (insert-file-contents file) (buffer-string)))

(defun romacs-agent-cwd-tests--conversation (home directory text)
  "A transcript of TEXT, and a tool result beside it, in DIRECTORY's project."
  (let ((id romacs-agent-cwd-tests--id))
    (romacs-agent-cwd-tests--write (romacs-agent-cwd-tests--project home directory (concat id ".jsonl")) text)
    (romacs-agent-cwd-tests--write (romacs-agent-cwd-tests--project home directory (concat id "/result.txt")) text)))

;;; The pure parts

(ert-deftest romacs-agent-cwd-nearest-directory ()
  "The directory itself while it is there, else its nearest parent that
is, else the root."
  (let ((there '("/a" "/a/b/c")))
    (cl-flet ((exists (dir) (member dir there)))
      (should (equal (romacs-agent--nearest-directory "/a/b/c/" #'exists) "/a/b/c"))
      (should (equal (romacs-agent--nearest-directory "/a/b/c/d/e" #'exists) "/a/b/c"))
      (should (equal (romacs-agent--nearest-directory "/a/x/y" #'exists) "/a"))
      (should (equal (romacs-agent--nearest-directory "/z/y" #'ignore) "/")))))

(ert-deftest romacs-agent-cwd-note ()
  "The note names both directories and ends its line: the message it
leads starts on a line of its own.  Lost, it says the conversation did
not follow."
  (let ((note (romacs-agent--cwd-note "/w/repo/agent-1" "/w/repo" nil))
        (lost (romacs-agent--cwd-note "/w/repo/agent-1" "/w/repo" t)))
    (should (string-search "/w/repo/agent-1 no longer exists" note))
    (should (string-search "runs from /w/repo " note))
    (should (string-suffix-p "\n" note))
    (should-not (string-search "could not follow" note))
    (should (string-search "could not follow" lost))
    (should (string-suffix-p "\n" lost))))

(ert-deftest romacs-agent-cwd-with-note ()
  "A note goes after a brief waiting, once."
  (let ((session (romacs-agent--make :id "v")))
    (setf (romacs-agent-brief session) (romacs-agent--with-note nil "n\n"))
    (should (equal (romacs-agent-brief-text session) "n\n"))
    (setf (romacs-agent-brief session) (romacs-agent--with-note '(:brief "Renewed.\n\n") "n\n"))
    (should (equal (romacs-agent-brief-text session) "Renewed.\n\nn\n"))
    (setf (romacs-agent-brief session) (romacs-agent--with-note (romacs-agent-brief session) "n\n"))
    (should (equal (romacs-agent-brief-text session) "Renewed.\n\nn\n"))))

(ert-deftest romacs-agent-cwd-claude-project ()
  "Claude Code's project of a directory: every character but an ASCII
letter or digit a hyphen, as its projects/ directory names show."
  (should (equal (romacs-agent--claude-project "/home/u/.cache/x_y.z/")
                 "-home-u--cache-x-y-z")))

;;; Moving

(ert-deftest romacs-agent-cwd-rehome ()
  "A Claude session whose directory is gone runs from its nearest
parent: the transcript and the directory beside it in the old
directory's project are copied into the parent's, whatever other copy
is newer, the originals left as they were; its next message carries the
note, and the move is journaled, once."
  (romacs-agent-cwd-tests--with
    (let ((id romacs-agent-cwd-tests--id))
      (romacs-agent-cwd-tests--conversation home gone "old project\n")
      ;; Newer, elsewhere: not its conversation as run in GONE.
      (romacs-agent-cwd-tests--conversation home root "elsewhere\n")
      (set-file-times (romacs-agent-cwd-tests--project home gone (concat id ".jsonl")) (time-subtract nil 600))
      (romacs-agent--rehome session)
      (should (equal (romacs-agent-cwd session) parent))
      (should (equal (romacs-agent-brief-text session) (romacs-agent--cwd-note gone parent nil)))
      (should (equal (mapcar (lambda (n) (list (gethash "type" n) (gethash "from" n) (gethash "to" n) (gethash "lost" n)))
                             notes)
                     (list (list "cwd" gone parent :false))))
      (should (equal (romacs-agent-cwd-tests--read (romacs-agent-cwd-tests--project home parent (concat id ".jsonl")))
                     "old project\n"))
      (should (equal (romacs-agent-cwd-tests--read (romacs-agent-cwd-tests--project home parent (concat id "/result.txt")))
                     "old project\n"))
      (should (equal (romacs-agent-cwd-tests--read (romacs-agent-cwd-tests--project home gone (concat id ".jsonl")))
                     "old project\n"))
      ;; Its directory there now: nothing more.
      (romacs-agent--rehome session)
      (should (= (length notes) 1))
      (should (equal (romacs-agent-brief-text session) (romacs-agent--cwd-note gone parent nil))))))

(ert-deftest romacs-agent-cwd-resume-refuses-a-missing-worktree ()
  (romacs-agent-cwd-tests--with
    (let ((branch "agent/isolated"))
      (setf (romacs-agent-options session) (list :worktree gone :branch branch))
      (cl-letf (((symbol-function 'romacs-agent--check-resume) #'ignore)
                ((symbol-function 'romacs-agent--launch-attempt) #'ignore))
        (let ((text (error-message-string (should-error (romacs-agent-resume session) :type 'user-error))))
          (should (string-search gone text))
          (should (string-search branch text))))
      (should (equal (romacs-agent-cwd session) gone))
      (should-not notes))))

(ert-deftest romacs-agent-cwd-task-send-after-removal ()
  (dolist (driver '(codex claude agy))
    (romacs-agent-cwd-tests--with
      (let ((sender (romacs-agent--make :id "parent" :harness driver))
            (number-file (romacs-agent-sent--number-file session))
            observed relaunched)
        (setf (romacs-agent-harness session) driver
              (romacs-agent-options session) (list :parent "parent" :worktree gone)
              (romacs-agent-state session) 'idle)
        (make-directory home)
        (make-directory (romacs-agent-dir session))
        (romacs-agent-test-attach session t)
        (cl-letf (((symbol-function 'romacs-agent--check-companions) #'ignore)
                  ((symbol-function 'romacs-agent-tools--ack) (lambda (_) (romacs-mcp--object)))
                  ((symbol-function 'romacs-agent-messages--append) (lambda (entry) (push entry observed)))
                  ((symbol-function 'romacs-agent--relaunch) (lambda (&rest _) (setq relaunched t))))
          (cl-flet ((send (mode) (romacs-agent-tools--message-to sender session "go" mode)))
            (let ((error-text (format "Cannot resume from the missing directory %s. Restore worktree %s (branch unrecorded) or relocate the session explicitly" gone gone)))
              (should (equal (error-message-string (should-error (send "queue") :type 'user-error)) error-text))
              (should-not (romacs-agent-queue session))
              (should-not observed)
              (should-not (gethash session romacs-agent-sent--numbers))
              (should-not (file-exists-p number-file))
              (setf (romacs-agent-state session) 'running)
              (let ((accepted (send "queue")))
                (should (equal (gethash "delivery" accepted) "queued"))
                (should (eql (gethash "messageNumber" accepted) 1)))
              (let ((original (car (romacs-agent-queue session))))
                (dolist (state '(idle ended detached ended))
                  (setf (romacs-agent-state session) state
                        (romacs-agent-input-seq session) (if (eq state 'idle) 0 1))
                  (when (eq state 'detached) (delete-process (romacs-agent-connection session)))
                  (should (equal (error-message-string (should-error (send "replace") :type 'user-error)) error-text))
                  (should (equal (romacs-agent-queue session) (list original)))
                  (should (eql (gethash session romacs-agent-sent--numbers) 1))
                  (should (eql (romacs-agent-sent--kept-number number-file) 1))
                  (should (= (length observed) 1))
                  (should-not relaunched))))))))))

(ert-deftest romacs-agent-cwd-rehome-keeps-brief ()
  "A brief already waiting (a renewal's) keeps its place: the note
follows it.  Codex files no conversation by directory: nothing copied."
  (let* ((root (file-truename (make-temp-file "romacs-cwd-" t)))
         (gone (expand-file-name "gone" root))
         (session (romacs-agent--make :id "dddddddd-0000-4000-8000-000000000000" :harness 'codex
                                      :cwd gone :brief '(:brief "Renewed.\n\n") :dir (expand-file-name "session" root))))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-agent--note) #'ignore))
          (romacs-agent--rehome session)
          (should (equal (romacs-agent-cwd session) root))
          (should (equal (romacs-agent-brief-text session)
                         (concat "Renewed.\n\n" (romacs-agent--cwd-note gone root nil)))))
      (delete-directory root t))))

(ert-deftest romacs-agent-cwd-copy-fails-then-retries ()
  "A copy that fails leaves nothing in the new project and the session
where it was; the next resume copies it whole.  A copy already there is
whole: kept, never written over or merged into."
  (romacs-agent-cwd-tests--with
    (let* ((id romacs-agent-cwd-tests--id)
           (transcript (romacs-agent-cwd-tests--project home parent (concat id ".jsonl")))
           (beside (romacs-agent-cwd-tests--project home parent id))
           (copy (symbol-function 'copy-file)))
      (romacs-agent-cwd-tests--conversation home gone "whole\n")
      (cl-letf (((symbol-function 'copy-file)
                 (lambda (&rest args)
                   ;; A partial copy, then the disk is full.
                   (with-temp-file (nth 1 args) (insert "part"))
                   (signal 'file-error (list "Writing" "No space left on device")))))
        (should-error (romacs-agent--rehome session) :type 'file-error))
      (should (equal (romacs-agent-cwd session) gone))
      (should-not (romacs-agent-brief-text session))
      (should-not notes)
      (should-not (file-exists-p transcript))
      (should (equal (directory-files (romacs-agent-cwd-tests--project home parent) nil "\\`[^.]") nil))
      (should (equal (romacs-agent-cwd-tests--read (romacs-agent-cwd-tests--project home gone (concat id ".jsonl")))
                     "whole\n"))
      ;; A copy beside it made whole meanwhile: kept as it is.
      (romacs-agent-cwd-tests--write (expand-file-name "mine.txt" beside) "mine")
      (cl-letf (((symbol-function 'copy-file) copy))
        (romacs-agent--rehome session))
      (should (equal (romacs-agent-cwd session) parent))
      (should (equal (romacs-agent-cwd-tests--read transcript) "whole\n"))
      (should (equal (directory-files beside nil "\\`[^.]") '("mine.txt")))
      (should (= (length notes) 1)))))

(ert-deftest romacs-agent-cwd-long-project-lost ()
  "A directory whose project name Claude Code would cut and hash: no
copy is made, and the note says the conversation could not follow."
  (romacs-agent-cwd-tests--with
    ;; Just past Claude Code's bound, whatever ROOT's length: a fixed
    ;; padding under a long TMPDIR makes a name the file system refuses.
    (let* ((pad (max 2 (- (+ romacs-agent--claude-project-max 4)
                          (length (romacs-agent--claude-project root)))))
           (long (expand-file-name (make-string (- pad (/ pad 2)) ?l)
                                   (expand-file-name (make-string (/ pad 2) ?k) root)))
           (gone (expand-file-name "agent-1" long)))
      (make-directory long t)
      (setf (romacs-agent-cwd session) gone)
      (romacs-agent-cwd-tests--conversation home gone "whole\n")
      (should (> (length (romacs-agent--claude-project long)) romacs-agent--claude-project-max))
      (should (eq (romacs-agent--claude-cwd-copies home session (list gone) long) 'lost))
      (romacs-agent--rehome session)
      (should (equal (romacs-agent-cwd session) long))
      (should (equal (romacs-agent-brief-text session) (romacs-agent--cwd-note gone long t)))
      (should (eq (gethash "lost" (car notes)) t))
      (should-not (file-exists-p (romacs-agent-cwd-tests--project home long)))
      (should-not (member "--resume" (romacs-agent-cwd-tests--claude-argv session))))))

;;; Finding its conversation

(ert-deftest romacs-agent-cwd-log-is-looked-for-in-its-project-first ()
  "The chat and the launch read one transcript: its directory's, asking
no other project, even beside a copy that sorts first.  Not there, or no
local directory, every project is asked each time, and no remote host."
  (romacs-agent-cwd-tests--with
    (let* ((id romacs-agent-cwd-tests--id) (asked 0)
           (exists (symbol-function 'file-exists-p))
           (at (lambda (dir) (romacs-agent-cwd-tests--project home dir (concat id ".jsonl"))))
           (find (lambda ()
                   (setq asked 0)
                   (cl-letf (((symbol-function 'file-exists-p)
                              (lambda (file) (cl-incf asked) (funcall exists file))))
                     (let* ((seg (list :harness 'claude :id id :config-dir home))
                            (chat (car (plist-get (romacs-agent-history--resolve-segment session seg) :paths))))
                       (when chat (should (equal (romacs-agent--claude-log-path session) chat)))
                       chat)))))
      (setf (romacs-agent-harness-session session) id)
      (dotimes (i 20) (make-directory (expand-file-name (format "projects/-0-%d" i) home) t))
      (should-not (funcall find))
      (romacs-agent-cwd-tests--conversation home parent "copy\n")
      (should (equal (funcall find) (funcall at parent)))
      (romacs-agent-cwd-tests--conversation home gone "live\n")
      (should (equal (funcall find) (funcall at gone)))
      (should (= asked 2))
      ;; Recorded through a link: filed under what it resolves to.
      (make-symbolic-link parent (expand-file-name "link" root))
      (setf (romacs-agent-cwd session) (expand-file-name "link/agent-1" root))
      (should (equal (funcall find) (funcall at gone)))
      (should (= asked 2))
      (dolist (dir (list nil "/ssh:nowhere.invalid:~/repo" (concat gone (make-string 200 ?x))))
        (setf (romacs-agent-cwd session) dir)
        (cl-letf (((symbol-function 'tramp-file-name-handler)
                   (lambda (operation &rest args)
                     (if (eq operation 'file-remote-p) "/ssh:nowhere.invalid:"
                       (ert-fail (list 'remote operation args))))))
          (should (equal (funcall find) (funcall at parent))))))))

;;; Its conversation where Claude Code looks, or begun anew

(defun romacs-agent-cwd-tests--claude-argv (session)
  "SESSION's Claude Code command line as its resume makes it."
  (make-directory (romacs-agent-dir session) t)
  (romacs-agent--claude-argv session (romacs-agent--conversation-p session)))

(ert-deftest romacs-agent-cwd-symlinked-directory ()
  "A directory recorded through a link: Claude Code filed the
conversation under the path it resolves to, which is where its copy is
taken from."
  (romacs-agent-cwd-tests--with
    (let ((id romacs-agent-cwd-tests--id)
          (link (expand-file-name "link" root)))
      (make-symbolic-link parent link)
      (setf (romacs-agent-cwd session) (expand-file-name "agent-1" link))
      (romacs-agent-cwd-tests--conversation home gone "physical\n")
      (romacs-agent--rehome session)
      (should (equal (romacs-agent-cwd session) parent))
      (should (equal (romacs-agent-cwd-tests--read (romacs-agent-cwd-tests--project home parent (concat id ".jsonl")))
                     "physical\n"))
      (should (eq (gethash "lost" (car notes)) :false))
      (should (equal (romacs-agent--native-id session) id))
      (should (member "--resume" (romacs-agent-cwd-tests--claude-argv session))))))

(ert-deftest romacs-agent-cwd-lost-begins-anew ()
  "A conversation found under no name of its directory begins anew where
the task now runs, under a new id its manifest names: its command line
resumes none, the note says so, and the journal names the conversation
it leaves.  Its journal note keeps that across a restart."
  (romacs-agent-cwd-tests--with
    (let ((id romacs-agent-cwd-tests--id)
          (manifest (expand-file-name "manifest.json" (romacs-agent-dir session))))
      (romacs-agent-cwd-tests--write manifest (format "{\"id\":%S,\"cwd\":%S,\"harnessSession\":null}" id gone))
      (romacs-agent--rehome session)
      (should (equal (romacs-agent-cwd session) parent))
      (should (eq (gethash "lost" (car notes)) t))
      (should (equal (gethash "conversation" (car notes)) id))
      (should (equal (gethash "anew" (car notes)) (romacs-agent--native-id session)))
      (let ((kept (json-parse-string (romacs-agent-cwd-tests--read manifest))))
        (should (equal (gethash "harnessSession" kept) (romacs-agent--native-id session)))
        (should (equal (gethash "cwd" kept) parent)))
      (should (equal (romacs-agent-brief-text session) (romacs-agent--cwd-note gone parent t)))
      (let ((native (romacs-agent--native-id session))
            (argv (romacs-agent-cwd-tests--claude-argv session)))
        (should-not (equal native id))
        (should (romacs-agent--uuid-p native))
        (should-not (member "--resume" argv))
        (should (equal (cadr (member "--session-id" argv)) native)))
      ;; Replayed, its note begins it anew again, until a prompt.
      (setf (romacs-agent-driver-state session) nil)
      (romacs-agent--record session (json-parse-string
                                     (format "{\"seq\":1,\"note\":{\"type\":\"cwd\",\"from\":%S,\"to\":%S,\"lost\":true}}"
                                             gone parent)))
      (should (eq (romacs-agent--claude-head session) 'fresh)))))

(ert-deftest romacs-agent-cwd-lost-replayed-keeps-new-id ()
  "A journal folded whole, an earlier run's init naming the old
conversation and then a move that began a new one: its next launch
begins the new one, never the old."
  (romacs-agent-cwd-tests--with
    (let* ((id romacs-agent-cwd-tests--id)
           (anew "eeeeeeee-0000-4000-8000-000000000000")
           (manifest (expand-file-name "manifest.json" (romacs-agent-dir session))))
      (romacs-agent-cwd-tests--write manifest (format "{\"id\":%S,\"harnessSession\":%S}" id anew))
      (setf (romacs-agent-cwd session) parent (romacs-agent-harness-session session) anew)
      (romacs-agent--record session (json-parse-string
                                     (format "{\"seq\":1,\"out\":{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":%S,\"model\":\"m\"}}" id)))
      (should (equal (romacs-agent--native-id session) id))
      (romacs-agent--record session (json-parse-string
                                     (format "{\"seq\":2,\"note\":{\"type\":\"cwd\",\"from\":%S,\"to\":%S,\"lost\":true,\"conversation\":%S,\"anew\":%S}}"
                                             gone parent id anew)))
      (let ((argv (romacs-agent-cwd-tests--claude-argv session)))
        (should-not (member "--resume" argv))
        (should (equal (cadr (member "--session-id" argv)) anew)))
      (should (equal (gethash "harnessSession" (json-parse-string (romacs-agent-cwd-tests--read manifest))) anew)))))

(ert-deftest romacs-agent-cwd-lost-fork-begins-anew ()
  "A fork not yet spoken to, its directory gone and its conversation lost,
begins anew under a new id: it forks no source, resumes nothing."
  (romacs-agent-cwd-tests--with
    (let ((source "ffffffff-0000-4000-8000-000000000000"))
      (setf (romacs-agent-options session) (list :fork source) (romacs-agent-turns session) 0)
      (should (romacs-agent--claude-forking session))
      (romacs-agent--rehome session)
      (should (eq (gethash "lost" (car notes)) t))
      (let ((argv (romacs-agent-cwd-tests--claude-argv session)))
        (should-not (member "--resume" argv))
        (should-not (member "--fork-session" argv))
        (should-not (member source argv))
        (should (equal (cadr (member "--session-id" argv)) (romacs-agent--native-id session)))
        (should-not (equal (romacs-agent--native-id session) romacs-agent-cwd-tests--id))))))

;;; Not written to a harness in a directory gone

(ert-deftest romacs-agent-cwd-steer-waits ()
  "A steer into a turn under way goes to it while its directory is
there; gone, it waits for the turn's end, never written to that run."
  (romacs-agent-cwd-tests--with
    (let ((item (romacs-agent-item "say hi" :kind 'now)))
      (setf (romacs-agent-item-turn item) 3 (romacs-agent-state session) 'running (romacs-agent-turns session) 3
            (romacs-agent-queue session) (list item) (romacs-agent-cwd session) parent)
      (cl-letf (((symbol-function 'romacs-agent--open-p) (lambda (_session _token) t))
                ((symbol-function 'romacs-agent--steerable-p) (lambda (_session) t)))
        (should (eq (romacs-agent--next-item session) item))
        (setf (romacs-agent-cwd session) gone)
        (should-not (romacs-agent--next-item session))
        (should-not (romacs-agent--stranded-p session))
        ;; Nor a renewal's continuation.
        (setf (romacs-agent-queue session) nil)
        (cl-letf (((symbol-function 'romacs-agent--renewal-item) (lambda (_session) item)))
          (should-not (romacs-agent--next-item session))
          (setf (romacs-agent-cwd session) parent)
          (should (eq (romacs-agent--next-item session) item)))))))

(ert-deftest romacs-agent-cwd-stranded-relaunch ()
  "A message waiting for a live harness whose directory is gone runs it
again instead of going to it, never cutting a turn under way: the turn
ends first.  A directory there, or nothing waiting, changes nothing."
  (let* ((root (make-temp-file "romacs-cwd-" t))
         (session (romacs-agent--make :id "ffffffff-0000-4000-8000-000000000000" :harness 'claude
                                      :state 'running :cwd (expand-file-name "gone" root)))
         (relaunched 0) (sent 0))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-agent--open-p) (lambda (_session _token) t))
                  ((symbol-function 'romacs-agent--relaunch) (lambda (_session) (cl-incf relaunched)))
                  ((symbol-function 'romacs-agent--dispatch-one) (lambda (_session) (cl-incf sent) nil)))
          (romacs-agent--dispatch session)
          (should (= relaunched 0))
          (setf (romacs-agent-queue session) (list (romacs-agent-item "say hi")))
          (romacs-agent--dispatch session)
          (should (= relaunched 0))
          (setf (romacs-agent-state session) 'idle)
          (romacs-agent--dispatch session)
          (should (= relaunched 1))
          (should (= sent 2))
          (setf (romacs-agent-cwd session) root)
          (romacs-agent--dispatch session)
          (should (= relaunched 1))
          (should (= sent 3)))
      (delete-directory root t))))

;;; The relaunch

(defmacro romacs-agent-cwd-tests--relaunching (stop &rest body)
  "BODY with `session' attached and a message waiting, its relaunch's
stop STOP (a function of the session and what follows the stop), and
`launches' counting its launches."
  (declare (indent 1))
  `(romacs-agent-cwd-tests--with
     (setf (romacs-agent-connection session) (make-pipe-process :name "romacs-agent-cwd-test" :noquery t)
           (romacs-agent-caught-up session) t
           (romacs-agent-driver-state session) (list :ready t))
     (make-directory (romacs-agent-dir session) t)
     (process-put (romacs-agent-connection session) 'romacs-agent session)
     (setf (romacs-agent-queue session) (list (romacs-agent-item "say hi")) (romacs-agent-cwd session) parent)
     (let ((launches 0))
       (cl-letf (((symbol-function 'romacs-agent--stop-then) ,stop)
                 ((symbol-function 'romacs-agent--check-resume) #'ignore)
                 ((symbol-function 'romacs-agent--reattach-later) #'ignore)
                 ((symbol-function 'romacs-agent--launch-attempt)
                  (lambda (session _launch)
                    (remhash (romacs-agent-id session) romacs-agent--resuming)
                    (cl-incf launches))))
         ,@body))))

(ert-deftest romacs-agent-cwd-stranded-worktree-after-turn ()
  (let (stop timers errors)
    (romacs-agent-cwd-tests--relaunching (lambda (&rest _) (setq stop t))
      (setf (romacs-agent-queue session) nil
            (romacs-agent-options session) (list :worktree gone)
            (romacs-agent-cwd session) gone
            (romacs-agent-state session) 'running)
      (romacs-agent--check-continuation session)
      (should (eq (romacs-agent-tools--tell session "later" 'queue) 'queued))
      (let ((romacs-agent--sessions (make-hash-table :test #'equal))
            (romacs-agent--dispatching nil)
            (romacs-agent-event-functions
             (list (lambda (_ event) (when (eq (plist-get event :type) 'error) (push (plist-get event :text) errors))))))
        (puthash (romacs-agent-id session) session romacs-agent--sessions)
        (romacs-agent--apply-driver-state session '(:initialized t))
        (cl-letf (((symbol-function 'run-at-time) (lambda (_ _repeat fn &rest args) (push (cons fn args) timers))))
          (let ((result (romacs-mcp--object "type" "result" "subtype" "success" "result" "ok")))
            (romacs-agent--record session (romacs-mcp--object "seq" 2 "out" result)))
          (should (eq (romacs-agent-state session) 'idle))
          (let ((pending (nreverse timers)))
            (setq timers nil)
            (dolist (timer pending) (apply (car timer) (cdr timer))))
          (should-not timers)))
      (should-not stop)
      (should (process-live-p (romacs-agent-connection session)))
      (should-not (gethash session romacs-agent--relaunching))
      (should-not (romacs-agent--held-p session))
      (should (= (length (romacs-agent-queue session)) 1))
      (should (= (length errors) 1))
      (should (string-search gone (car errors))))))

(ert-deftest romacs-agent-cwd-worktree-removed-before-promised-resume ()
  (dolist (armed '(nil t))
    (romacs-agent-cwd-tests--with
      (make-directory (romacs-agent-dir session))
      (setf (romacs-agent-options session) (list :worktree parent)
            (romacs-agent-cwd session) parent
            (romacs-agent-provider session) "claude"
            (romacs-agent-state session) 'idle)
      (romacs-agent-test-attach session t)
      (let* (errors recovered
             (romacs-agent--recover-writes-function (lambda (s) (setq recovered s)))
             (romacs-agent-event-functions
              (list (lambda (_ event) (when (eq (plist-get event :type) 'error) (push (plist-get event :text) errors))))))
        (cl-letf (((symbol-function 'romacs-agent--stop-harness) #'ignore))
          (romacs-agent-stop session)
          (when armed (setf (romacs-agent-pending-selection session) (list :state 'armed :model "new")))
          (romacs-agent-send session "after" nil nil nil nil t))
        (delete-directory parent)
        (delete-process (romacs-agent-connection session))
        (romacs-agent--connection-closed session)
        (should (eq recovered session))
        (should (= (length errors) 1))
        (should (string-search parent (car errors)))
        (should (= (length (romacs-agent-queue session)) 1))
        (should-error (romacs-agent-resume session t) :type 'user-error)))))

(ert-deftest romacs-agent-cwd-worktree-removed-before-selection-resume ()
  (dolist (retry '(nil t))
    (romacs-agent-cwd-tests--with
      (make-directory (romacs-agent-dir session))
      (setf (romacs-agent-options session) (list :worktree parent :model "a")
            (romacs-agent-cwd session) parent
            (romacs-agent-provider session) "claude"
            (romacs-agent-host-socket session) (expand-file-name "host.sock" root)
            (romacs-agent-state session) 'idle
            (romacs-agent-pending-selection session) (list :state 'armed :model "b"))
      (romacs-agent-test-attach session t)
      (let* (then timer errors
             (romacs-agent-event-functions
              (list (lambda (_ event) (when (eq (plist-get event :type) 'error) (push (plist-get event :text) errors))))))
        (cl-letf (((symbol-function 'romacs-agent--stop-then) (lambda (_ next) (setq then next))))
          (romacs-agent--restart session))
        (romacs-agent-send session "after" nil nil nil nil t)
        (delete-directory parent)
        (when retry
          (cl-letf (((symbol-function 'run-at-time)
                     (lambda (_ _repeat fn &rest args) (setq timer (lambda () (apply fn args))))))
            (funcall then)))
        (delete-process (romacs-agent-connection session))
        (unless retry (romacs-agent--connection-closed session))
        (should (string-search parent (error-message-string
                                     (should-error (romacs-agent--check-continuation session) :type 'user-error))))
        (funcall (if retry timer then))
        (when retry (romacs-agent--connection-closed session))
        (should (= (length errors) 1))
        (should (string-search parent (car errors)))
        (should (= (length (romacs-agent-queue session)) 1))
        (should-not (gethash session romacs-agent--relaunching))
        (should-not (romacs-agent-pending-selection session))))))

(ert-deftest romacs-agent-cwd-worktree-limit-reset ()
  (romacs-agent-cwd-tests--with
    (let* ((romacs-agent--sessions (make-hash-table :test #'equal))
           (romacs-agent-tools--resumes (make-hash-table :test #'eq))
           (errors nil)
           (romacs-agent-event-functions
            (list (lambda (_ event) (when (eq (plist-get event :type) 'error) (push (plist-get event :text) errors))))))
      (make-directory (romacs-agent-dir session))
      (puthash (romacs-agent-id session) session romacs-agent--sessions)
      (setf (romacs-agent-state session) 'idle
            (romacs-agent-options session) (list :worktree gone)
            (romacs-agent-provider session) "claude"
            (romacs-agent-limited session) '(:provider "claude"))
      (romacs-agent-test-attach session t)
      (romacs-agent-tools--put-resume session '(1 . timer))
      (cl-letf (((symbol-function 'romacs-agent--next-account) (lambda (&rest _) "claude"))
                ((symbol-function 'romacs-agent-tools--keep-resume) #'ignore)
                ((symbol-function 'romacs-agent--stop-then) (lambda (&rest _) (ert-fail "Stopped a live task"))))
        (romacs-agent-tools--resume session 1))
      (should-not (romacs-agent-resume-time session))
      (should-not (romacs-agent-queue session))
      (should (string-search gone (car errors))))))

(ert-deftest romacs-agent-cwd-worktree-removed-during-stop ()
  (let (then errors)
    (romacs-agent-cwd-tests--relaunching (lambda (_ next) (setq then next))
      (setf (romacs-agent-options session) (list :worktree parent))
      (romacs-agent--relaunch session)
      (delete-directory parent)
      (delete-process (romacs-agent-connection session))
      (let ((romacs-agent-event-functions
             (list (lambda (_ event) (when (eq (plist-get event :type) 'error) (push (plist-get event :text) errors))))))
        (funcall then))
      (should-not (gethash session romacs-agent--relaunching))
      (should-not (romacs-agent--held-p session))
      (should (zerop launches))
      (should (string-search parent (car errors))))))

(ert-deftest romacs-agent-cwd-worktree-owner-stopped-mid-turn ()
  (romacs-agent-cwd-tests--with
    (make-directory (romacs-agent-dir session))
    (romacs-agent-test-attach session t)
    (romacs-agent--set-stopped session t)
    (setf (romacs-agent-state session) 'ended
          (romacs-agent-input-seq session) 2
          (romacs-agent-options session) (list :worktree gone))
    (should (string-search gone (error-message-string
                                 (should-error (romacs-agent--check-continuation session) :type 'user-error))))))

(ert-deftest romacs-agent-cwd-worktree-leave-bypass ()
  (let (then errors)
    (romacs-agent-cwd-tests--relaunching (lambda (_ next) (setq then next))
      (setf (romacs-agent-harness session) 'agy
            (romacs-agent-state session) 'idle
            (romacs-agent-options session) (list :mode "bypass" :worktree gone)
            (romacs-agent-cwd session) gone
            (romacs-agent-queue session) nil
            (romacs-agent-driver-state session) '(:ready t :bypass t))
      (romacs-agent-set-mode session "default")
      (should (equal (gethash "mode" (car notes)) "default"))
      (should (equal (plist-get (romacs-agent-options session) :mode) "default"))
      (should then)
      (should (romacs-agent--held-p session))
      (delete-process (romacs-agent-connection session))
      (let ((romacs-agent-event-functions
             (list (lambda (_ event) (when (eq (plist-get event :type) 'error) (push (plist-get event :text) errors))))))
        (funcall then))
      (should (string-search gone (car errors)))
      (should (zerop launches))
      (should-not (romacs-agent--held-p session)))))

(defmacro romacs-agent-cwd-tests--listening (sender &rest body)
  "BODY with SESSION listening but unattached, ORIGINAL waiting from SENDER.
`refuse' checks a failed send and the continuation check for the same task."
  (declare (indent 1))
  `(romacs-agent-cwd-tests--with
     (let* ((socket (expand-file-name "host.sock" root))
            (server (make-network-process :name "cwd-test" :family 'local :server t :service socket :noquery t))
            (sender ,sender)
            (status (expand-file-name "status.json" (romacs-agent-dir session)))
            observed)
       (make-directory (romacs-agent-dir session))
       (setf (romacs-agent-host-socket session) socket
             (romacs-agent-options session) (list :parent "lead" :worktree gone))
       (let* ((previous (romacs-agent-tools--message (romacs-agent-tools--kind sender session) sender))
              (original (romacs-agent-item "previous" :kind 'next :messages (list previous))))
         (romacs-agent--enqueue session original)
         (unwind-protect
             (cl-letf (((symbol-function 'romacs-agent-tools--ack) (lambda (_) (romacs-mcp--object)))
                       ((symbol-function 'romacs-agent-messages--append) (lambda (entry) (push entry observed))))
               (cl-flet ((refuse (mode)
                           (let ((err (should-error (romacs-agent-tools--message-to sender session "new" mode)
                                                    :type 'user-error)))
                             (should (string-search gone (error-message-string err)))
                             (should (equal err (should-error (romacs-agent--check-continuation session) :type 'user-error))))
                           (should-not (romacs-agent-connection session))
                           (should (equal (romacs-agent-queue session) (list original)))
                           (should-not observed)))
                 ,@body))
           (when-let* ((process (romacs-agent-connection session)))
             (set-process-sentinel process nil)
             (delete-process process))
           (delete-process server))))))

(ert-deftest romacs-agent-cwd-healthy-worktree-while-restarting ()
  (romacs-agent-cwd-tests--with
    (setf (romacs-agent-state session) 'detached
          (romacs-agent-cwd session) parent
          (romacs-agent-options session) (list :worktree parent)
          (romacs-agent-pending-selection session) (list :state 'restarting))
    (cl-letf (((symbol-function 'romacs-agent--read-status) (lambda (_) (ert-fail "Read status on a healthy worktree")))
              ((symbol-function 'romacs-agent--listening-p) (lambda (_) (ert-fail "Probed a healthy worktree"))))
      (romacs-agent--check-continuation session)
      (romacs-agent--continue session t))))

(ert-deftest romacs-agent-cwd-worktree-finished-while-detached ()
  (romacs-agent-cwd-tests--listening (romacs-agent--make :id "lead" :harness 'claude)
    (setf (romacs-agent-state session) 'detached
          (romacs-agent-seq session) 3
          (romacs-agent-input-seq session) 3)
    (dolist (report (list (romacs-mcp--object "state" "idle" "seq" 6 "doneSeq" 6)
                          (romacs-mcp--object "state" "idle" "turnSeq" :null "doneSeq" 0)
                          (romacs-mcp--object "state" "ask" "attention" 1 "turnSeq" 3 "doneSeq" 6)
                          (romacs-mcp--object "state" "exited" "turnSeq" 3 "doneSeq" 0)))
      (romacs-agent--write-json status report)
      (dolist (mode '("queue" "replace"))
        (refuse mode)
        (should-not (gethash session romacs-agent-sent--numbers))
        (should-not (file-exists-p (romacs-agent-sent--number-file session)))))
    (romacs-agent--write-json status (romacs-mcp--object "state" "ask" "attention" 1 "turnSeq" 7 "doneSeq" 6))
    (romacs-agent--check-continuation session)
    (romacs-agent--write-json status (romacs-mcp--object "state" "running" "seq" 7 "turnSeq" 7 "doneSeq" 6))
    (let ((answer (romacs-agent-tools--message-to sender session "new" "replace")))
      (should (equal (gethash "delivery" answer) "queued"))
      (should (eql (gethash "messageNumber" answer) 1)))
    (should-not (memq original (romacs-agent-queue session)))))

(ert-deftest romacs-agent-cwd-worktree-listening-socket ()
  (romacs-agent-cwd-tests--listening (romacs-agent--make :id "peer" :harness 'claude :options '(:parent "lead"))
    (dolist (state '(idle ended detached))
      (setf (romacs-agent-state session) state
            (romacs-agent-input-seq session) (when (eq state 'ended) 3))
      (refuse "replace"))
    (romacs-agent--write-json status (romacs-mcp--object "state" "running"))
    (romacs-agent--check-continuation session)
    (let ((answer (romacs-agent-tools--message-to sender session "later" "interrupt")))
      (should (equal (gethash "delivery" answer) "queued"))
      (should (string-search "reconnecting" (gethash "deliveryReason" answer))))
    (should (process-live-p (romacs-agent-connection session)))
    (romacs-agent--check-continuation session)))

(ert-deftest romacs-agent-cwd-send-rehomes-ordinary-task ()
  (let (then)
    (romacs-agent-cwd-tests--relaunching (lambda (_session next) (setq then next))
      (setf (romacs-agent-queue session) nil
            (romacs-agent-cwd session) gone
            (romacs-agent-state session) 'idle)
      (should (eq (romacs-agent-tools--tell session "go" 'queue) 'queued))
      (should then)
      (delete-process (romacs-agent-connection session))
      (funcall then)
      (should (equal (romacs-agent-cwd session) parent))
      (should (= launches 1)))))

(ert-deftest romacs-agent-cwd-relaunch-tools ()
  "A surviving pre-catalog harness resumes once with its queued message."
  (let ((then nil))
    (romacs-agent-cwd-tests--relaunching (lambda (_session next) (setq then next))
      (setf (romacs-agent-restored-tools session) 'unknown
            (romacs-agent-state session) 'idle)
      (let ((item (car (romacs-agent-queue session))))
        (romacs-agent--dispatch session)
        (should then)
        (should (zerop launches))
        (delete-process (romacs-agent-connection session))
        (funcall then)
        (should (= launches 1))
        (should (equal (list item) (romacs-agent-queue session)))))))

(ert-deftest romacs-agent-cwd-relaunch-settled ()
  "A settled task given a message goes on: its relaunch resumes it."
  (let ((then nil))
    (romacs-agent-cwd-tests--relaunching (lambda (_session next) (setq then next))
      (setf (romacs-agent-settled-seq session) romacs-agent--inactive-settlement)
      (should (romacs-agent-settled-p session))
      (romacs-agent--relaunch session)
      (delete-process (romacs-agent-connection session))
      (funcall then)
      (should (= launches 1)))))

(ert-deftest romacs-agent-cwd-relaunch-cancelled ()
  "A task cancelled while its relaunch stops it is not resumed."
  (let ((then nil))
    (romacs-agent-cwd-tests--relaunching (lambda (_session next) (setq then next))
      (romacs-agent--relaunch session)
      (setf (romacs-agent-cancelled session) t)
      (delete-process (romacs-agent-connection session))
      (funcall then)
      (should (= launches 0)))))

(ert-deftest romacs-agent-cwd-relaunch-resumes-once ()
  "A detached run's stop ends its attachment, whose end would resume a
stopped session with a message waiting, and the relaunch resumes it too:
one resume, after what the relaunch runs first."
  (let ((before 0))
    (romacs-agent-cwd-tests--relaunching
        (lambda (session next)
          (let ((connection (romacs-agent-connection session)))
            (romacs-agent--set-stopped session t)
            (delete-process connection)
            (romacs-agent--sentinel connection "killed\n")
            (funcall next)))
      (romacs-agent--relaunch session (lambda () (cl-incf before)))
      (should (= before 1))
      (should (= launches 1))
      ;; A later look of the relaunch's finds it resumed.
      (romacs-agent--resume-when-gone session 0)
      (should (= launches 1)))))

(ert-deftest romacs-agent-cwd-relaunch-quit-stopping ()
  "A quit while a relaunch stops its run ends it as a failed stop does:
messages stay held, and the chat says how to go on."
  (let (errors quit)
    (romacs-agent-cwd-tests--relaunching (lambda (&rest _) (signal 'quit nil))
      (let ((romacs-agent-event-functions
             (list (lambda (_ event) (when (eq (plist-get event :type) 'error) (push (plist-get event :text) errors))))))
        (condition-case nil (romacs-agent--relaunch session) (quit (setq quit t))))
      (should (equal (list :quit quit :token (gethash session romacs-agent--relaunching)
                           :held (and (romacs-agent--held-p session) t) :errors errors)
                     '(:quit t :token nil :held t
                       :errors ("Its harness did not stop for the relaunch: stop it, then resume it"))))
      (delete-process (romacs-agent-connection session)))))

;;; The note across a restart

(ert-deftest romacs-agent-cwd-note-replayed ()
  "Replayed, a move's note waits again for the next message, once, until
an input takes it; folded live, it leaves the brief to the move."
  (romacs-agent-cwd-tests--with
    (let ((note (lambda (seq)
                  (json-parse-string
                   (format "{\"seq\":%d,\"note\":{\"type\":\"cwd\",\"from\":%S,\"to\":%S,\"lost\":false}}"
                           seq gone parent))))
          (expected (romacs-agent--cwd-note gone parent nil)))
      (romacs-agent--record session (funcall note 1))
      (should (equal (romacs-agent-brief-text session) expected))
      (romacs-agent--record session (funcall note 2))
      (should (equal (romacs-agent-brief-text session) expected))
      (romacs-agent--record-echo session (json-parse-string "{\"romacsBrief\":true}"))
      (should-not (romacs-agent-brief-text session))
      (setf (romacs-agent-caught-up session) t)
      (romacs-agent--record session (funcall note 3))
      (should-not (romacs-agent-brief-text session)))))

;;; romacs-agent-cwd-tests.el ends here
