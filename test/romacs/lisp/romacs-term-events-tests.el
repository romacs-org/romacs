;;; romacs-term-events-tests.el --- Tests for terminal shell-integration events  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Drives `romacs-term-events' with drained event plists and stubbed
;; native marks: status, progress, exit, notification and output hooks;
;; prompt navigation and last-output bounds; hyperlink opening; the
;; resume command and its desktop round trip.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-term-events)
(require 'romacs-term-keep)
(require 'romacs-agent-term)

(defmacro romacs-term-events-tests--with-terminal (&rest body)
  "Run BODY in a temporary buffer that owns fake terminal session 7."
  (declare (indent 0) (debug t))
  `(with-temp-buffer
     (setq-local romacs-term-session 7)
     ,@body))

(ert-deftest romacs-term-events-sideband-runs-hooks ()
  "Status, exit, notification and output news reach their hooks once."
  (romacs-term-events-tests--with-terminal
    (let* ((seen nil)
           (romacs-term-status-change-functions
            (list (lambda (old new) (push (list 'status (plist-get old :state) (plist-get new :state)) seen))))
           (romacs-term-command-finished-functions (list (lambda (exit) (push (list 'exit exit) seen))))
           (romacs-term-notification-functions (list (lambda (title body) (push (list 'note title body) seen))))
           (romacs-term-output-hook (list (lambda () (push '(output) seen)))))
      (romacs-term--apply-event (current-buffer)
                                '(:status (:state working :message "hi" :progress 40)
                                  :progress (:state normal :percent 50)
                                  :completions (3) :finished t :exit 3
                                  :notifications (("agent" . "done"))
                                  :output t))
      (romacs-term--apply-event (current-buffer) '(:status (:state done)))
      (should (equal (nreverse seen)
                     '((status nil working) (exit 3) (note "agent" "done") (output) (status working done))))
      (should (eq (plist-get romacs-term-program-status :state) 'done))
      (should (numberp (plist-get romacs-term-program-status :updated)))
      (should (equal romacs-term-progress '(:state normal :percent 50)))
      (should (equal romacs-term-last-exit-code 3)))))

(ert-deftest romacs-term-events-every-completion-runs-the-hook-in-order ()
  "Commands finished in one publication each run the hook, in order."
  (romacs-term-events-tests--with-terminal
    (let* ((seen nil)
           (romacs-term-command-finished-functions (list (lambda (exit) (push exit seen)))))
      (romacs-term--apply-event (current-buffer) '(:completions (1 nil 2) :finished t :exit 2))
      (should (equal (nreverse seen) '(1 nil 2)))
      (should (equal romacs-term-last-exit-code 2)))))

(ert-deftest romacs-term-events-hostless-directory-calls-no-file-handler ()
  "A local OSC 7 directory is checked with no file name handlers."
  (romacs-term-events-tests--with-terminal
    (let* ((called nil)
           (file-name-handler-alist
            (cons (cons "\\`/fake:" (lambda (&rest args) (push args called) nil)) file-name-handler-alist))
           (start default-directory))
      (romacs-term--apply-event (current-buffer) '(:cwd "/fake:host:/tmp/"))
      (should-not called)
      (should (equal default-directory start))
      (romacs-term--apply-event (current-buffer) (list :cwd temporary-file-directory))
      (should (equal default-directory (file-name-as-directory temporary-file-directory)))
      (romacs-term--apply-event (current-buffer) '(:cwd "/srv/" :cwd-host "elsewhere"))
      (should (equal default-directory (file-name-as-directory temporary-file-directory)))
      (should (equal romacs-term-directory-host "elsewhere")))))

(ert-deftest romacs-term-events-first-publication-clears-a-restored-resume ()
  "A publication's resume, none included, replaces a restored one."
  (romacs-term-events-tests--with-terminal
    (setq romacs-term-resume-command "stale" romacs-term-resume-directory "/old/")
    (romacs-term--apply-event (current-buffer) '(:resume nil))
    (should-not romacs-term-resume-command)
    (should-not romacs-term-resume-directory)))

(ert-deftest romacs-term-events-resume-waits-for-the-shell ()
  "Resuming types into a running terminal only while its shell is in front."
  (romacs-term-events-tests--with-terminal
    (setq romacs-term-resume-command "vim notes")
    (let ((pasted nil) (front nil) (alternate t))
      (cl-letf (((symbol-function 'romacs-term-running-p) (lambda () t))
                ((symbol-function 'romacs-term--snap) (lambda () 7))
                ((symbol-function 'romacs--term-state) (lambda (_session) (list :running t :shell-foreground front :alternate alternate)))
                ((symbol-function 'romacs--term-paste) (lambda (_session text) (setq pasted text))))
        (should-error (romacs-term-resume) :type 'user-error)
        (should-not pasted)
        (setq front t)
        (should-error (romacs-term-resume) :type 'user-error)
        (should-not pasted)
        (setq alternate nil)
        (romacs-term-resume)
        (should (equal pasted "vim notes"))))))

(ert-deftest romacs-term-events-output-bounds-respect-narrowing ()
  "Output bounds are clamped to the accessible region, nil outside it."
  (romacs-term-events-tests--with-terminal
    (insert "$ ls\nfile\nmore\n$ ")
    (cl-letf (((symbol-function 'romacs--term-marks) (lambda (_session) '((1 3 6 15 0))))
              ((symbol-function 'romacs--term-state) (lambda (_session) nil)))
      (narrow-to-region 8 12)
      (should (equal (romacs-term-last-output-bounds) '(8 . 12)))
      (romacs-term-copy-last-output)
      (should (equal (current-kill 0) "le\nm"))
      (narrow-to-region 16 18)
      (should-not (romacs-term-last-output-bounds))
      (should-error (romacs-term-copy-last-output) :type 'user-error))))

(ert-deftest romacs-term-events-status-cue-names-state-and-percent ()
  "The mode-line cue shows an active state and percent in its face."
  (romacs-term-events-tests--with-terminal
    (setq romacs-term-program-status '(:state working :progress 40 :message "busy"))
    (let ((cue (romacs-term--status-cue)))
      (should (equal cue " working 40%"))
      (should (eq (get-text-property 1 'face cue) 'romacs-term-status-working))
      (should (equal (get-text-property 1 'help-echo cue) "busy")))
    (setq romacs-term-program-status '(:state idle))
    (should-not (romacs-term--status-cue))
    (setq romacs-term-program-status nil romacs-term-progress '(:state indeterminate))
    (should (equal (romacs-term--status-cue) " busy"))))

(ert-deftest romacs-term-events-prompt-navigation-and-output-bounds ()
  "Prompt motion follows the marks; output bounds end at D, else the cursor."
  (romacs-term-events-tests--with-terminal
    (insert "$ ls\nfile\n$ make\nbuilding\n$ ")
    (let ((marks '((1 3 6 11 0) (11 13 18 nil nil))))
      (cl-letf (((symbol-function 'romacs--term-marks) (lambda (_session) marks))
                ((symbol-function 'romacs--term-state) (lambda (_session) '(:cursor 27))))
        (goto-char (point-max))
        (romacs-term-previous-prompt)
        (should (= (point) 13))
        (romacs-term-previous-prompt)
        (should (= (point) 3))
        (should-error (romacs-term-previous-prompt) :type 'user-error)
        (romacs-term-next-prompt 1)
        (should (= (point) 13))
        (should (equal (romacs-term-last-output-bounds) '(18 . 27)))
        (setq marks '((1 3 6 11 0)))
        (should (equal (romacs-term-last-output-bounds) '(6 . 11)))
        (romacs-term-copy-last-output)
        (should (equal (current-kill 0) "file\n"))
        (setq marks '((1 3 20 9 0)))
        (should-not (romacs-term-last-output-bounds))
        (setq marks nil)
        (should-not (romacs-term-last-output-bounds))))))

(ert-deftest romacs-term-events-open-hyperlink-at-point ()
  "The hyperlink under point opens through `browse-url'."
  (romacs-term-events-tests--with-terminal
    (insert "see " (propertize "docs" 'romacs-term-hyperlink "https://example.org/") " now")
    (let ((opened nil))
      (cl-letf (((symbol-function 'browse-url) (lambda (url &rest _) (setq opened url))))
        (goto-char 6)
        (romacs-term-open-hyperlink-at-point)
        (should (equal opened "https://example.org/"))
        (goto-char 2)
        (should-error (romacs-term-open-hyperlink-at-point) :type 'user-error)))))

(ert-deftest romacs-term-events-resume-command-and-desktop ()
  "A resume request becomes a command line kept, never run, across desktop."
  (romacs-term-events-tests--with-terminal
    (romacs-term--apply-event (current-buffer) '(:resume (:argv ("vim" "my notes") :directory "/tmp/")))
    (should (equal romacs-term-resume-command "vim my\\ notes"))
    (should (equal romacs-term-resume-directory "/tmp/"))
    (romacs-term--apply-event (current-buffer) '(:resume (:command "claude --resume x")))
    (should (equal romacs-term-resume-command "claude --resume x"))
    (setq-local romacs-term-handle "h1")
    (let ((misc (romacs-term--desktop-save nil)))
      (should (equal (plist-get misc :resume-command) "claude --resume x"))
      (should-not (plist-get misc :resume-directory)))))

(ert-deftest romacs-term-events-batch-survives-early-exits ()
  "A throw, error or quit in one terminal event still applies the rest
of the batch in order and lets the exit propagate outward."
  (let ((b1 (generate-new-buffer " *term-1*"))
        (b2 (generate-new-buffer " *term-2*"))
        (b3 (generate-new-buffer " *term-3*")))
    (unwind-protect
        (progn
          (dolist (buf (list b1 b2 b3))
            (with-current-buffer buf (setq-local romacs-term-session 7)))
          (dolist (how '(throw quit error))
            (let* ((seen nil)
                   (queued (list (cons b1 '(:status (:state working)))
                                 (cons b2 '(:status (:state blocked)))
                                 (cons b3 '(:status (:state done)))))
                   (romacs-term-status-change-functions
                    (list (lambda (_old new)
                            (push (cons (current-buffer) (plist-get new :state)) seen)
                            (when (eq (current-buffer) b1)
                              (cond ((eq how 'throw) (throw 'top-level 'left))
                                    ((eq how 'quit) (signal 'quit nil)))))))
                   (orig-update (symbol-function 'force-mode-line-update)))
              (cl-letf (((symbol-function 'romacs--term-drain-events)
                         (lambda () (prog1 queued (setq queued nil))))
                        ((symbol-function 'force-mode-line-update)
                         (lambda (&optional all)
                           (funcall orig-update all)
                           (when (and (eq how 'error) (eq (current-buffer) b1))
                             (error "boom")))))
                (pcase how
                  ('throw (should (eq (catch 'top-level (romacs-term--on-events)) 'left)))
                  ('quit (should (eq (condition-case nil (progn (romacs-term--on-events) nil) (quit 'quitted))
                                     'quitted)))
                  ('error (should-error (romacs-term--on-events) :type 'error))))
              (should (equal (nreverse seen)
                             (if (eq how 'error)
                                 (list (cons b2 'blocked) (cons b3 'done))
                               (list (cons b1 'working) (cons b2 'blocked) (cons b3 'done)))))
              (should (eq (plist-get (buffer-local-value 'romacs-term-program-status b3) :state) 'done)))))
      (kill-buffer b1)
      (kill-buffer b2)
      (kill-buffer b3))))

;;;; A hook that leaves or ends its terminal

(defconst romacs-term-events-tests--fields
  '(romacs-term-program-status romacs-term-progress romacs-term-last-exit-code
    romacs-term-resume-command romacs-term-resume-directory romacs-term--exit-notified)
  "What an event's news after its title is written to.")

(defconst romacs-term-events-tests--tail
  '(:status (:state error) :progress (:state error :percent 9)
    :resume (:command "again" :directory "/a/") :completions (3)
    :notifications (("note" . "body")) :output t :exited t)
  "An event with every field after the title.")

(defun romacs-term-events-tests--state (buffer)
  "Return the event fields of BUFFER."
  (mapcar (lambda (field) (buffer-local-value field buffer)) romacs-term-events-tests--fields))

(defun romacs-term-events-tests--deliver (event leave)
  "Deliver EVENT to terminal A, whose every hook first calls LEAVE with A and B.
Return a plist: `:seen', the hooks that ran after LEAVE as (HOOK . BUFFER),
in order, `:a' and `:b', the buffers' names, `:state', A's fields or nil
when it is dead, and `:before' and `:after', the fields of terminal B."
  (let* ((a (generate-new-buffer " *term-a*")) (b (generate-new-buffer " *term-b*"))
         (names (list :a (buffer-name a) :b (buffer-name b)))
         (seen nil)
         (note (lambda (hook) (list (lambda (&rest _) (funcall leave a b))
                                    (lambda (&rest _) (push (cons hook (buffer-name)) seen)))))
         (romacs-term-title-functions (funcall note 'title))
         (romacs-term-status-change-functions (funcall note 'status))
         (romacs-term-progress-change-functions (funcall note 'progress))
         (romacs-term-command-finished-functions (funcall note 'command))
         (romacs-term-notification-functions (funcall note 'notification))
         (romacs-term-output-hook (funcall note 'output))
         (romacs-term-exit-hook (cdr (funcall note 'exit)))
         (romacs-term-attach-failed-functions (cdr (funcall note 'attach-failed)))
         (romacs-term-bell-function (lambda () (funcall leave a b))))
    (unwind-protect
        (progn
          (dolist (buffer (list a b))
            (with-current-buffer buffer (setq-local romacs-term-session 7)))
          (with-current-buffer b
            (setq romacs-term-program-status '(:state working)
                  romacs-term-progress '(:state normal :percent 50)
                  romacs-term-last-exit-code 42
                  romacs-term-resume-command "b" romacs-term-resume-directory "/b/")
            (setq-local romacs-term--exit-notified nil))
          (let ((before (romacs-term-events-tests--state b)))
            (romacs-term--apply-event a event)
            (append (list :seen (reverse seen) :before before
                          :after (romacs-term-events-tests--state b)
                          :state (and (buffer-live-p a) (romacs-term-events-tests--state a)))
                    names)))
      (when (buffer-live-p a) (kill-buffer a))
      (kill-buffer b))))

(ert-deftest romacs-term-events-a-hook-that-selects-another-terminal-moves-no-news ()
  "Every field and hook of an event stays with its own terminal, in order."
  (let* ((got (romacs-term-events-tests--deliver romacs-term-events-tests--tail
                                                 (lambda (_a b) (set-buffer b))))
         (a (plist-get got :a)))
    (should (equal (plist-get got :after) (plist-get got :before)))
    (should (equal (plist-get got :seen)
                   (mapcar (lambda (hook) (cons hook a))
                           '(status progress command notification output exit))))
    (pcase-let ((`(,status . ,rest) (plist-get got :state)))
      (should (eq (plist-get status :state) 'error))
      (should (equal rest '((:state error :percent 9) 3 "again" "/a/" t))))))

(ert-deftest romacs-term-events-a-hook-that-kills-its-terminal-ends-the-event ()
  "The rest of a dead terminal's event reaches neither hooks nor another terminal."
  (let ((got (romacs-term-events-tests--deliver
              romacs-term-events-tests--tail
              (lambda (a b) (with-current-buffer a (setq romacs-term-session nil))
                (kill-buffer a) (set-buffer b)))))
    (should (equal (plist-get got :after) (plist-get got :before)))
    (should-not (plist-get got :seen))))

(ert-deftest romacs-term-events-a-hook-that-ends-its-session-keeps-the-attach-failure ()
  "A live terminal without a session hears its failed attach and nothing else."
  (let ((got (romacs-term-events-tests--deliver
              (append '(:title "t" :attach-failed "refused") romacs-term-events-tests--tail)
              (lambda (a _b) (with-current-buffer a (setq romacs-term-session nil))))))
    (should (equal (plist-get got :seen) (list (cons 'attach-failed (plist-get got :a)))))
    (should (equal (plist-get got :state) '(nil nil nil nil nil nil)))))

(ert-deftest romacs-term-events-a-bell-that-selects-another-terminal-moves-no-news ()
  "What follows the bell, a failed attach first, is still its own terminal's."
  (let* ((got (romacs-term-events-tests--deliver '(:bell t :attach-failed "refused" :resume (:command "again"))
                                                 (lambda (_a b) (set-buffer b)))))
    (should (equal (plist-get got :seen) (list (cons 'attach-failed (plist-get got :a)))))
    (should (equal (plist-get got :after) (plist-get got :before)))
    (should (equal (nth 3 (plist-get got :state)) "again"))))

;;;; A listener that leaves its terminal to the ones after it

(defun romacs-term-events-tests--select (_a b)
  "Make terminal B current."
  (set-buffer b))

(defun romacs-term-events-tests--kill (a b)
  "Kill terminal A and make terminal B current."
  (let ((kill-buffer-query-functions nil)) (kill-buffer a))
  (set-buffer b))

(defun romacs-term-events-tests--with-pair (function)
  "Call FUNCTION with two terminals, A of session 7 and B of session 8.
Return what it returns.  No native session is closed."
  (let ((a (generate-new-buffer " *term-a*")) (b (generate-new-buffer " *term-b*")))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs--term-close) #'ignore))
          (with-current-buffer a (insert "text a") (setq-local romacs-term-session 7))
          (with-current-buffer b (insert "text b") (setq-local romacs-term-session 8))
          (funcall function a b))
      (when (buffer-live-p a) (kill-buffer a))
      (kill-buffer b))))

(defun romacs-term-events-tests--attach-failure (leave)
  "Fail A's attach where the first listener calls LEAVE with A and B.
Return B's session and text, and where a listener after the keeper's ran."
  (romacs-term-events-tests--with-pair
   (lambda (a b)
     (let* ((last nil)
            (romacs-term-attach-failed-functions
             (list (lambda (_) (funcall leave a b)) #'romacs-term-keep--on-attach-failed
                   (lambda (_) (setq last (buffer-name))))))
       (romacs-term--apply-event a '(:attach-failed "refused"))
       (with-current-buffer b (list romacs-term-session (buffer-string) last))))))

(ert-deftest romacs-term-events-an-attach-listener-that-selects-another-terminal ()
  "The failed terminal is let go, not the selected one, and later listeners run."
  (should (equal (romacs-term-events-tests--attach-failure #'romacs-term-events-tests--select)
                 '(8 "text b" " *term-a*"))))

(ert-deftest romacs-term-events-an-attach-listener-that-kills-its-terminal ()
  "No later listener takes the terminal now current for the failed one."
  (should (equal (romacs-term-events-tests--attach-failure #'romacs-term-events-tests--kill)
                 '(8 "text b" nil))))

(defun romacs-term-events-tests--exit-watches (leave)
  "Exit A where the first listener calls LEAVE with A and B.
Return whether the agent watches on A and on B saw an exit."
  (romacs-term-events-tests--with-pair
   (lambda (a b)
     (let* ((watch-a (list :buffer a :exited nil)) (watch-b (list :buffer b :exited nil))
            (romacs-agent-term--watches (list watch-a watch-b))
            (romacs-term-exit-hook (list (lambda () (funcall leave a b))
                                         #'romacs-agent-term-wait--on-exit)))
       (romacs-term--apply-event a '(:exited t))
       (list (plist-get watch-a :exited) (plist-get watch-b :exited))))))

(ert-deftest romacs-term-events-an-exit-listener-that-selects-another-terminal ()
  "The agent waiting on the exited terminal hears of it, no other one."
  (should (equal (romacs-term-events-tests--exit-watches #'romacs-term-events-tests--select)
                 '(t nil))))

(ert-deftest romacs-term-events-an-exit-listener-that-kills-its-terminal ()
  "No agent hears that the terminal now current has exited."
  (should (equal (romacs-term-events-tests--exit-watches #'romacs-term-events-tests--kill)
                 '(nil nil))))

(defun romacs-term-events-tests--bell-clipboard (in-a in-b)
  "Return the kills A's clipboard write makes after its bell selects B.
IN-A and IN-B say whether each terminal takes clipboard writes."
  (romacs-term-events-tests--with-pair
   (lambda (a b)
     (with-current-buffer a (setq-local romacs-term-osc52-clipboard in-a))
     (with-current-buffer b (setq-local romacs-term-osc52-clipboard in-b))
     (let ((kill-ring nil) (kill-ring-yank-pointer nil) (interprogram-cut-function nil)
           (romacs-term-bell-function (lambda () (set-buffer b))))
       (romacs-term--apply-event a '(:bell t :clipboard "payload"))
       (mapcar #'substring-no-properties kill-ring)))))

(ert-deftest romacs-term-events-a-bell-lends-no-clipboard-permission ()
  "A terminal's own option decides on its clipboard writes, whatever the bell selects."
  (should (equal (list (romacs-term-events-tests--bell-clipboard nil t)
                       (romacs-term-events-tests--bell-clipboard t nil))
                 '(nil ("payload")))))

(provide 'romacs-term-events-tests)
;;; romacs-term-events-tests.el ends here
