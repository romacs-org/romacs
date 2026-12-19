;;; romacs-media-client-tests.el --- Media helper lifecycle  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Code:

(require 'ert)
(require 'romacs-media-client)

(ert-deftest romacs-media-client-reopen ()
  "A replaced player cannot update its buffer or stop its successor."
  (let (services updates failures)
    (cl-letf (((symbol-function 'romacs-service-connect) (lambda (svc) (push svc services))))
      (with-temp-buffer
        (let ((owner (current-buffer))
              (params (romacs-service-core-parse-line "{\"time\":4,\"pause\":false}")))
          (dolist (source '("a.mp4" "b.mp4"))
            (romacs-media-client-open source #'ignore
                                      (lambda (status) (push (cons (current-buffer) status) updates))
                                      (lambda (reason) (push reason failures))))
          (with-temp-buffer
            (dolist (service services)
              (let ((event (romacs-service-spec-on-event (romacs-service-spec service))))
                (funcall event service "status" params)
                (when (eq service (cadr services))
                  (funcall event service "error" (romacs-service-object "message" "old"))))))
          (should (equal updates (list (list owner '(time . 4) '(pause)))))
          (should-not failures)
          (should romacs-media-client--current)
          (fundamental-mode)
          (should-not romacs-media-client--current)))
      (dolist (service services)
        (should-not (romacs-service-get (romacs-service-spec-name (romacs-service-spec service))))))))

(ert-deftest romacs-media-client-stream-lifetime ()
  "Bind before load, preserve argument boundaries and handle stream loss."
  (let (service calls errors)
    (cl-letf (((symbol-function 'romacs-service-connect) (lambda (svc) (setq service svc)))
              ((symbol-function 'romacs-surface-connect-stream) (lambda (_path) 17))
              ((symbol-function 'romacs-surface-bind)
               (lambda (stream id) (push (list stream id) calls) 23))
              ((symbol-function 'romacs-service-request)
               (lambda (_name method params &rest _)
                 (push (list method (gethash "args" params)) calls)))
              ((symbol-function 'romacs-surface-detach-stream) (lambda (id) (push id calls)))
              ((symbol-function 'romacs-surface-destroy) (lambda (id) (push id calls))))
      (with-temp-buffer
        (romacs-media-client-open "a b.mp4" (lambda (id) (push id calls)) #'ignore
                                  (lambda (reason) (push reason errors)))
        (funcall (romacs-service-spec-on-state (romacs-service-spec service)) service 'handshaking 'ready)
        (romacs-media-client-command "cycle" "pause")
        (should (equal (reverse calls) '((17 1) ("command" ["loadfile" "a b.mp4"])
                                         23 ("command" ["cycle" "pause"]))))
        (run-hook-with-args 'romacs-surface-stream-ended-functions 18 'error)
        (should-not errors)
        (run-hook-with-args 'romacs-surface-stream-ended-functions 17 'closed)
        (should (= (length errors) 1))
        (should-not romacs-media-client--current)
        (should (equal (seq-take calls 2) '(23 17)))))))

(ert-deftest romacs-media-client-kill-during-startup ()
  "Killing a buffer while starting leaves no service for a late hello."
  (let ((owner (generate-new-buffer "Media test")) service)
    (cl-letf (((symbol-function 'romacs-service-connect) (lambda (svc) (setq service svc))))
      (unwind-protect
          (with-current-buffer owner
            (romacs-media-client-open "a.mp4" #'ignore #'ignore #'ignore))
        (kill-buffer owner))
      (should-not (romacs-service-get (romacs-service-spec-name (romacs-service-spec service))))
      (funcall (romacs-service-spec-on-state (romacs-service-spec service)) service 'handshaking 'ready)
      (should-not (buffer-live-p owner)))))

(ert-deftest romacs-media-client-control-rejection ()
  "A seek rejected while loading must not stop playback."
  (cl-letf (((symbol-function 'romacs-service-connect) #'ignore)
            ((symbol-function 'romacs-service-request)
             (lambda (_name _method _params _ok fail)
               (funcall fail (romacs-service-object "message" "Cannot seek")))))
    (with-temp-buffer
      (romacs-media-client-open "test.mp4" #'ignore #'ignore #'ert-fail)
      (romacs-media-client-command "seek" "5" "relative")
      (should romacs-media-client--current))))

(provide 'romacs-media-client-tests)
;;; romacs-media-client-tests.el ends here
