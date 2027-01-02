;;; romacs-remote-tests.el --- ERT tests for native `romacs-remote' -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'ert-x)
(require 'cl-lib)
(require 'dired)
(require 'dired-aux)
(require 'romacs-remote)
(require 'romacs-remote-ui)
(require 'tramp)

(ert-deftest romacs-remote-test-path-syntax-and-tramp-compat ()
  "Remote path parsing, `file-remote-p', `file-local-name', and TRAMP shim."
  (should (equal (file-remote-p "/ssh:thanos@theodora#2222:/etc/hosts")
                 "/ssh:thanos@theodora#2222:"))
  (should (equal (file-remote-p "/ssh:thanos@theodora#2222:/etc/hosts" 'method) "ssh"))
  (should (equal (file-remote-p "/ssh:thanos@theodora#2222:/etc/hosts" 'user) "thanos"))
  (should (equal (file-remote-p "/ssh:thanos@theodora#2222:/etc/hosts" 'host) "theodora"))
  (should (equal (file-remote-p "/ssh:thanos@theodora#2222:/etc/hosts" 'localname) "/etc/hosts"))
  (should (equal (file-remote-p "/tailscale:racknerd:/var/log" 'method) "tailscale"))
  (should (equal (file-local-name "/tailscale:racknerd:/var/log") "/var/log"))
  (should-not (file-remote-p "/etc/hosts"))
  (should-not (file-remote-p "/:/ssh:quoted:/tmp"))
  (let ((vec (tramp-dissect-file-name "/ssh:alice@box#2200:/srv/app")))
    (should (tramp-file-name-p vec))
    (should (equal (tramp-file-name-method vec) "ssh"))
    (should (equal (tramp-file-name-user vec) "alice"))
    (should (equal (tramp-file-name-host vec) "box"))
    (should (equal (tramp-file-name-port vec) "2200"))
    (should (equal (tramp-file-name-localname vec) "/srv/app"))
    (should (equal (tramp-make-tramp-file-name vec) "/ssh:alice@box#2200:/srv/app"))))

(ert-deftest romacs-remote-test-file-remote-p-never-reads-the-name ()
  "CONNECTED `never' answers from the name, keeping the local name's properties."
  (let* ((file (concat "/ssh:romacs-unconnected:/src/"
                       (propertize "*" 'romacs-test-mark t) ".el"))
         (local (file-remote-p file 'localname 'never)))
    (should (equal (file-remote-p file nil 'never) "/ssh:romacs-unconnected:"))
    (should (equal local "/src/*.el"))
    (should (get-text-property 5 'romacs-test-mark local))
    (should (get-text-property 5 'romacs-test-mark (file-remote-p file 'localname)))
    (should-not (file-remote-p file 'localname t))))

(ert-deftest romacs-remote-test-mock-file-io-dir-and-vc ()
  "End-to-end file I/O, directory listing, Dired, and VC probe over `/mock:'."
  (let* ((tmp (make-temp-file "romacs-remote-ert-" t))
         (rdir (concat "/mock:local:" tmp "/"))
         (rfile (concat rdir "notes.txt")))
    (unwind-protect
        (progn
          (make-directory (concat rdir ".git") t)
          (with-temp-buffer
            (insert "line one\nline two\n")
            (write-region (point-min) (point-max) rfile nil 'silent))
          (should (file-exists-p rfile))
          (should (file-regular-p rfile))
          (should (file-directory-p rdir))
          (should (file-readable-p rfile))
          (should (file-writable-p rfile))
          (with-temp-buffer
            (insert-file-contents rfile t)
            (should (equal (buffer-string) "line one\nline two\n"))
            (should (equal buffer-file-name rfile))
            (should (verify-visited-file-modtime (current-buffer))))
          (let ((entries (directory-files-and-attributes rdir)))
            (should (assoc "notes.txt" entries)))
          (with-temp-buffer
            (insert-directory rdir "-al" nil t)
            (should (string-match-p "notes\\.txt" (buffer-string))))
          ;; Copy, rename, symlink, delete
          (let ((copy-path (concat rdir "copy.txt"))
                (moved-path (concat rdir "moved.txt"))
                (link-path (concat rdir "link.txt")))
            (copy-file rfile copy-path t)
            (should (file-exists-p copy-path))
            (rename-file copy-path moved-path t)
            (should-not (file-exists-p copy-path))
            (should (file-exists-p moved-path))
            (make-symbolic-link "moved.txt" link-path t)
            (should (equal (file-symlink-p link-path) "moved.txt"))
            (delete-file link-path)
            (delete-file moved-path)
            (should-not (file-exists-p moved-path)))
          ;; Compound open-probe detects Git root in 1 RTT
          (let ((probe (romacs--remote-open-probe rfile t)))
            (should (eq (plist-get probe :vc-kind) 'Git))
            (should (plist-get probe :readable))))
      (ignore-errors (delete-directory tmp t)))))

(defun romacs-remote-test--dired-names ()
  "The names this Dired buffer lists, in order."
  (save-excursion
    (goto-char (point-min))
    (let ((names nil))
      (while (not (eobp))
        (when-let* ((name (dired-get-filename 'verbatim t))) (push name names))
        (forward-line 1))
      (nreverse names))))

(defmacro romacs-remote-test--with-listed-directory (dir &rest body)
  "Run BODY with DIR a remote directory whose size, date and name orders differ."
  (declare (indent 1) (debug t))
  `(let* ((tmp (make-temp-file "romacs-remote-ls-" t))
          (,dir (concat "/mock:local:" tmp "/")))
     (unwind-protect
         (progn
           (pcase-dolist (`(,name ,size ,time) '((".a" 10 300) ("aaa" 20 100) ("bbb" 900000 200) ("ccc" 30 400)))
             (let ((file (expand-file-name name tmp)))
               (write-region (make-string size ?x) nil file nil 'silent)
               (set-file-times file time)))
           (make-directory (expand-file-name "sub" tmp))
           (write-region "inner" nil (expand-file-name "sub/inner" tmp) nil 'silent)
           (set-file-times (expand-file-name "sub" tmp) 50)
           ,@body)
       (dolist (buffer (dired-buffers-for-dir ,dir)) (kill-buffer buffer))
       (delete-directory tmp t))))

(ert-deftest romacs-remote-test-dired-follows-its-switches ()
  "Sorting and choosing what Dired lists works on a remote directory."
  (romacs-remote-test--with-listed-directory dir
    (cl-flet ((names (switches)
                (dired-sort-other switches)
                (delete "." (delete ".." (romacs-remote-test--dired-names)))))
      (with-current-buffer (dired-noselect dir "-al")
        (should (equal (delete "." (delete ".." (romacs-remote-test--dired-names)))
                       '(".a" "aaa" "bbb" "ccc" "sub")))
        (dired-sort-toggle)
        (should (equal (delete "." (delete ".." (romacs-remote-test--dired-names)))
                       '("ccc" ".a" "bbb" "aaa" "sub")))
        (should (equal (names "-l") '("aaa" "bbb" "ccc" "sub")))
        (should (equal (names "-lr") '("sub" "ccc" "bbb" "aaa")))
        (should (equal (names "-lrt") '("sub" "aaa" "bbb" "ccc")))
        (should (equal (car (names "-lS")) "bbb"))
        (should (equal (names "-l --group-directories-first") '("sub" "aaa" "bbb" "ccc")))
        (should (equal (names "-lh") '("aaa" "bbb" "ccc" "sub")))
        (should (string-match-p "879k" (buffer-string)))
        (should (equal (names "-lR") '("aaa" "bbb" "ccc" "sub" "inner")))
        (should (dired-goto-file (concat dir "sub/inner")))))))

(ert-deftest romacs-remote-test-dired-reverts-a-file-list-past-a-missing-name ()
  "A list of files keeps those left when one is deleted, as a local one does."
  (romacs-remote-test--with-listed-directory dir
    (write-region "x" nil (concat dir "c[1]") nil 'silent)
    (with-current-buffer (dired-noselect (list dir "ccc" "aaa" "c[1]" "bbb") "-l")
      (should (equal (romacs-remote-test--dired-names) '("ccc" "aaa" "c[1]" "bbb")))
      (delete-file (concat dir "aaa"))
      (delete-file (concat dir "c[1]"))
      (revert-buffer)
      (should (equal (romacs-remote-test--dired-names) '("ccc" "bbb"))))
    (should-error (insert-directory (concat dir "gone/") "-l" nil t) :type 'file-error)))

(ert-deftest romacs-remote-test-grouping-directories-asks-nothing-of-links ()
  "Directories first costs no round trip a link: its target is not asked."
  (romacs-remote-test--with-listed-directory dir
    (make-symbolic-link "sub" (concat dir "link"))
    (let ((asked 0))
      (cl-letf* ((stat (symbol-function 'romacs-remote--file-directory-p))
                 ((symbol-function 'romacs-remote--file-directory-p)
                  (lambda (file) (when (string-suffix-p "/sub" file) (cl-incf asked)) (funcall stat file))))
        (with-temp-buffer
          (setq default-directory dir)
          (insert-directory dir "-l --group-directories-first" nil t)
          (should (< (progn (goto-char 1) (search-forward " sub\n")) (progn (goto-char 1) (search-forward " aaa\n"))))))
      (should (= asked 0)))))

(ert-deftest romacs-remote-test-dired-lists-wildcards-and-single-files ()
  "A wildcard lists its matches, and a new file is added by its own name."
  (romacs-remote-test--with-listed-directory dir
    (with-current-buffer (dired-noselect (concat dir "[ab]*") "-lt")
      (should (equal (romacs-remote-test--dired-names) '("bbb" "aaa"))))
    (with-current-buffer (dired-noselect (list dir "ccc" "aaa") "-l")
      (should (equal (romacs-remote-test--dired-names) '("ccc" "aaa"))))
    (with-current-buffer (dired-noselect dir "-l")
      (write-region "new" nil (concat dir "new") nil 'silent)
      (dired-add-file (concat dir "new"))
      (should (dired-goto-file (concat dir "new"))))))

;; Copy and rename refusals

(defun romacs-remote-test--contents (file)
  "FILE's text."
  (with-temp-buffer (insert-file-contents file) (buffer-string)))

(defun romacs-remote-test--write (file text)
  "Make FILE hold TEXT."
  (with-temp-buffer (insert text) (write-region nil nil file nil 'silent)))

(ert-deftest romacs-remote-test-copy-rename-refuse-existing-target ()
  "Remote `copy-file' and `rename-file' never replace an existing target
unasked: OK-IF-ALREADY-EXISTS nil refuses, and an integer refuses
when the question is declined, as GNU's do."
  (let* ((tmp (make-temp-file "romacs-remote-ert-" t))
         (rdir (concat "/mock:local:" tmp "/"))
         (local (expand-file-name "local.txt" tmp))
         (source (concat rdir "source.txt"))
         (target (concat rdir "target.txt"))
         (local-target (expand-file-name "local-target.txt" tmp)))
    (unwind-protect
        (progn
          (romacs-remote-test--write local "new")
          (romacs-remote-test--write source "new")
          (romacs-remote-test--write target "old")
          (romacs-remote-test--write local-target "old")
          (dolist (ok '(nil 1))
            (cl-letf (((symbol-function 'yes-or-no-p) #'ignore))
              (should-error (copy-file local target ok) :type 'file-already-exists)
              (should-error (copy-file source target ok) :type 'file-already-exists)
              (should-error (copy-file source local-target ok) :type 'file-already-exists)
              (should-error (rename-file source target ok) :type 'file-already-exists)))
          (should (equal (romacs-remote-test--contents target) "old"))
          (should (equal (romacs-remote-test--contents local-target) "old"))
          (should (file-exists-p source))
          (copy-file local target t)
          (should (equal (romacs-remote-test--contents target) "new")))
      (ignore-errors (delete-directory tmp t)))))

(ert-deftest romacs-remote-test-destination-appears-during-read ()
  "A late local destination survives both copy and cross-host rename."
  (let* ((tmp (make-temp-file "romacs-remote-ert-" t))
         (source (concat "/mock:local:" tmp "/source"))
         (target (expand-file-name "target" tmp))
         (read-file (symbol-function 'romacs--remote-read-file)))
    (unwind-protect
        (progn
          (romacs-remote-test--write source "source")
          (dolist (op '(copy-file rename-file))
            (cl-letf (((symbol-function 'romacs--remote-read-file)
                       (lambda (file)
                         (romacs-remote-test--write target "late")
                         (funcall read-file file))))
              (should-error (funcall op source target) :type 'file-already-exists))
            (should (equal (romacs-remote-test--contents target) "late"))
            (should (file-exists-p source))
            (delete-file target)))
      (delete-directory tmp t))))

(ert-deftest romacs-remote-test-new-and-dangling-destinations ()
  "Copy to a new name, but leave a dangling link alone."
  (let* ((tmp (make-temp-file "romacs-remote-ert-" t))
         (remote (concat "/mock:local:" tmp "/"))
         (source (expand-file-name "source" tmp))
         (link (expand-file-name "link" tmp))
         (missing (expand-file-name "missing" tmp)))
    (unwind-protect
        (progn
          (romacs-remote-test--write source "source")
          (copy-file source (concat remote "copy"))
          (rename-file (concat remote "copy") (concat remote "renamed"))
          (make-symbolic-link missing link)
          (should-error (copy-file (concat remote "renamed") link)
                        :type 'file-already-exists)
          (should-not (file-exists-p missing))
          (should (equal (file-symlink-p link) missing)))
      (delete-directory tmp t))))

(ert-deftest romacs-remote-test-visited-link-tracks-target ()
  "A visiting save through a link must notice later edits to its target."
  (let* ((tmp (make-temp-file "romacs-remote-ert-" t))
         (real (expand-file-name "real" tmp))
         (link (expand-file-name "link" tmp))
         (remote (concat "/mock:local:" link)))
    (unwind-protect
        (with-temp-buffer
          (romacs-remote-test--write real "one")
          (make-symbolic-link real link)
          (insert "two")
          (write-region nil nil remote nil t)
          (should (file-symlink-p link))
          (should (verify-visited-file-modtime (current-buffer)))
          (set-file-times real (seconds-to-time 1000000000))
          (should-not (verify-visited-file-modtime (current-buffer)))
          (set-visited-file-modtime)
          (should (verify-visited-file-modtime (current-buffer))))
      (delete-directory tmp t))))

(ert-deftest romacs-remote-test-copy-directory-target ()
  "Remote `copy-directory' copies to NEWNAME itself, nests only under a
directory name, and COPY-CONTENTS puts the children straight in, as GNU."
  (let* ((tmp (make-temp-file "romacs-remote-ert-" t))
         (rdir (concat "/mock:local:" tmp "/"))
         (src (concat rdir "a")))
    (unwind-protect
        (progn
          (make-directory (concat src "/sub") t)
          (romacs-remote-test--write (concat src "/sub/f.txt") "f")
          (copy-directory src (concat rdir "b"))
          (should (file-exists-p (concat rdir "b/sub/f.txt")))
          (should-not (file-exists-p (concat rdir "b/a")))
          (copy-directory src (concat rdir "b/"))
          (should (file-exists-p (concat rdir "b/a/sub/f.txt")))
          (make-directory (concat rdir "c"))
          (copy-directory src (concat rdir "c/") nil nil t)
          (should (file-exists-p (concat rdir "c/sub/f.txt")))
          (should-not (file-exists-p (concat rdir "c/a"))))
      (ignore-errors (delete-directory tmp t)))))

(ert-deftest romacs-remote-test-file-in-directory-p-self ()
  "A remote directory counts as inside itself, as in GNU."
  (let* ((tmp (make-temp-file "romacs-remote-ert-" t))
         (rdir (concat "/mock:local:" tmp)))
    (unwind-protect
        (progn
          (make-directory (concat rdir "/sub"))
          (should (file-in-directory-p rdir rdir))
          (should (file-in-directory-p (concat rdir "/") rdir))
          (should (file-in-directory-p (concat rdir "/sub") rdir))
          (should-not (file-in-directory-p (concat rdir "x") rdir)))
      (ignore-errors (delete-directory tmp t)))))

(ert-deftest romacs-remote-test-mock-process-file-and-async-process ()
  "Synchronous `process-file' and multiplexed async `make-process' over `/mock:'."
  (let* ((tmp (make-temp-file "romacs-remote-proc-" t))
         (default-directory (concat "/mock:local:" tmp "/")))
    (unwind-protect
        (progn
          (with-temp-buffer
            (should (eql 0 (process-file "echo" nil t nil "hello-sync")))
            (should (equal (buffer-string) "hello-sync\n")))
          (let* ((collected "")
                 (done nil)
                 (proc (make-process
                        :name "mock-async"
                        :command '("cat")
                        :connection-type 'pipe
                        :file-handler t
                        :filter (lambda (_p chunk) (setq collected (concat collected chunk)))
                        :sentinel (lambda (p _ev)
                                    (when (memq (process-status p) '(exit signal))
                                      (setq done (process-exit-status p)))))))
            (process-send-string proc "streamed-over-mux\n")
            (process-send-eof proc)
            (let ((deadline (+ (float-time) 3.0)))
              (while (and (null done) (< (float-time) deadline))
                (accept-process-output proc 0.05)))
            (should (equal collected "streamed-over-mux\n"))
            (should (eql done 0))))
      (ignore-errors (delete-directory tmp t)))))

(ert-deftest romacs-remote-test-shell-command-output-targets ()
  "Remote `shell-command' follows GNU's output rules: a non-buffer
OUTPUT-BUFFER inserts at point (so `shell-command-to-string' works),
nil fills *Shell Command Output*, and a trailing `&' starts a process."
  (let* ((tmp (make-temp-file "romacs-remote-proc-" t))
         (default-directory (concat "/mock:local:" tmp "/")))
    (unwind-protect
        (progn
          (should (equal (shell-command-to-string "echo x") "x\n"))
          (with-temp-buffer
            (insert "ab")
            (goto-char 2)
            (should (eql 0 (shell-command "echo y" '(4))))
            (should (equal (buffer-string) "ay\nb"))
            (should (eql (point) 2))
            (should (eql (mark t) 4)))
          (should (eql 0 (shell-command "echo z")))
          (should (equal (with-current-buffer "*Shell Command Output*" (buffer-string)) "z\n"))
          (let ((proc (cl-letf (((symbol-function 'romacs-remote--process-file)
                                 (lambda (&rest _) (error "Synchronous run"))))
                        (shell-command "echo w &")))
                (deadline (+ (float-time) 3.0)))
            (should (processp proc))
            (while (and (process-live-p proc) (< (float-time) deadline))
              (accept-process-output proc 0.05))
            (should (string-match-p "\\`w\r?\n" (with-current-buffer "*Async Shell Command*"
                                                 (buffer-string))))))
      (ignore-errors (delete-directory tmp t)))))

(ert-deftest romacs-remote-test-shell-command-runs-where-it-was-asked ()
  "The output buffer's own directory does not say where the command runs."
  (let ((tmp (file-name-as-directory (make-temp-file "romacs-remote-proc-" t)))
        (output (generate-new-buffer " *remote output*")))
    (unwind-protect
        (pcase-dolist (`(,prefix ,name) '(("" "here") ("/mock:one:" "one") ("/mock:two:" "two")))
          (let ((default-directory (concat prefix tmp name "/")))
            (make-directory default-directory)
            (write-region "" nil (concat tmp name "/in-" name) nil 'silent)
            (shell-command "ls" output)
            (should (equal (with-current-buffer output (buffer-string)) (concat "in-" name "\n")))))
      (kill-buffer output)
      (delete-directory tmp t))))

(defmacro romacs-remote-tests--with-tailscale (script &rest body)
  "Run BODY where the program `tailscale' is the shell SCRIPT."
  (declare (indent 1))
  `(let* ((bin (make-temp-file "romacs-remote-bin-" t))
          (tailscale (expand-file-name "tailscale" bin))
          (process-environment (cons (concat "PATH=" bin ":" (getenv "PATH")) process-environment)))
     (unwind-protect
         (progn (write-region (concat "#!/bin/sh\n" ,script) nil tailscale nil 'silent)
                (set-file-modes tailscale #o700)
                ,@body)
       (delete-directory bin t))))

(ert-deftest romacs-remote-test-dashboard-renders ()
  "Interactive `romacs-remote' dashboard renders without error."
  (romacs-remote-tests--with-tailscale "exit 1\n"
    (save-window-excursion
      (romacs-remote)
      (with-current-buffer "*romacs-remote*"
        (should (derived-mode-p 'romacs-remote-mode))
        (should (string-match-p "Connections" (buffer-string))))
      (kill-buffer "*romacs-remote*"))))

(ert-deftest romacs-remote-test-dashboard-lists-tailscale-peers ()
  "The dashboard shows the peers in what `tailscale status --json' prints."
  (romacs-remote-tests--with-tailscale
      "echo warning >&2
[ \"$*\" = 'status --json' ] || exit 1
echo '{\"Peer\": {\"k\": {\"HostName\": \"far\", \"TailscaleIPs\": [\"100.64.0.7\"], \"OS\": \"linux\", \"Online\": true}}}'\n"
    (save-window-excursion
      (unwind-protect
          (progn
            (romacs-remote)
            (with-timeout (10) (while romacs-remote--asking (accept-process-output nil 0.05)))
            (should (string-match-p "● far +100\\.64\\.0\\.7 +linux" (buffer-string))))
        (kill-buffer "*romacs-remote*")))))

(ert-deftest romacs-remote-test-tailscale-that-hangs-holds-up-nothing ()
  "While `tailscale' does not answer, others run, and the wait has an end."
  (romacs-remote-tests--with-tailscale "exec sleep 60\n"
    (let* ((ran 0)
           (romacs-remote--tailscale-timeout 0.5)
           (timer (run-with-timer 0.05 0.05 (lambda () (setq ran (1+ ran)))))
           (start (float-time)))
      (unwind-protect (should-not (romacs-remote--tailscale-peers))
        (cancel-timer timer))
      (should (> ran 1))
      (should (< (- (float-time) start) 10))
      (should-not (get-process "tailscale-status")))))

(ert-deftest romacs-remote-test-process-attributes-come-with-the-list ()
  "Reading the attributes of each listed process asks the host once."
  (let ((default-directory "/mock:local:/")
        (fetch (symbol-function 'romacs--remote-system-processes))
        (asked 0))
    (cl-letf (((symbol-function 'romacs--remote-system-processes)
               (lambda (dir) (setq asked (1+ asked)) (funcall fetch dir))))
      (let ((pids (seq-take (list-system-processes) 20)))
        (should pids)
        (dolist (pid pids) (should (process-attributes pid)))
        (should (= asked 1))
        ;; Nothing is known of another host, nor of a process since started.
        (let ((default-directory "/mock:other:/"))
          (should (process-attributes (car pids))))
        (should (= asked 2))
        (should-not (process-attributes -1))
        (should (= asked 3))))))

(ert-deftest romacs-remote-test-watch-callback-errors-are-reported ()
  "A watch callback's error reaches the user and stops no other event."
  (let ((romacs-remote--watches (make-hash-table :test #'equal))
        (inhibit-message t)
        (message-log-max t)
        got)
    (puthash '("c" . 1) (cons "/mock:c:" (lambda (_event) (error "Broken watcher"))) romacs-remote--watches)
    (puthash '("c" . 2) (cons "/mock:c:" (lambda (event) (push event got))) romacs-remote--watches)
    (cl-letf (((symbol-function 'romacs--remote-drain-watches)
               (lambda () '(("c" 1 "/a" changed nil) ("c" 2 "/b" changed nil)))))
      (let ((debug-on-error nil)) (romacs-remote--drain-watches)))
    (should (equal got '((("c" . 2) changed "/mock:c:/b"))))
    (should (with-current-buffer (messages-buffer)
              (save-excursion (goto-char (point-max))
                              (search-backward "Remote file watch: (error \"Broken watcher\")" nil t))))))

(ert-deftest romacs-remote-test-a-stopped-watch-is-gone ()
  "A stopped watch is no longer valid when its callback hears of it, and
the last one takes the timer along."
  (let ((romacs-remote--watches (make-hash-table :test #'equal))
        (romacs-remote--watch-timer nil)
        (ids 0) (events nil) (got nil))
    (cl-letf (((symbol-function 'romacs--remote-watch-add) (lambda (&rest _) (cons "c" (cl-incf ids))))
              ((symbol-function 'romacs--remote-drain-watches) (lambda () (prog1 events (setq events nil)))))
      (unwind-protect
          (let* ((heard (lambda (event) (push (cons (romacs-remote--watch-valid-p (car event)) (cdr event)) got)))
                 (one (romacs-remote--watch-add "/mock:c:/a" '(change) heard))
                 (two (romacs-remote--watch-add "/mock:c:/b" '(change) heard)))
            (setq events '(("c" 1 "/a" stopped nil)))
            (romacs-remote--drain-watches)
            (should (equal got '((nil stopped "/mock:c:/a"))))
            (should-not (romacs-remote--watch-valid-p one))
            (should (romacs-remote--watch-valid-p two))
            (should (memq romacs-remote--watch-timer timer-list))
            (setq events '(("c" 2 "/b" stopped nil)))
            (romacs-remote--drain-watches)
            (should-not romacs-remote--watch-timer))
        (cancel-function-timers #'romacs-remote--drain-watches)))))

(ert-deftest romacs-remote-test-a-host-that-cannot-answer ()
  "Completion takes only a missing directory for none, and signals a failure.
VC says that it failed and takes the file for unregistered."
  (let* ((tmp (make-temp-file "romacs-remote-dir-" t))
         (dir (concat "/mock:local:" tmp "/")))
    (unwind-protect
        (progn
          (should-not (file-name-all-completions "" (concat dir "missing/")))
          (should-not (vc-registered (concat dir "missing")))
          (cl-letf* ((refuse (lambda (&rest _) (signal 'file-error '("Listing" "Connection lost"))))
                     ((symbol-function 'romacs--remote-read-dir) refuse)
                     ((symbol-function 'romacs--remote-open-probe) refuse))
            (should-error (file-name-all-completions "" dir) :type 'file-error)
            (ert-with-message-capture said
              (should-not (vc-backend (concat dir "f")))
              (should (string-search "Connection lost" said)))))
      (delete-directory tmp t))))

(ert-deftest romacs-remote-test-a-save-outlives-a-failing-vc-probe ()
  "A host lost right after the write does not cost the save its hooks."
  (let* ((tmp (make-temp-file "romacs-remote-save-"))
         (buffer (find-file-noselect (concat "/mock:local:" tmp)))
         (ran nil))
    (unwind-protect
        (with-current-buffer buffer
          (add-hook 'after-save-hook (lambda () (setq ran t)) nil t)
          (insert "text")
          (cl-letf (((symbol-function 'romacs--remote-open-probe)
                     (lambda (&rest _) (signal 'file-error '("Probing" "Connection lost")))))
            (save-buffer))
          (should ran)
          (should-not (buffer-modified-p)))
      (with-current-buffer buffer (set-buffer-modified-p nil))
      (kill-buffer buffer)
      (delete-file tmp))))

(defmacro romacs-remote-test--visiting (spec &rest body)
  "Run BODY with (DIR REMOTE) of SPEC a new directory and its remote name.
Kill the buffers BODY leaves visiting files there."
  (declare (indent 1) (debug ((symbolp symbolp) body)))
  (pcase-let ((`(,dir ,remote) spec))
    `(let* ((,dir (file-name-as-directory (make-temp-file "romacs-remote-visit-" t)))
            (,remote (concat "/mock:local:" ,dir)))
       (unwind-protect (progn ,@body)
         (dolist (buffer (buffer-list))
           (when (string-prefix-p ,remote (or (buffer-file-name buffer) ""))
             (with-current-buffer buffer (set-buffer-modified-p nil))
             (kill-buffer buffer)))
         (delete-directory ,dir t)))))

(defun romacs-remote-test--contents (file)
  "The text of the local FILE."
  (with-temp-buffer (insert-file-contents file) (buffer-string)))

(defun romacs-remote-test--find-file (file)
  "Visit FILE as a user at the keyboard does, without the pause for its message."
  (let ((noninteractive nil) (auto-save-default nil))
    (cl-letf (((symbol-function 'sit-for) #'always))
      (find-file-noselect file))))

(ert-deftest romacs-remote-test-local-copy-read-failure ()
  "A missing remote file must not even allocate a local copy."
  (romacs-remote-test--visiting (dir remote)
    (let ((temporary-file-directory dir)
          (create (symbol-function 'make-temp-file))
          created)
      (cl-letf (((symbol-function 'make-temp-file)
                 (lambda (&rest args) (setq created (apply create args)))))
        (should-error (file-local-copy (concat remote "missing")) :type 'file-error))
      (should-not created))))

(defun romacs-remote-test--failed-local-copy (failure)
  "Signal FAILURE while writing a local copy and check cleanup and propagation."
  (romacs-remote-test--visiting (dir remote)
    (romacs-remote-test--write (concat dir "source") "data")
    (let ((temporary-file-directory dir) copy)
      (cl-letf (((symbol-function 'write-region)
                 (lambda (_start _end file &rest _)
                   (setq copy file)
                   (should (file-exists-p file))
                   (signal (car failure) (cdr failure)))))
        (should (equal (condition-case err
                           (file-local-copy (concat remote "source"))
                         ((file-error quit) err))
                       failure)))
      (should-not (file-exists-p copy)))))

(ert-deftest romacs-remote-test-local-copy-write-error ()
  (romacs-remote-test--failed-local-copy '(file-error "Write failed")))

(ert-deftest romacs-remote-test-local-copy-write-quit ()
  (romacs-remote-test--failed-local-copy '(quit)))

(ert-deftest romacs-remote-test-local-copy-binary ()
  "The caller gets a local file with the exact bytes and extension."
  (romacs-remote-test--visiting (dir remote)
    (let ((temporary-file-directory dir)
          (bytes (unibyte-string 0 255 128 13 10))
          (coding-system-for-write 'utf-8-dos))
      (let ((coding-system-for-write 'no-conversion))
        (write-region bytes nil (concat dir "source.Bin") nil 'silent))
      (let ((copy (file-local-copy (concat remote "source.Bin"))))
        (should-not (file-remote-p copy))
        (should (string-suffix-p ".Bin" copy))
        (with-temp-buffer
          (set-buffer-multibyte nil)
          (insert-file-contents-literally copy)
          (should (equal (buffer-string) bytes)))
        (delete-file copy)
        (should (file-exists-p (concat dir "source.Bin")))))))

(ert-deftest romacs-remote-test-modes-are-the-hosts ()
  "`file-modes' tells every permission bit, and nil of a missing file."
  (romacs-remote-test--visiting (dir remote)
    (should-not (file-modes (concat remote "f")))
    (write-region "" nil (concat dir "f") nil 'silent)
    (dolist (modes '(#o000 #o444 #o644 #o755 #o4755 #o4644 #o2711 #o2640 #o1777 #o1666))
      (set-file-modes (concat remote "f") modes)
      (should (equal (list modes (file-modes (concat dir "f")))
                     (list (file-modes (concat remote "f")) modes))))))

(ert-deftest romacs-remote-test-visit-edit-and-save ()
  "A writable file is edited and saved, with a backup, and keeps its modes."
  (romacs-remote-test--visiting (dir remote)
    (write-region "old\n" nil (concat dir "f") nil 'silent)
    (set-file-modes (concat dir "f") #o640)
    (with-current-buffer (romacs-remote-test--find-file (concat remote "f"))
      (should-not buffer-read-only)
      (insert "new ")
      (let ((make-backup-files t)) (save-buffer))
      (should (equal (romacs-remote-test--contents (concat dir "f")) "new old\n"))
      (should (equal (romacs-remote-test--contents (concat dir "f~")) "old\n"))
      (should (= (file-modes (concat dir "f")) #o640))
      ;; Changed on the host meanwhile, it is saved only if the user says so.
      (write-region "theirs\n" nil (concat dir "f") nil 'silent)
      (set-file-times (concat dir "f") 1000000000)
      (insert "mine ")
      (cl-letf (((symbol-function 'yes-or-no-p) #'ignore))
        (should-error (save-buffer) :type 'user-error))
      (should (equal (romacs-remote-test--contents (concat dir "f")) "theirs\n")))))

(ert-deftest romacs-remote-test-visit-without-permission ()
  "A file its user may not write opens read-only, one they may not read not at all."
  (skip-when (zerop (user-uid)))
  (romacs-remote-test--visiting (dir remote)
    (write-region "text" nil (concat dir "f") nil 'silent)
    (set-file-modes (concat dir "f") #o444)
    (with-current-buffer (romacs-remote-test--find-file (concat remote "f"))
      (should buffer-read-only)
      (should (equal (buffer-string) "text")))
    (write-region "text" nil (concat dir "g") nil 'silent)
    (set-file-modes (concat dir "g") #o000)
    (should (string-search "not readable"
                           (error-message-string
                            (should-error (romacs-remote-test--find-file (concat remote "g")) :type 'file-error))))
    (should-not (get-file-buffer (concat remote "g")))))

(ert-deftest romacs-remote-test-visit-a-missing-file ()
  "Visiting a missing file gives an empty buffer that a save creates."
  (romacs-remote-test--visiting (dir remote)
    (let ((file (concat remote "new")))
      (with-current-buffer (romacs-remote-test--find-file file)
        (should (equal (list buffer-file-name buffer-read-only (buffer-string)) (list file nil "")))
        (should (equal default-directory remote))
        (insert "text\n")
        (save-buffer)
        (should (equal (romacs-remote-test--contents (concat dir "new")) "text\n"))
        (should (verify-visited-file-modtime))
        (kill-buffer))
      (with-current-buffer (romacs-remote-test--find-file file)
        (should (equal (list buffer-read-only (buffer-string)) '(nil "text\n")))))
    ;; Created on the host meanwhile, it is saved only if the user says so.
    (with-current-buffer (romacs-remote-test--find-file (concat remote "raced"))
      (insert "mine")
      (write-region "theirs" nil (concat dir "raced") nil 'silent)
      (cl-letf (((symbol-function 'yes-or-no-p) #'ignore))
        (should-error (save-buffer) :type 'user-error))
      (should (equal (romacs-remote-test--contents (concat dir "raced")) "theirs")))))

(ert-deftest romacs-remote-test-visit-below-a-missing-directory ()
  "Saving below a missing directory offers to make it; a file is no directory."
  (romacs-remote-test--visiting (dir remote)
    (with-current-buffer (romacs-remote-test--find-file (concat remote "sub/f"))
      (insert "text")
      (let (asked)
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (prompt) (setq asked prompt) nil)))
          (should-error (save-buffer)))
        (should (string-search (format-message "Directory `%ssub/' does not exist" remote) asked)))
      (should-not (file-exists-p (concat dir "sub")))
      (cl-letf (((symbol-function 'y-or-n-p) #'always)) (save-buffer))
      (should (file-exists-p (concat dir "sub/f"))))
    (with-current-buffer (romacs-remote-test--find-file (concat remote "sub/f/below"))
      (insert "text")
      (cl-letf (((symbol-function 'y-or-n-p) #'always))
        (should-error (save-buffer) :type 'file-error))
      (should (equal (romacs-remote-test--contents (concat dir "sub/f")) "text")))))

(ert-deftest romacs-remote-test-visit-a-file-lately-missing ()
  "A file made on the host since it was found missing does not pass for missing."
  (skip-when (zerop (user-uid)))
  (romacs-remote-test--visiting (dir remote)
    (let ((file (concat remote "sub/f")))
      (should-not (file-exists-p file))
      (make-directory (concat dir "sub"))
      (write-region "theirs" nil (concat dir "sub/f") nil 'silent)
      (set-file-modes (concat dir "sub/f") #o200)
      (should-error (romacs-remote-test--find-file file) :type 'file-error)
      (should-not (get-file-buffer file)))))

(ert-deftest romacs-remote-test-a-failed-revert-keeps-the-edits ()
  "A file gone as it is read again leaves its buffer modified, visited as before."
  (romacs-remote-test--visiting (dir remote)
    (dolist (reread (list (lambda (_file) (revert-buffer t t))
                          (lambda (file) (insert-file-contents file t nil nil 'if-regular))
                          (lambda (file) (insert-file-contents file t nil nil t))))
      (write-region "theirs" nil (concat dir "f") nil 'silent)
      (with-current-buffer (romacs-remote-test--find-file (concat remote "f"))
        (insert "mine ")
        (let ((time (visited-file-modtime))
              (read (symbol-function 'romacs--remote-read-file-text)))
          (cl-letf (((symbol-function 'romacs--remote-read-file-text)
                     (lambda (file &rest args)
                       (delete-file (concat dir "f"))
                       (romacs--remote-invalidate file)
                       (apply read file args))))
            (should-error (funcall reread buffer-file-name) :type 'file-missing))
          (should (equal (list (buffer-string) (buffer-modified-p) (visited-file-modtime))
                         (list "mine theirs" t time))))
        (set-buffer-modified-p nil)
        (kill-buffer)))))

(ert-deftest romacs-remote-test-a-lost-host-names-no-buffer ()
  "A read that fails for want of a host does not pass for a missing file."
  (with-temp-buffer
    (cl-letf* ((lost (lambda (&rest _) (signal 'file-error '("Reading" "Connection lost"))))
               ((symbol-function 'romacs--remote-read-file-text) lost)
               ((symbol-function 'romacs--remote-stat) lost))
      (should-error (insert-file-contents "/mock:local:/f" t) :type 'file-error))
    (should-not buffer-file-name)))

(ert-deftest romacs-remote-test-a-process-that-never-started-leaves-nothing ()
  "Neither a missing program nor a quit leaves a process or its stderr pipe."
  (let ((default-directory "/mock:local:/") (before (process-list)))
    (cl-flet ((start (program)
                (make-process :name "unstarted" :command (list program) :file-handler t
                              :stderr " *unstarted stderr*")))
      (should-error (start "romacs-no-such-program") :type 'file-error)
      (should (equal (process-list) before))
      (cl-letf (((symbol-function 'romacs--remote-proc-spawn) (lambda (&rest _) (signal 'quit nil))))
        (should (eq (condition-case nil (start "sleep") (quit 'quit)) 'quit)))
      (should (equal (process-list) before)))
    (kill-buffer " *unstarted stderr*")))

(ert-deftest romacs-remote-test-q-batch-loads-at-first-remote-name ()
  "`emacs -Q --batch' knows remote file names, as GNU's TRAMP autoloads do.
Local names leave `romacs-remote' unloaded; the first remote one loads it,
and the regexp registered beforehand is the library's own."
  (let ((form "(prin1 (list (file-remote-p \"/tmp\") (expand-file-name \"x\" \"/tmp\")
                            (featurep 'romacs-remote) (file-remote-p \"/ssh:example:/tmp\")
                            (featurep 'romacs-remote)
                            (equal (car (rassq 'romacs-remote-file-name-handler file-name-handler-alist))
                                   romacs-remote-file-name-regexp)))"))
    (with-temp-buffer
      (should (zerop (call-process (expand-file-name invocation-name invocation-directory) nil '(t nil) nil
                                   "-Q" "--batch" "--eval" form)))
      (should (equal (car (read-from-string (buffer-string)))
                     '(nil "/tmp/x" nil "/ssh:example:" t t))))))

(defun romacs-remote-test--script (file &rest lines)
  "Make FILE a shell script of LINES."
  (make-directory (file-name-directory file) t)
  (write-region (string-join (cons "#!/bin/sh" lines) "\n") nil file nil 'silent)
  (set-file-modes file #o755))

(defun romacs-remote-test--in-child (home form)
  "Return what FORM prints in a Romacs of its own, whose home is HOME.
An `ssh' of the test's own runs what it is given here, with the same home."
  (romacs-remote-test--script (concat home "bin/ssh")
                              "while [ \"$1\" != -- ]; do shift; done; shift"
                              "exec sh -c \"$*\"")
  (let ((process-environment
         (append (list (concat "HOME=" home) (concat "XDG_RUNTIME_DIR=" home)
                       (concat "XDG_CACHE_HOME=" home "cache")
                       (concat "PATH=" home "bin:" (getenv "PATH")))
                 process-environment))
        (default-directory "/"))
    (with-temp-buffer
      (should (zerop (call-process (expand-file-name invocation-name invocation-directory) nil t nil
                                   "-Q" "--batch" "--eval" (prin1-to-string form))))
      (buffer-string))))

(defun romacs-remote-test--python-agent (file)
  "Make FILE a `romacs-remote' that is the Python agent."
  (let ((agent (expand-file-name "../../../crates/romacs-remote/src/fallback_agent.py"
                                 (file-name-directory (symbol-file 'romacs-remote-test--script)))))
    (romacs-remote-test--script file (concat "exec python3 -u " (shell-quote-argument agent)))))

(defun romacs-remote-test--second-group ()
  "A group of this account's, not its own, that a file can be given, or nil.
In a container the host's groups can show as one no file can have."
  (let ((file (make-temp-file "romacs-remote-group-")))
    (unwind-protect
        (seq-find (lambda (group)
                    (and (/= group (group-gid))
                         (eq 0 (call-process "chgrp" nil nil nil (number-to-string group) file))))
                  (mapcar #'string-to-number (split-string (car (process-lines "id" "-G")))))
      (delete-file file))))

(defun romacs-remote-test--native-agent (file)
  "Make FILE the `romacs-remote' built beside this Romacs."
  (make-directory (file-name-directory file) t)
  (make-symbolic-link (expand-file-name "romacs-remote" invocation-directory) file))

(defun romacs-remote-test--native-agent-p ()
  "Whether a `romacs-remote' was built beside this Romacs, as `tools/test' does."
  (file-executable-p (expand-file-name "romacs-remote" invocation-directory)))

(defun romacs-remote-test--on-host (make-agent form)
  "Return the value FORM has in a Romacs of its own, read back from its output.
Its host \"box\" is this machine, served by the agent that MAKE-AGENT puts in
the file it is called with.  In FORM, `dir' is a directory there, and `write'
makes a file of a local name hold a text unseen by the client."
  (let ((home (file-name-as-directory (make-temp-file "romacs-remote-host-" t))))
    (unwind-protect
        (progn
          (funcall make-agent (concat home "bin/romacs-remote"))
          (car (read-from-string
                (romacs-remote-test--in-child
                 home `(let ((dir ,home))
                         (require 'romacs-remote)
                         (defun write (file text) (write-region text nil file nil 'silent))
                         (defun text (file) (with-temp-buffer (insert-file-contents file) (buffer-string)))
                         (prin1 ,form))))))
      (delete-directory home t))))

(defun romacs-remote-test--on-python-host (form)
  "Return the value FORM has with the Python agent, which tells of no change.
See `romacs-remote-test--on-host'."
  (romacs-remote-test--on-host #'romacs-remote-test--python-agent form))

(ert-deftest romacs-remote-test-two-names-of-one-host ()
  "A file renamed or copied onto itself, by its host's other name, keeps its text."
  (should (romacs-remote--same-host-p "/ssh:u@box#22:/a" "/scp:u@box#22:/b"))
  (dolist (other '("/ssh:v@box#22:/a" "/ssh:u@box#23:/a" "/ssh:u@box:/a" "/ssh:east|ssh:u@box#22:/a" "/a"))
    (should-not (romacs-remote--same-host-p "/ssh:u@box#22:/a" other)))
  (should (equal (romacs-remote-test--on-python-host
                  '(let ((ssh (concat "/ssh:box:" dir "f")) (scp (concat "/scp:box:" dir "f")))
                     (write (concat dir "f") "text")
                     (rename-file ssh scp t)
                     (list (file-equal-p ssh scp)
                           (condition-case nil (copy-file ssh scp t) (file-error 'refused))
                           (text (concat dir "f")))))
                 '(t refused "text"))))

(ert-deftest romacs-remote-test-a-new-file-spares-one-made-meanwhile ()
  "What must be new is not written over a file made since it was found missing."
  (should (equal (romacs-remote-test--on-python-host
                  '(mapcar (lambda (new)
                             (let* ((local (concat dir (symbol-name new))) (file (concat "/ssh:box:" local)) asked)
                               (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) (setq asked t) nil)))
                                 (list (file-exists-p file)
                                       (progn (write local "theirs")
                                              (condition-case nil (write-region "" nil file nil 0 nil new)
                                                (file-already-exists 'refused)))
                                       asked (text local)))))
                           '(excl ask)))
                 '((nil refused nil "theirs") (nil refused t "theirs")))))

(ert-deftest romacs-remote-test-a-copy-to-another-host-looks-afresh ()
  "A file made there since the client last looked is neither written over,
nor deleted with a directory that moves away."
  (should (equal (romacs-remote-test--on-python-host
                  '(let ((far (concat "/ssh:box:" dir)))
                     (write (concat dir "from") "mine")
                     (make-directory (concat dir "d"))
                     (list (file-exists-p (concat far "to")) (directory-files far nil "\\`to") (directory-files (concat far "d") nil "x")
                           (progn (write (concat dir "to") "theirs") (write (concat dir "d/x") "new")
                                  (condition-case nil (copy-file (concat dir "from") (concat far "to"))
                                    (file-already-exists 'refused)))
                           (text (concat dir "to"))
                           (progn (rename-file (concat far "d") (concat dir "e")) (directory-files (concat dir "e") nil "x")))))
                 '(nil nil nil refused "theirs" ("x")))))
(ert-deftest romacs-remote-test-saving-keeps-the-group-and-needs-no-directory ()
  "A save keeps the file's group, its backup too, and works where only the
file may be written to.  It takes an account with a second group."
  (let ((group (romacs-remote-test--second-group)))
    (skip-unless group)
    (should (equal (romacs-remote-test--on-python-host
                    `(let* ((local (concat dir "d/f")) (file (concat "/ssh:box:" local)) (inhibit-message t))
                       (cl-flet ((save (text)
                                   (with-current-buffer (find-file-noselect file)
                                     (insert text)
                                     (save-buffer)))
                                 (state (name)
                                   (let ((attr (file-attributes (concat dir name))))
                                     (list (file-attribute-group-id attr) (file-attribute-modes attr) (text (concat dir name))))))
                         (make-directory (concat dir "d"))
                         (write local "old")
                         (call-process "chgrp" nil nil nil ,(number-to-string group) local)
                         (set-file-modes local #o660)
                         (save "a")
                         (set-file-modes (concat dir "d") #o555)
                         (unwind-protect (save "b") (set-file-modes (concat dir "d") #o755))
                         (list (state "d/f") (state "d/f~")))))
                   `((,group "-rw-rw----" "abold") (,group "-rw-rw----" "old"))))))

;; The host makes files by its own umask, which the agent here has from the
;; client that starts it.  So these forms connect under 022, then restrict.

(defconst romacs-remote-test--private-modes
  '(let* ((far (concat "/ssh:box:" dir)) (default-directory far) (temporary-file-directory far))
     (cl-flet ((mode (file) (format "%o" (file-modes (file-local-name file))))
               (gone (file) (if (file-directory-p file) (delete-directory file) (delete-file file))))
       (set-default-file-modes #o755)
       (file-exists-p far)
       (append
        (list (list 'temp-file (mode (make-temp-file "t")))
              (list 'temp-dir (mode (make-temp-file "t" t))))
        ;; These are in the /tmp of the machine, not in the test's directory.
        (mapcar (lambda (kind)
                  (let ((file (make-nearby-temp-file "romacs-nearby-" (eq kind 'nearby-dir) ".x")))
                    (unwind-protect
                        (list kind (string-match-p "\\`/ssh:box:/tmp/romacs-nearby-.+\\.x\\'" file) (mode file))
                      (gone file))))
                '(nearby-file nearby-dir))
        (with-file-modes #o400
          (write-region "" nil (concat far "read-only") nil 'silent)
          (list (list 'read-only (mode (concat far "read-only")))))
        (with-file-modes #o700
          (write-region "" nil (concat far "appended") t 'silent)
          (make-directory (concat far "above/below") t)
          (list (list 'appended (mode (concat far "appended")))
                (list 'below (mode (concat far "above/below")))
                (list 'above (mode (concat far "above")))))
        (with-file-modes #o700
          (let* ((asked 0) (count (lambda (&rest _) (setq asked (1+ asked)))))
            (advice-add 'romacs--remote-stat :before count)
            (write-region "" nil (concat far "new") nil 'silent nil 'excl)
            (advice-remove 'romacs--remote-stat count)
            (list (list 'excl-asks-once asked (mode (concat far "new"))))))
        (progn
          (set-default-file-modes #o700)
          (write-region "" nil (concat far "mine") nil 'silent)
          (make-directory (concat far "my-dir"))
          (list (list 'umask-077 (mode (concat far "mine")) (mode (concat far "my-dir"))))))))
  "A form for `romacs-remote-test--on-host': the modes of new private files.")

(defconst romacs-remote-test--private-modes-expected
  '((temp-file "600") (temp-dir "700") (nearby-file 0 "600") (nearby-dir 0 "700") (read-only "400")
    (appended "600") (below "700") (above "755")
    (excl-asks-once 1 "600") (umask-077 "600" "700"))
  "The value of `romacs-remote-test--private-modes'.
A directory made on the way to another is not private.")

(ert-deftest romacs-remote-test-private-files-on-a-python-host ()
  "What is made under a private `default-file-modes' is its owner's alone."
  (should (equal (romacs-remote-test--on-host #'romacs-remote-test--python-agent romacs-remote-test--private-modes)
                 romacs-remote-test--private-modes-expected)))

(ert-deftest romacs-remote-test-private-files-on-a-native-host ()
  "What is made under a private `default-file-modes' is its owner's alone."
  (skip-unless (romacs-remote-test--native-agent-p))
  (should (equal (romacs-remote-test--on-host #'romacs-remote-test--native-agent romacs-remote-test--private-modes)
                 romacs-remote-test--private-modes-expected)))

(defconst romacs-remote-test--other-modes
  '(let* ((far (concat "/ssh:box:" dir)) (asked 0))
     (cl-labels ((mode (name) (format "%o" (file-modes (concat dir name))))
                 (try (call) (condition-case nil (progn (funcall call) 'done) (file-already-exists 'refused)))
                 (put (name &optional append new)
                   (list (try (lambda () (write-region "new" nil (concat far name) append 'silent nil new)))
                         (mode name)))
                 (make (name &optional parents)
                   (list (try (lambda () (make-directory (concat far name) parents))) (mode name)))
                 (old (name modes) (write (concat dir name) "old") (set-file-modes (concat dir name) modes)))
       (set-default-file-modes #o755)
       (file-exists-p far)
       (advice-add 'romacs--remote-stat :before (lambda (&rest _) (setq asked (1+ asked))))
       (dolist (name '("old" "appended" "from" "to")) (old name #o664))
       (make-directory (concat dir "old-dir"))
       (list (list 'plain (put "plain") (put "plain") (make "plain-dir") (make "a/b" t) asked)
             (list 'excl (put "excl" nil 'excl) (put "excl" nil 'excl) asked)
             (list 'copy
                   (progn (copy-file (concat dir "from") (concat far "copy")) (mode "copy"))
                   (progn (set-file-modes (concat dir "from") #o600)
                          (copy-file (concat dir "from") (concat far "to") t)
                          (list (mode "to") (text (concat dir "to")))))
             (with-file-modes #o700
               (list 'private (put "old") (put "appended" t) (text (concat dir "appended"))
                     (make "old-dir" t) (make "old-dir"))))))
  "A form for `romacs-remote-test--on-host': modes that are not to change.
Each write and new directory gives its outcome and the modes, and the first
two rows end with how often the host was asked for attributes so far.")

(defconst romacs-remote-test--other-modes-expected
  '((plain (done "644") (done "644") (done "755") (done "755") 0)
    (excl (done "644") (refused "644") 2)
    (copy "644" ("664" "old"))
    (private (done "664") (done "664") "oldnew" (done "755") (refused "755")))
  "The value of `romacs-remote-test--other-modes'.")

(ert-deftest romacs-remote-test-other-files-on-a-python-host ()
  "The host's umask makes other new files, and what is there keeps its modes."
  (should (equal (romacs-remote-test--on-host #'romacs-remote-test--python-agent romacs-remote-test--other-modes)
                 romacs-remote-test--other-modes-expected)))

(ert-deftest romacs-remote-test-other-files-on-a-native-host ()
  "The host's umask makes other new files, and what is there keeps its modes."
  (skip-unless (romacs-remote-test--native-agent-p))
  (should (equal (romacs-remote-test--on-host #'romacs-remote-test--native-agent romacs-remote-test--other-modes)
                 romacs-remote-test--other-modes-expected)))

(ert-deftest romacs-remote-test-a-failed-link-keeps-what-it-replaces ()
  "A name is given up only for the link that is there to take it.
A directory takes no second name, which shows only once F is to go."
  (should (equal (romacs-remote-test--on-python-host
                  '(let ((far (concat "/ssh:box:" dir)))
                     (write (concat dir "f") "text")
                     (list (condition-case nil (add-name-to-file (concat far "bin") (concat far "f") t)
                             (file-error 'refused))
                           (text (concat dir "f")))))
                 '(refused "text"))))

(ert-deftest romacs-remote-test-a-name-that-is-not-utf-8-lists ()
  "One such name cost the connection, and so every other file there."
  (should (equal (romacs-remote-test--on-python-host
                  '(progn
                     (write (concat dir "good") "")
                     (call-process "python3" nil nil nil "-c" "import sys;open(sys.argv[1].encode()+b'\\xff','w')" (concat dir "bad"))
                     (length (directory-files (concat "/ssh:box:" dir) nil "good\\|bad"))))
                 2)))

(ert-deftest romacs-remote-test-deploying-replaces-an-agent-that-refuses ()
  "The command reads a host and upgrades it, though its agent speaks version 1."
  (let* ((home (file-name-as-directory (make-temp-file "romacs-remote-host-" t)))
         (deployed (concat home "deployed"))
         (form `(progn
                  (require 'romacs-remote-ui)
                  (fset 'romacs-remote--tailscale-peers #'ignore)
                  (fset 'completing-read (lambda (_prompt names &rest _) (car names)))
                  (advice-add 'romacs--remote-deploy :filter-args
                              (lambda (args) (list (car args) ,deployed)))
                  (princ (condition-case err (expand-file-name "/ssh:old:~/")
                           (error (error-message-string err))))
                  (call-interactively #'romacs-remote-deploy)
                  (princ (concat "\nThen " (expand-file-name "/ssh:old:~/"))))))
    (unwind-protect
        (progn
          (make-directory (concat home ".ssh"))
          (write-region "Host old\n" nil (concat home ".ssh/config") nil 'silent)
          (romacs-remote-test--script (concat home "bin/romacs-remote")
                                      "printf 'RMTR\\001\\000\\000'; exec cat")
          (romacs-remote-test--python-agent deployed)
          (let ((said (romacs-remote-test--in-child home form)))
            (should (string-search "speaks protocol version 1" said))
            (should (string-search "Then /ssh:old:/" said))))
      (delete-directory home t))))

(provide 'romacs-remote-tests)
;;; romacs-remote-tests.el ends here
