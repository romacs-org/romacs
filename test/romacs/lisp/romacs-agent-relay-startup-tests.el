;;; romacs-agent-relay-startup-tests.el --- Routes claimed while the endpoint starts -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;; Starting the endpoint parks on I/O, so other turns run before it
;; returns (simulated here): what they claim waits until it listens.

(require 'server)
(require 'romacs-agent-relay-tests)

(defun romacs-agent-relay-startup-tests--mid-start (turn &optional start)
  "Call START (default: start the endpoint), running TURN as another turn
would while starting parks after binding, before it publishes."
  (let ((identity (symbol-function 'romacs-mcp--socket-id)) (parked nil))
    (cl-letf (((symbol-function 'romacs-mcp--socket-id)
               (lambda (socket)
                 (unless parked (setq parked t) (funcall turn))
                 (funcall identity socket))))
      (funcall (or start #'romacs-agent--endpoint)))))

(defun romacs-agent-relay-startup-tests--endpoint-processes ()
  "Live processes listening at this editor's own socket."
  (seq-filter (lambda (process)
                (and (eq (process-type process) 'network)
                     (equal (process-contact process :service) (romacs-agent--own-socket))))
              (process-list)))

(ert-deftest romacs-agent-relay-startup-before-binding ()
  "A turn leading a route while another starts the endpoint leads it there."
  (romacs-agent-relay-tests--with-runtime
   (lambda (_root)
     (let ((session (romacs-agent-relay-tests--session "racing"))
           (park (symbol-function 'server-ensure-safe-dir))
           (other-turn t))
       (cl-letf (((symbol-function 'server-ensure-safe-dir)
                  (lambda (directory)
                    (when other-turn
                      (setq other-turn nil)
                      (romacs-agent-relay-attached "racing"))
                    (funcall park directory))))
         (should (equal (romacs-agent--endpoint) (romacs-agent--own-socket))))
       (should (equal (file-symlink-p (romacs-agent--route session)) romacs-mcp--socket))
       (should (romacs-agent--listening-p (romacs-agent--route session)))))))

(ert-deftest romacs-agent-relay-startup-failure-publishes-no-route ()
  "A start failing after binding leaves the earlier route and nothing behind."
  (romacs-agent-relay-tests--with-runtime
   (lambda (root)
     (let* ((session (romacs-agent-relay-tests--session "failing"))
            (route (romacs-agent--route session))
            (previous (expand-file-name "previous.sock" root)))
       (romacs-agent--private-directory (file-name-directory route))
       (make-symbolic-link previous route)
       (should-error (romacs-agent-relay-startup-tests--mid-start
                      (lambda () (romacs-agent-relay-attached "failing") (error "Start failed"))))
       (should (equal (file-symlink-p route) previous))
       (should-not (or romacs-mcp--listener romacs-mcp--socket romacs-mcp--starting
                       romacs-agent--pending-routes))
       (should-not (file-exists-p (romacs-agent--own-socket)))
       (should-not (romacs-agent-relay-startup-tests--endpoint-processes))
       (romacs-agent-relay-attached "failing")
       (should (equal (file-symlink-p route) (romacs-agent--own-socket)))
       (should (romacs-agent--listening-p route))))))

(ert-deftest romacs-agent-relay-startup-skips-sessions-gone-while-waiting ()
  "A session detached or unloaded while the endpoint starts is not routed."
  (romacs-agent-relay-tests--with-runtime
   (lambda (_root)
     (let ((detached (romacs-agent-relay-tests--session "detached"))
           (unloaded (romacs-agent-relay-tests--session "unloaded"))
           (kept (romacs-agent-relay-tests--session "kept")))
       (romacs-agent-relay-startup-tests--mid-start
        (lambda ()
          (mapc #'romacs-agent-relay-attached '("detached" "unloaded" "kept"))
          (romacs-agent-relay-detached "detached")
          (remhash "unloaded" romacs-agent--sessions)))
       (should-not (file-symlink-p (romacs-agent--route detached)))
       (should-not (file-symlink-p (romacs-agent--route unloaded)))
       (should (equal (file-symlink-p (romacs-agent--route kept)) (romacs-agent--own-socket)))
       (should-not romacs-agent--pending-routes)))))

(ert-deftest romacs-agent-relay-startup-detach-while-leading-waiting-routes ()
  "A session detached while an earlier waiting one is led is not led here:
its route keeps leading to the editor that attached it since."
  (romacs-agent-relay-tests--with-runtime
   (lambda (root)
     (let* ((first (romacs-agent-relay-tests--session "first"))
            (second (romacs-agent-relay-tests--session "second"))
            (successor (expand-file-name "successor.sock" root))
            (legacy (symbol-function 'romacs-agent--legacy-relays)))
       (romacs-agent--private-directory (file-name-directory (romacs-agent--route second)))
       (make-symbolic-link successor (romacs-agent--route second))
       (cl-letf (((symbol-function 'romacs-agent--legacy-relays)
                  (lambda (session)
                    ;; Leading FIRST parks on I/O; SECOND detaches meanwhile.
                    (when (eq session first) (romacs-agent-relay-detached "second"))
                    (funcall legacy session))))
         (romacs-agent-relay-startup-tests--mid-start
          (lambda () (mapc #'romacs-agent-relay-attached '("first" "second")))))
       (should (equal (file-symlink-p (romacs-agent--route first)) (romacs-agent--own-socket)))
       (should (equal (file-symlink-p (romacs-agent--route second)) successor))
       (should-not romacs-agent--pending-routes)))))

(ert-deftest romacs-agent-relay-startup-next-start-takes-the-rest ()
  "A stop and replacement during draining leaves the remaining routes and
the inspection listener to the replacement, never reclaiming them."
  (romacs-agent-relay-tests--with-runtime
   (lambda (root)
     (let ((first (romacs-agent-relay-tests--session "first"))
           (second (romacs-agent-relay-tests--session "second"))
           (replacement (expand-file-name "named/server.sock" root))
           (prepare (symbol-function 'romacs-agent--private-directory))
           (replaced nil))
       (cl-letf (((symbol-function 'romacs-agent--private-directory)
                  (lambda (directory)
                    (prog1 (funcall prepare directory)
                      (when (and (not replaced)
                                 (equal directory (file-name-directory (romacs-agent--route first))))
                        (setq replaced t)
                        (romacs-mcp-stop)
                        (romacs-mcp-start replacement)
                        (romacs-agent-relay-attached "first"))))))
         (romacs-agent-relay-startup-tests--mid-start
          (lambda () (mapc #'romacs-agent-relay-attached '("first" "second")))))
       (should (equal romacs-mcp--socket replacement))
       (dolist (session (list first second))
         (should (equal (file-symlink-p (romacs-agent--route session)) replacement)))
       (should-not romacs-agent--pending-routes)
       (when (fboundp 'romacs--inspect-listen)
         (let ((old-inspect (expand-file-name "inspect.sock" (file-name-directory (romacs-agent--own-socket))))
               (new-inspect (expand-file-name "inspect.sock" (file-name-directory replacement))))
           (should-not (file-exists-p old-inspect))
           (should (file-exists-p new-inspect))))))))

(ert-deftest romacs-agent-relay-startup-detach-before-publish ()
  "A route detached during link preparation must not be published."
  (romacs-agent-relay-tests--with-runtime
   (lambda (_root)
     (let ((session (romacs-agent-relay-tests--session "first"))
           (link (symbol-function 'make-symbolic-link)))
       (romacs-agent--endpoint)
       (cl-letf (((symbol-function 'make-symbolic-link)
                  (lambda (&rest args)
                    (prog1 (apply link args)
                      (romacs-agent-relay-detached "first")))))
         (romacs-agent-relay-attached "first"))
       (should-not (file-symlink-p (romacs-agent--route session)))))))

(ert-deftest romacs-agent-relay-startup-stop-stops-draining ()
  "A plain stop while draining stops the loop without restarting MCP."
  (romacs-agent-relay-tests--with-runtime
   (lambda (_root)
     (let ((outer (romacs-agent-relay-tests--session "outer"))
           (first (romacs-agent-relay-tests--session "first"))
           (second (romacs-agent-relay-tests--session "second"))
           (legacy (symbol-function 'romacs-agent--legacy-relays))
           (stopped nil))
       (cl-letf (((symbol-function 'romacs-agent--legacy-relays)
                  (lambda (session)
                    (when (and (eq session first) (not stopped))
                      (setq stopped t)
                      (romacs-mcp-stop))
                    (funcall legacy session))))
         (romacs-agent-relay-startup-tests--mid-start
          (lambda () (mapc #'romacs-agent-relay-attached '("first" "second")))
          (lambda () (romacs-agent-relay-attached "outer"))))
       (should-not (file-symlink-p (romacs-agent--route outer)))
       (should-not romacs-mcp--socket)
       (should-not (file-symlink-p (romacs-agent--route second)))
       (should (equal romacs-agent--pending-routes '("second")))))))

(ert-deftest romacs-agent-relay-startup-any-start-leads-waiting-claims ()
  "A session claimed while any start runs (here a named server's, called
directly) is led there as soon as it listens."
  (romacs-agent-relay-tests--with-runtime
   (lambda (root)
     (let ((route (romacs-agent--route (romacs-agent-relay-tests--session "claimed")))
           (named (expand-file-name "named/server.sock" root)))
       (romacs-agent-relay-startup-tests--mid-start
        (lambda () (romacs-agent-relay-claimed "claimed") (should-not (file-symlink-p route)))
        (lambda () (romacs-mcp-start named)))
       (should (equal (file-symlink-p route) named))
       (should (romacs-agent--listening-p route))))))

(defun romacs-agent-relay-startup-tests--route-racing (session)
  "Claim SESSION while the endpoint starts; nothing leads here before it listens."
  (let ((nodes (lambda () (directory-files-recursively (getenv "XDG_RUNTIME_DIR") "" t))))
    (romacs-agent-relay-startup-tests--mid-start
     (lambda ()
       (let ((before (funcall nodes)))
         (romacs-agent-relay-attached (romacs-agent-id session))
         (should (equal before (funcall nodes))))))
    (should (equal (file-symlink-p (romacs-agent--route session)) (romacs-agent--own-socket)))))

(ert-deftest romacs-agent-relay-startup-legacy-paths-lead-here ()
  "A claim made while another turn starts the endpoint leads every legacy
path a dead editor left here once it listens, and keeps a live one."
  (dolist (kind '(absent stale live))
    (romacs-agent-relay-tests--legacy kind #'romacs-agent-relay-startup-tests--route-racing)))

(provide 'romacs-agent-relay-startup-tests)
;;; romacs-agent-relay-startup-tests.el ends here
