;;; romacs-agent-notify-tests.el --- Background session transitions  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'romacs-agent-ui)
(require 'romacs-agent-claude)
(require 'romacs-agent-codex)
(require 'romacs-agent-agy)

(defmacro romacs-agent-notify-tests--with (&rest body)
  (declare (indent 0))
  `(let* ((romacs-agent--sessions (make-hash-table :test #'equal))
          (romacs-agent--children (make-hash-table :test #'equal))
          (romacs-agent-log--chats (make-hash-table :test #'equal))
          (romacs-agent-ui--announced (make-hash-table :test #'eq))
          (romacs-agent-ui--children-changed (make-hash-table :test #'eq))
          (romacs-agent-ui--children-timer t)
          (romacs-agent-ui-changed-hook nil)
          (romacs-agent-approval-policy 'ask)
          (romacs-agent--advance-function nil)
          (romacs-agent-event-functions '(romacs-agent-ui--on-event))
          (romacs-agent-caught-up-functions '(romacs-agent-ui--caught-up))
          (session (romacs-agent--make :id "173" :harness 'claude :provider "claude"
                                       :title "Worker" :state 'running :caught-up t))
          (romacs-layer--toasts nil) (romacs-layer--toast-lasting nil)
          (noninteractive nil) (focus t) (toasts nil) (desktop nil))
     (puthash "173" session romacs-agent--sessions)
     (cl-letf (((symbol-function 'frame-parameters)
                (lambda (&optional _) (list (cons 'last-focus-update focus))))
               ((symbol-function 'romacs-layer-toast) (lambda (text &optional _kind) (push text toasts)))
               ((symbol-function 'romacs-agent-notify--desktop) (lambda (text) (push text desktop))))
       ,@body)))

(ert-deftest romacs-agent-notify-once-per-transition-before-batch ()
  (romacs-agent-notify-tests--with
    (dolist (event '((:type approval :request-id "a")
                     (:type approval :request-id "b")
                     (:type approval :request-id "q" :user t :questions ("?"))
                     (:type answered :request-id "a")
                     (:type answered :request-id "b")
                     (:type answered :request-id "q")
                     (:type approval :request-id "c")
                     (:type done :seq 7 :error t)
                     (:type input :seq 8 :text "again")
                     (:type done :seq 9 :limit t :error t)
                     (:type input :seq 10 :text "retry")
                     (:type done :seq 11)))
      (romacs-agent--raise session event)
      (romacs-agent--changed session))
    (should (equal (reverse toasts)
                   '("Needs approval — Worker" "Asks you — Worker" "Needs approval — Worker"
                     "Failed — Worker" "At its usage limit — Worker" "Completed — Worker")))
    (should-not desktop)))

(ert-deftest romacs-agent-notify-selected-chat-and-channel-settings ()
  (romacs-agent-notify-tests--with
    (setq focus nil)
    (puthash "173" (window-buffer (selected-window)) romacs-agent-log--chats)
    (romacs-agent--raise session '(:type approval :request-id "a"))
    (remhash "173" romacs-agent-log--chats)
    (romacs-agent--changed session)
    (should-not (or toasts desktop))
    (let ((romacs-agent-notify-approval '(desktop))
          (romacs-agent-notify-question '(toast))
          (romacs-agent-notify-completed nil))
      (romacs-agent--raise session '(:type answered :request-id "a"))
      (romacs-agent--raise session '(:type approval :request-id "q" :questions ("?")))
      (romacs-agent--raise session '(:type approval :request-id "b"))
      (romacs-agent--raise session '(:type done :seq 4))
      (should (equal toasts '("Asks you — Worker")))
      (should (equal desktop '("Needs approval — Worker"))))))

(ert-deftest romacs-agent-notify-driver-records ()
  (dolist (fixture '((claude nil "{\"type\":\"result\",\"result\":\"ok\"}")
                     (codex (:turn "t1") "{\"method\":\"turn/completed\",\"params\":{\"threadId\":\"th\",\"turn\":{\"id\":\"t1\",\"status\":\"completed\"}}}")
                     (agy (:initialized t :session "s" :prompt "session/prompt:1")
                          "{\"jsonrpc\":\"2.0\",\"id\":\"session/prompt:1\",\"result\":{\"stopReason\":\"end_turn\"}}")))
    (romacs-agent-notify-tests--with
      (setq focus nil)
      (setf (romacs-agent-harness session) (car fixture)
            (romacs-agent-provider session) (symbol-name (car fixture))
            (romacs-agent-driver-state session) (copy-tree (cadr fixture)))
      (let ((record (romacs-mcp--object "seq" 2 "t" 1.0 "out" (json-parse-string (nth 2 fixture)))))
        (romacs-agent--record session record)
        (romacs-agent--record session record))
      (should (eq (romacs-agent-ui--state-key session) 'completed))
      (should (equal toasts '("Completed — Worker")))
      (should (equal desktop toasts)))))

(defun romacs-agent-notify-tests--receive (proc frames)
  "Feed FRAMES to PROC and let the attachment finish any deferred records."
  (romacs-agent--filter proc frames)
  (with-timeout (10 (ert-fail "Queued notification records did not drain"))
    (while (romacs-agent--output-waits-p proc)
      (accept-process-output nil 0.01))))

(ert-deftest romacs-agent-notify-attach-is-silent-until-live ()
  (romacs-agent-notify-tests--with
    (setq focus nil)
    (let ((proc (make-process :name "notify-attach" :command '("cat") :noquery t)))
      (unwind-protect
          (cl-letf (((symbol-function 'romacs-agent--kept) #'ignore)
                    ((symbol-function 'romacs-agent--allow-tool-calls) #'ignore))
            (process-put proc 'romacs-agent session)
            (setf (romacs-agent-caught-up session) nil (romacs-agent-connection session) proc)
            (romacs-agent-notify-tests--receive
             proc '("{\"seq\":1,\"out\":{\"type\":\"result\",\"result\":\"old\"}}"
                    "{\"attached\":1}"))
            (should (romacs-agent-caught-up session))
            (should (eq (romacs-agent-ui--state-key session) 'completed))
            (romacs-agent--changed session)
            (romacs-agent-ui--children-flush)
            (should-not (or toasts desktop))
            (romacs-agent-notify-tests--receive
             proc '("{\"seq\":2,\"in\":{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"go\"}}}"
                    "{\"seq\":3,\"out\":{\"type\":\"result\",\"result\":\"new\"}}"))
            (should (equal toasts '("Completed — Worker")))
            (should (equal desktop toasts)))
        (delete-process proc)))))

(ert-deftest romacs-agent-notify-offline-catch-up-is-silent ()
  (romacs-agent-notify-tests--with
    (setq focus nil)
    (let ((root (make-temp-file "agent-notify" t)))
      (unwind-protect
          (progn
            (setf (romacs-agent-dir session) root (romacs-agent-journal-start session) 0)
            (with-temp-file (expand-file-name "journal.jsonl" root)
              (insert "{\"seq\":1,\"t\":1,\"out\":{\"type\":\"result\",\"result\":\"old\"}}\n"
                      "{\"seq\":2,\"t\":2,\"exit\":0}\n"))
            (should (romacs-agent--caught-up-p session))
            (should (= (romacs-agent-done-seq session) 1))
            (romacs-agent--changed session)
            (should-not (or toasts desktop)))
        (delete-directory root t)))))

(ert-deftest romacs-agent-notify-held-events-keep-their-transitions ()
  (romacs-agent-notify-tests--with
    (let ((romacs-agent--held (list nil nil nil nil)))
      (romacs-agent--raise session '(:type approval :request-id "a"))
      (romacs-agent--raise session '(:type answered :request-id "a"))
      (romacs-agent--raise session '(:type approval :request-id "b"))
      (romacs-agent--record-from-disk
       session (romacs-mcp--object "seq" 3 "out" (romacs-mcp--object "type" "result" "result" "old")))
      (should-not toasts)
      (romacs-agent--release)
      (romacs-agent--changed session)
      (should (equal toasts '("Needs approval — Worker" "Needs approval — Worker"))))))

(ert-deftest romacs-agent-notify-restore-is-silent ()
  (romacs-agent-notify-tests--with
    (setq focus nil)
    (let* ((root (make-temp-file "agent-notify" t))
           (process-environment (cons (concat "XDG_STATE_HOME=" root) process-environment))
           (id "17300000-0000-4000-8000-000000000001")
           (dir (expand-file-name id (romacs-agent--state-root)))
           (romacs-agent--restored nil)
           (romacs-agent--restore-pending (list dir)))
      (unwind-protect
          (progn
            (clrhash romacs-agent--sessions)
            (make-directory dir t)
            (setf (romacs-agent-id session) id (romacs-agent-dir session) dir (romacs-agent-cwd session) root
                  (romacs-agent-host-socket session) (expand-file-name "none.sock" root))
            (romacs-agent--manifest session nil)
            (with-temp-file (expand-file-name "journal.jsonl" dir)
              (insert "{\"seq\":1,\"t\":1,\"out\":{\"type\":\"result\",\"result\":\"old\"}}\n"
                      "{\"seq\":2,\"t\":2,\"exit\":0}\n"))
            (romacs-agent-restore)
            (romacs-agent-ui--children-flush)
            (should (eq (romacs-agent-ui--state-key (gethash id romacs-agent--sessions)) 'completed))
            (should-not (or toasts desktop)))
        (delete-directory root t)))))

(defun romacs-agent-notify-tests--child (id state)
  (let ((child (romacs-agent--make :id id :harness 'claude :state state :caught-up t
                                   :options '(:parent "173"))))
    (puthash id child romacs-agent--sessions)
    (romacs-agent--index child)
    child))

(ert-deftest romacs-agent-notify-last-child-around-parent-attach ()
  (dolist (before-ack '(t nil))
    (romacs-agent-notify-tests--with
      (setq focus nil)
      (let ((child (romacs-agent-notify-tests--child "child" 'running))
            (proc (make-process :name "notify-parent" :command '("cat") :noquery t)))
        (unwind-protect
            (cl-letf (((symbol-function 'romacs-agent--kept) #'ignore))
              (romacs-agent-ui--summarize-children session)
              (process-put proc 'romacs-agent session)
              (setf (romacs-agent-caught-up session) nil (romacs-agent-connection session) proc)
              (romacs-agent--filter proc '("{\"seq\":1,\"out\":{\"type\":\"result\",\"result\":\"old\"}}"))
              (should (romacs-agent--replaying-p session))
              (when before-ack (romacs-agent--raise child '(:type done :seq 2)))
              (romacs-agent--filter proc '("{\"attached\":1}"))
              (should (romacs-agent-caught-up session))
              (should (eq (romacs-agent-ui--state-key session) 'waiting))
              ;; Both orders still show the last batch's live child row.
              (if before-ack
                  (romacs-agent--raise child '(:type title :text "Renamed"))
                (romacs-agent--raise child '(:type done :seq 2)))
              (should-not (or toasts desktop))
              (romacs-agent-ui--children-flush)
              (romacs-agent--changed session)
              (should (eq (romacs-agent-ui--state-key session) 'completed))
              (should (equal toasts (unless before-ack '("Completed — Worker"))))
              (should (equal desktop toasts)))
          (delete-process proc))))))

(ert-deftest romacs-agent-notify-after-last-worker ()
  (romacs-agent-notify-tests--with
    (let ((child (romacs-agent-notify-tests--child "child" 'running)))
      (romacs-agent-ui--summarize-children session)
      (romacs-agent--raise session '(:type done :seq 1))
      (should (eq (romacs-agent-ui--state-key session) 'waiting))
      (romacs-agent--raise child '(:type done :seq 2))
      (should-not toasts)
      (romacs-agent-ui--children-flush)
      (should (equal toasts '("Completed — Worker"))))))

(ert-deftest romacs-agent-notify-visible-but-unselected ()
  (romacs-agent-notify-tests--with
    (save-window-excursion
      (with-temp-buffer
        (puthash "173" (current-buffer) romacs-agent-log--chats)
        (set-window-buffer (split-window) (current-buffer))
        (setq focus 'unknown)
        (romacs-agent--raise session '(:type done :seq 1))
        (should (equal toasts '("Completed — Worker")))
        (should-not desktop)))))

(ert-deftest romacs-agent-notify-no-copy-or-restore-leak ()
  (romacs-agent-notify-tests--with
    (setq focus nil)
    (let ((copy (copy-romacs-agent session)))
      (romacs-agent--raise copy '(:type done :seq 1)))
    (let ((romacs-agent--restoring t))
      (romacs-agent--raise session '(:type done :seq 2)))
    (romacs-agent--changed session)
    (should-not (or toasts desktop))))

(ert-deftest romacs-agent-notify-failed-delivery-leaves-observers-running ()
  (romacs-agent-notify-tests--with
    (setq focus nil)
    (let ((seen nil))
      (add-hook 'romacs-agent-event-functions (lambda (_ event) (push (plist-get event :type) seen)) t)
      (cl-letf (((symbol-function 'romacs-agent-notify--desktop) (lambda (_) (error "No service")))
                ((symbol-function 'message) #'ignore))
        (romacs-agent--raise session '(:type done :seq 2))
        (romacs-agent--changed session))
      (should (equal seen '(changed done)))
      (should (equal toasts '("Completed — Worker"))))))

(ert-deftest romacs-agent-notify-survives-echo-clear ()
  (romacs-agent-notify-tests--with
    (let ((timer (run-at-time 60 nil #'ignore)))
      (unwind-protect
          (cl-letf (((symbol-function 'romacs-layer-toast)
                     (lambda (text &optional _kind)
                       (push (list (current-buffer) text timer text) romacs-layer--toasts)))
                    ((symbol-function 'romacs-layer--toast-hooks) #'ignore)
                    ((symbol-function 'romacs-layer-hide) #'ignore))
            (romacs-agent--raise session '(:type done :seq 1))
            (romacs-layer-toast-clear)
            (should (equal (nth 3 (car romacs-layer--toasts)) "Completed — Worker")))
        (cancel-timer timer)))))

(defun romacs-agent-notify-tests--retry (limited approval)
  (romacs-agent-notify-tests--with
    (setq focus nil)
    (romacs-agent--raise session (list :type 'done :seq 1 :error t :limit limited))
    (should (equal toasts (list (if limited "At its usage limit — Worker" "Failed — Worker"))))
    (setq toasts nil desktop nil)
    (romacs-agent--raise session '(:type input :seq 2 :text "Retry"))
    (should-not (or toasts desktop))
    (when approval
      (romacs-agent--raise session '(:type approval :request-id "a"))
      (romacs-agent--raise session '(:type answered :request-id "a"))
      (should (equal toasts '("Needs approval — Worker")))
      (should (equal desktop toasts))
      (setq toasts nil desktop nil))
    (should-not (romacs-agent-ui--state-moved-p session '(:type changed)))
    (romacs-agent--raise session '(:type done :seq 3 :error t))
    (should-not (romacs-agent-ui--state-moved-p session '(:type changed)))
    (should (equal toasts '("Failed — Worker")))
    (should (equal desktop toasts))))

(ert-deftest romacs-agent-notify-retry-after-limit ()
  (romacs-agent-notify-tests--retry t nil))

(ert-deftest romacs-agent-notify-retry-after-failure ()
  (romacs-agent-notify-tests--retry nil nil))

(ert-deftest romacs-agent-notify-retry-after-answer ()
  (romacs-agent-notify-tests--retry nil t))

(ert-deftest romacs-agent-notify-held-retry-preserves-view-key ()
  (romacs-agent-notify-tests--with
    (romacs-agent--raise session '(:type done :seq 1 :error t))
    (let ((romacs-agent--held (list nil nil nil nil))
          (announce (symbol-function 'romacs-agent-ui--announce))
          moved)
      (romacs-agent--raise session '(:type input :seq 2 :text "Retry"))
      (romacs-agent--raise session '(:type done :seq 3 :error t))
      (cl-letf (((symbol-function 'romacs-agent-ui--announce)
                 (lambda (&rest args) (push (apply announce args) moved) (car moved))))
        (romacs-agent--release))
      (should (equal moved '(nil nil)))
      (should (equal toasts '("Failed — Worker" "Failed — Worker"))))))

(ert-deftest romacs-agent-notify-live-parent-done-after-catch-up ()
  (romacs-agent-notify-tests--with
    (let ((child (romacs-agent-notify-tests--child "child" 'running)))
      (romacs-agent-ui--summarize-children session)
      (romacs-agent-ui--caught-up session)
      (romacs-agent--raise session '(:type done :seq 1))
      (should (eq (romacs-agent-ui--state-key session) 'waiting))
      (romacs-agent--raise child '(:type done :seq 2))
      (romacs-agent-ui--children-flush)
      (should (equal toasts '("Completed — Worker"))))))

(ert-deftest romacs-agent-notify-live-child-before-sibling-catch-up ()
  (romacs-agent-notify-tests--with
    (let ((child (romacs-agent-notify-tests--child "child" 'running))
          (sibling (romacs-agent-notify-tests--child "sibling" 'idle)))
      (romacs-agent-ui--summarize-children session)
      (romacs-agent--raise session '(:type done :seq 1))
      (should (eq (romacs-agent-ui--state-key session) 'waiting))
      (romacs-agent--raise child '(:type done :seq 2))
      (romacs-agent-ui--caught-up sibling)
      (romacs-agent-ui--children-flush)
      (should (equal toasts '("Completed — Worker"))))))

(ert-deftest romacs-agent-notify-live-child-during-parent-restore ()
  (romacs-agent-notify-tests--with
    (setf (romacs-agent-caught-up session) nil (romacs-agent-state session) 'ended
          (romacs-agent-done-seq session) 3)
    (romacs-agent-ui--restore-workers session nil)
    (romacs-agent--raise (romacs-agent-notify-tests--child "child" 'running) '(:type done :seq 4))
    (romacs-agent-ui--children-flush)
    (should (eq (romacs-agent-ui--state-key session) 'completed))
    (should-not toasts)))

(ert-deftest romacs-agent-notify-parent-starts-replay-before-flush ()
  (romacs-agent-notify-tests--with
    (let ((child (romacs-agent-notify-tests--child "child" 'running))
          (proc (make-process :name "notify-replay" :command '("cat") :noquery t)))
      (unwind-protect
          (progn
            (romacs-agent-ui--summarize-children session)
            (romacs-agent--raise session '(:type done :seq 1))
            (romacs-agent--raise child '(:type done :seq 2))
            (setf (romacs-agent-caught-up session) nil (romacs-agent-connection session) proc)
            (should (romacs-agent--replaying-p session))
            (romacs-agent-ui--children-flush)
            (setf (romacs-agent-caught-up session) t)
            (romacs-agent-ui--caught-up session)
            (romacs-agent-ui--children-flush)
            (should-not toasts))
        (delete-process proc)))))

(ert-deftest romacs-agent-notify-missing-focus-update ()
  (romacs-agent-notify-tests--with
    (setq focus nil)
    (cl-letf (((symbol-function 'frame-parameters) (lambda (&optional _) nil)))
      (romacs-agent--raise session '(:type done :seq 1)))
    (should (equal toasts '("Completed — Worker")))
    (should-not desktop)))

(ert-deftest romacs-agent-notify-other-root-focused ()
  (romacs-agent-notify-tests--with
    (setq focus nil)
    (cl-letf (((symbol-function 'frame-list) (lambda () (list (selected-frame) 'other)))
              ((symbol-function 'frame-parent) (lambda (&optional _) nil))
              ((symbol-function 'frame-parameters)
               (lambda (&optional frame) (list (cons 'last-focus-update (eq frame 'other))))))
      (romacs-agent--raise session '(:type done :seq 1)))
    (should (equal toasts '("Completed — Worker")))
    (should-not desktop)))

(ert-deftest romacs-agent-notify-launch-failure ()
  (romacs-agent-notify-tests--with
    (setf (romacs-agent-caught-up session) nil (romacs-agent-state session) 'starting)
    (romacs-agent--raise session '(:type unstarted :seq 1 :text "could not launch"))
    (romacs-agent--changed session)
    (should (equal toasts '("Failed — Worker")))))

(ert-deftest romacs-agent-notify-mid-turn-exit ()
  (romacs-agent-notify-tests--with
    (romacs-agent--raise session '(:type input :seq 1 :text "Go"))
    (romacs-agent--raise session '(:type exit :seq 2 :status 1))
    (romacs-agent--changed session)
    (should (equal toasts '("Failed — Worker")))))

(ert-deftest romacs-agent-notify-plan-offer ()
  (romacs-agent-notify-tests--with
    (setf (romacs-agent-options session) '(:plan t))
    (romacs-agent--raise session '(:type plan :seq 1 :proceed t))
    (should-not toasts)
    (romacs-agent--raise session '(:type done :seq 2))
    (romacs-agent--changed session)
    (should (equal toasts '("Asks you — Worker")))))

(ert-deftest romacs-agent-notify-desktop-command-and-failure ()
  (let ((system-type 'gnu/linux) request report)
    (cl-letf (((symbol-function 'make-process) (lambda (&rest args) (setq request args)))
              ((symbol-function 'process-status) (lambda (_) 'exit))
              ((symbol-function 'process-exit-status) (lambda (_) 1))
              ((symbol-function 'message) (lambda (&rest args) (setq report (apply #'format args)))))
      (romacs-agent-notify--desktop "--title $x")
      (should (equal (plist-get request :command) '("notify-send" "--app-name=Romacs" "--" "--title $x")))
      (should (plist-get request :noquery))
      (funcall (plist-get request :sentinel) 'helper "failed with code 1\n")
      (should (equal report "Agent desktop notification failed: failed with code 1")))))

(ert-deftest romacs-agent-notify-darwin-passes-text-as-data ()
  (let ((system-type 'darwin) (text "--title \"$x\"
second line") request)
    (cl-letf (((symbol-function 'make-process) (lambda (&rest args) (setq request args))))
      (romacs-agent-notify--desktop text)
      (let ((command (plist-get request :command)))
        (should (equal (seq-take command 2) '("/usr/bin/osascript" "-e")))
        (should (string-match-p "display notification" (nth 2 command)))
        (should-not (string-search text (nth 2 command)))
        (should (equal (nthcdr 3 command) (list "--" text)))))))

(provide 'romacs-agent-notify-tests)
;;; romacs-agent-notify-tests.el ends here
