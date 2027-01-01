;;; romacs-agent-launch-owner-tests.el --- Launch phases, stop and restart recovery -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-test-socket)
  (require 'romacs-agent-test-before-launch))
(require 'romacs-agent)

(ert-deftest romacs-agent-before-launch-stop-at-every-phase-and-after-veto ()
  ;; Stop at checking, direnv, spawn (systemd-run) and manifest write must
  ;; behave cleanly both on a fresh resume and on a retry after a veto
  ;; (with hooks still present or removed — regression for G45-04).
  (let ((real-launch (symbol-function 'romacs-agent--launch))
        (real-manifest (symbol-function 'romacs-agent--manifest)))
    (dolist (after-veto '(nil hooks-on hooks-off))
      (dolist (where '(checking direnv spawn manifest))
        (unless (and (eq after-veto 'hooks-off) (eq where 'checking))
          (romacs-agent-before-launch-tests--with
            (let* (stopped stop-calls hosts child
                   (hook (lambda (_) (setq login (make-process :name "login" :command '("cat")
                                                               :connection-type 'pipe :noquery t)))))
              (if after-veto
                  (let ((romacs-agent-before-launch-functions (list (lambda (_) (user-error "Denied")))))
                    (should-error (romacs-agent-start root "keep" nil "codex" nil (lambda (c) (setq child c)))
                                  :type 'user-error))
                (setq child (romacs-agent--create :id (romacs-agent--uuid) :harness 'codex :provider "codex"
                                                  :cwd root :title "Work" :state 'ended))
                (romacs-agent--manifest child nil))
              (let ((romacs-agent-before-launch-functions
                     (cond ((eq where 'checking) (list hook))
                           ((eq after-veto 'hooks-off) nil)
                           (t '(ignore)))))
                ;; SMELL(test-stub): Restore real launch so direnv, spawn and manifest run.
                (cl-letf (((symbol-function 'romacs-agent--launch) real-launch)
                          ;; SMELL(test-stub): No notes host exists in this isolated fixture.
                          ((symbol-function 'romacs-agent--end-notes-host) #'ignore)
                          ;; SMELL(test-stub): No relay server runs in this isolated fixture.
                          ((symbol-function 'romacs-agent-relay-claimed) #'ignore)
                          ;; SMELL(test-stub): Exercise unit tracking without invoking systemd.
                          ((symbol-function 'romacs-agent--session-host-tracking) (lambda (_) 'unit))
                          ;; SMELL(test-stub): Count host stops without signalling systemd.
                          ((symbol-function 'romacs-agent--stop-harness) (lambda (&rest _) (cl-incf stop-calls)))
                          ;; SMELL(test-stub): Inject Stop during direnv environment preparation.
                          ((symbol-function 'romacs-agent--project-environment)
                           (lambda (env)
                             (when (and (eq where 'direnv) (not stopped))
                               (setq stopped t) (romacs-agent-stop child))
                             env))
                          ;; SMELL(test-stub): Inject Stop while systemd-run spawns the unit.
                          ((symbol-function 'romacs-agent--launch-unit)
                           (lambda (&rest _)
                             (cl-incf hosts)
                             (when (and (eq where 'spawn) (not stopped))
                               (setq stopped t) (romacs-agent-stop child))
                             t))
                          ;; SMELL(test-stub): Inject Stop during the post-spawn manifest write.
                          ((symbol-function 'romacs-agent--manifest)
                           (lambda (&rest args)
                             (when (and (eq where 'manifest) (not stopped))
                               (setq stopped t) (romacs-agent-stop child))
                             (apply real-manifest args))))
                  (setq stop-calls 0 hosts 0)
                  (pcase where
                    ('checking
                     (romacs-agent-resume child)
                     (should (process-live-p login))
                     (setq stopped t)
                     (romacs-agent-stop child)
                     (should-not (process-live-p login))
                     (should (eq (romacs-agent-state child) 'unstarted))
                     (should-not (romacs-agent-stopped child))
                     (should (= hosts 0)))
                    ('direnv
                     (should-error (romacs-agent-resume child))
                     (should stopped)
                     (should (romacs-agent-stopped child))
                     (should (= hosts 0)))
                    ((or 'spawn 'manifest)
                     (romacs-agent-resume child)
                     (should stopped)
                     (should (= hosts 1))
                     (should (= stop-calls 1))
                     (should (romacs-agent-stopped child))
                     (should (eq (romacs-agent-lease-phase (romacs-agent--lease child)) 'awaited)))))))))))))

(ert-deftest romacs-agent-before-launch-restart-mid-check-recovers-queued-work ()
  ;; A restart during a check resumes queued work (persistent, delegated,
  ;; per-turn) and leaves an empty persistent session asleep.  Veto or
  ;; Stop clears the reaped marker so reload never auto-resumes them.
  (dolist (case '(persistent-queued persistent-empty delegated per-turn vetoed stopped))
    (romacs-agent-before-launch-tests--with
      (let* (checks
             (hook (lambda (s)
                     (push (romacs-agent-id s) checks)
                     (if (eq case 'vetoed) (user-error "Expired")
                       (setq login (make-process :name "login" :command '("cat")
                                                 :connection-type 'pipe :noquery t)))))
             (romacs-agent-before-launch-functions (list hook))
             session dir)
        (pcase case
          ('persistent-queued (setq session (romacs-agent-start root "work" nil "codex")))
          ('persistent-empty (setq session (romacs-agent-start root nil nil "codex")))
          ('delegated
           (let ((parent (romacs-agent-before-launch-tests--turn root)))
             (setq session (romacs-agent-start root "brief" nil "codex"
                                               (list :parent (romacs-agent-id parent))))))
          ('per-turn
           (setq session (romacs-agent-before-launch-tests--turn root))
           (romacs-agent-send session "work"))
          ('vetoed
           (should-error (romacs-agent-start root "work" nil "codex" nil (lambda (c) (setq session c)))
                         :type 'user-error))
          ('stopped
           (setq session (romacs-agent-start root "work" nil "codex"))
           (romacs-agent-stop session)))
        (setq dir (romacs-agent-dir session))
        (when (memq case '(persistent-queued persistent-empty delegated))
          (should (romacs-agent-reaped-p session)))
        (when (memq case '(vetoed stopped))
          (should-not (romacs-agent-stopped session)))
        (romacs-agent--attempt-over session)
        (let ((romacs-agent--sessions (make-hash-table :test #'equal))
              (romacs-agent-before-launch-functions (list (lambda (s) (push (romacs-agent-id s) checks)))))
          (let ((loaded (romacs-agent--load dir)))
            (romacs-agent--resume-restored loaded)
            (pcase case
              ((or 'persistent-queued 'delegated 'per-turn)
               (should (equal started (list loaded)))
               (should (= (length checks) 2)))
              ('persistent-empty
               (should (eq (romacs-agent-state loaded) 'idle))
               (should-not started)
               (romacs-agent-resume loaded)
               (should (equal started (list loaded)))
               (should (= (length checks) 2)))
              ((or 'vetoed 'stopped)
               (should-not started)
               (should (= (length checks) 1))))))))))

(ert-deftest romacs-agent-before-launch-reaped-during-check-preserves-watches-and-children ()
  ;; Writing `reaped' while checking must not mark the session stopped for
  ;; watches or let-go child reaping.
  (require 'romacs-agent-watch-state)
  (require 'romacs-agent-reap)
  (romacs-agent-before-launch-tests--with
    (let* ((romacs-agent-before-launch-functions
            (list (lambda (_) (setq login (make-process :name "login" :command '("cat")
                                                        :connection-type 'pipe :noquery t)))))
           (session (romacs-agent-start root "work" nil "codex")))
      (should (romacs-agent--checking-p session))
      (should (romacs-agent-reaped-p session))
      (should-not (romacs-agent-watch--stopped-p session))
      (should-not (romacs-agent-tools--let-go-p (romacs-agent-id session)))
      (romacs-agent-stop session))))

(ert-deftest romacs-agent-before-launch-polls-wait-through-per-turn-preparation ()
  ;; Delegate and service polls must stay waiting while a per-turn launch
  ;; is still preparing after async approval, then report a config failure.
  (require 'romacs-agent-service-commands)
  (romacs-agent-before-launch-tests--with
    (let* ((romacs-agent-before-launch-functions
            (list (lambda (_s) (setq login (make-process :name "login" :command '("cat")
                                                         :connection-type 'pipe :noquery t)))))
           (session (romacs-agent-before-launch-tests--turn root))
           (poll (cadr (romacs-agent-tools--started session (lambda () 'accepted) t)))
           (orig-check (symbol-function 'romacs-agent--check-session-config))
           mid-delegate mid-service checked)
      (romacs-agent-send session "first" nil nil nil nil t)
      (setf (romacs-agent-config-dir session) (expand-file-name "gone" root))
      ;; SMELL(test-stub): Poll while configuration validation runs in preparing phase.
      (cl-letf (((symbol-function 'romacs-agent--check-session-config)
                 (lambda (s)
                   (when (and (eq s session) (not checked))
                     (setq checked t
                           mid-delegate (funcall poll)
                           mid-service (romacs-agent-service--launch-state s)))
                   (funcall orig-check s))))
        (let ((until (+ (float-time) 5)))
          (process-send-eof login)
          (while (and (or (process-live-p login)
                          (eq (cdr (car (gethash session romacs-agent--attempts))) login))
                      (< (float-time) until))
            (accept-process-output nil 0.1))))
      (should checked)
      (should-not mid-delegate)
      (should (eq mid-service 'waiting))
      (should-not started)
      (should-error (funcall poll) :type 'user-error)
      (let ((svc (romacs-agent-service--launch-state session)))
        (should (eq (car-safe svc) 'error))
        (should (equal (nth 2 svc) "not-live"))))))

(ert-deftest romacs-agent-before-launch-per-turn-stop-does-not-block-later-send ()
  ;; An ordinary Stop outside checking leaves a stopped marker; a later
  ;; checked per-turn send must clear it and succeed (G45-05).
  (romacs-agent-before-launch-tests--with
    (let ((session (romacs-agent-before-launch-tests--turn root))
          (romacs-agent-before-launch-functions '(ignore)))
      ;; SMELL(test-stub): This per-turn fixture has no host to signal.
      (cl-letf (((symbol-function 'romacs-agent--stop-harness) #'ignore))
        (romacs-agent-stop session))
      (should (romacs-agent-stopped session))
      (romacs-agent-send session "after stop" nil nil nil nil t)
      (should (equal started (list session)))
      (should-not (romacs-agent-queue session)))))

(ert-deftest romacs-agent-before-launch-hold-predicate-not-entered-while-checking ()
  ;; Sending a user message while checks wait must not run hold predicates
  ;; or launch a second login even if a predicate would stop the session.
  (dolist (turn '(nil t))
    (romacs-agent-before-launch-tests--with
      (let* ((logins 0) (predicates 0)
             (romacs-agent-before-launch-functions
              (list (lambda (_)
                      (cl-incf logins)
                      (setq login (make-process :name "login" :command '("cat")
                                                :connection-type 'pipe :noquery t)))))
             (session (if turn (romacs-agent-before-launch-tests--turn root)
                        (romacs-agent-start root "first" nil "codex"))))
        (when turn (romacs-agent-send session "first"))
        (let ((romacs-agent-hold-functions
               (list (lambda (s)
                       (when (eq s session) (cl-incf predicates) (romacs-agent-stop s))
                       nil))))
          (romacs-agent-send session "second" nil nil nil nil t))
        (should (= logins 1))
        (should (= predicates 0))
        (should (romacs-agent--checking-p session))
        (should (equal (mapcar #'romacs-agent-item-text (romacs-agent-queue session)) '("first" "second")))
        (romacs-agent-stop session)
        (should (eq (romacs-agent-state session) 'unstarted))))))

(ert-deftest romacs-agent-before-launch-armed-selection-retry-runs-once ()
  ;; Retrying with an armed selection must invoke the hook once on per-turn
  ;; and must not trigger a nested resume error on stopped persistent sessions.
  (romacs-agent-before-launch-tests--with
    (let* ((calls 0)
           (romacs-agent-before-launch-functions
            (list (lambda (_) (setq login (make-process :name "login" :command '("cat")
                                                        :connection-type 'pipe :noquery t)))))
           (turn (romacs-agent-before-launch-tests--turn root))
           (persistent (romacs-agent--create :id (romacs-agent--uuid) :harness 'codex :provider "codex"
                                             :cwd root :title "Work" :state 'unstarted)))
      ;; SMELL(test-stub): No host exists to journal the test selection.
      (cl-letf (((symbol-function 'romacs-agent--note) #'ignore))
        (romacs-agent-send turn "work")
        (romacs-agent-select turn "new" nil)
        (romacs-agent-stop turn)
        (let ((romacs-agent-before-launch-functions
               (list (lambda (_) (when (= (cl-incf calls) 1) (user-error "Denied"))))))
          (romacs-agent-resume turn))
        (should (= calls 1))
        (should-not started)
        (romacs-agent--manifest persistent nil)
        (romacs-agent--enqueue persistent (romacs-agent-item "keep" :user t))
        (romacs-agent--set-stopped persistent t)
        (setf (romacs-agent-pending-selection persistent)
              '(:state armed :model "new" :effort nil :provider "codex"))
        (let ((romacs-agent-before-launch-functions nil))
          (romacs-agent-resume persistent))
        (should (equal started (list persistent)))
        (should (equal (plist-get (romacs-agent-options persistent) :model) "new"))))))

(ert-deftest romacs-agent-before-launch-unstarted-live-replay-keeps-armed-switch ()
  ;; A live, uncaught-up attachment with an unstarted record must keep an armed
  ;; provider switch pending across a user send until replay catches up (G45-08).
  (romacs-agent-before-launch-tests--with
    (let* ((d1 (expand-file-name "c1" root)) (d2 (expand-file-name "c2" root))
           (romacs-agent-providers (list (list "codex" :harness 'codex :config-dir d1)
                                         (list "codex-alt" :harness 'codex :config-dir d2)))
           (session (romacs-agent--create :id (romacs-agent--uuid) :harness 'codex :provider "codex"
                                          :config-dir d1 :cwd root :title "Replay" :state 'unstarted))
           (conn (make-pipe-process :name "replay-conn" :noquery t))
           restarted)
      (make-directory d1 t)
      (make-directory d2 t)
      (unwind-protect
          ;; SMELL(test-stub): Count selection restarts without running a real supervisor.
          (cl-letf (((symbol-function 'romacs-agent--restart) (lambda (s) (push s restarted))))
            (romacs-agent--manifest session nil)
            (setf (romacs-agent-connection session) conn (romacs-agent-caught-up session) nil)
            (romacs-agent-select session "new-model" nil "codex-alt")
            (should (eq (plist-get (romacs-agent-pending-selection session) :state) 'armed))
            (romacs-agent-send session "hello during replay" nil nil nil nil t)
            (should (eq (plist-get (romacs-agent-pending-selection session) :state) 'armed))
            (should (equal (romacs-agent-provider session) "codex"))
            (romacs-agent--set-run-state session 'idle)
            (setf (romacs-agent-caught-up session) t)
            (romacs-agent--settle session)
            (should (equal restarted (list session))))
        (when (process-live-p conn) (delete-process conn))))))

(ert-deftest romacs-agent-before-launch-unstarted-listening-socket-keeps-armed-switch ()
  ;; An unstarted session whose supervisor still listens on its socket is not
  ;; offline, so user send must leave an armed provider switch pending.
  (romacs-agent-before-launch-tests--with
    (let* ((d1 (expand-file-name "c1" root)) (d2 (expand-file-name "c2" root))
           (romacs-agent-providers (list (list "codex" :harness 'codex :config-dir d1)
                                         (list "codex-alt" :harness 'codex :config-dir d2)))
           (session (romacs-agent--create :id (romacs-agent--uuid) :harness 'codex :provider "codex"
                                          :config-dir d1 :cwd root :title "Listening" :state 'unstarted))
           (sock-dir (romacs-test-socket-directory "bliss"))
           (sock (expand-file-name "host.sock" sock-dir))
           srv)
      (unwind-protect
          (progn
            (make-directory d1 t)
            (make-directory d2 t)
            (romacs-agent--manifest session nil)
            (setq srv (make-network-process :name "srv" :family 'local :server t :service sock :noquery t))
            (setf (romacs-agent-host-socket session) sock)
            (romacs-agent-select session "new-model" nil "codex-alt")
            (should (eq (plist-get (romacs-agent-pending-selection session) :state) 'armed))
            (romacs-agent-send session "msg" nil nil nil nil t)
            (should (eq (plist-get (romacs-agent-pending-selection session) :state) 'armed))
            (should (equal (romacs-agent-provider session) "codex")))
        (when (process-live-p srv) (delete-process srv))
        (delete-directory sock-dir t)))))

(provide 'romacs-agent-launch-owner-tests)
;;; romacs-agent-launch-owner-tests.el ends here
