;;; eglot-diagnostics-tests.el --- Eglot pushed diagnostics tests -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'eglot)
(require 'flymake)
(require 'project)

(defun eglot-diagnostics-tests--make-diag (message)
  (list :range (list :start (list :line 0 :character 0)
                     :end (list :line 0 :character 1))
        :severity 1
        :message message))

(defun eglot-diagnostics-tests--call-with-env (fn)
  (with-temp-buffer
    (let* ((dir (file-name-as-directory
                 (file-truename (make-temp-file "eglot-diag-test-" t))))
           (default-directory dir)
           (proc (make-pipe-process :name "eglot-diag-test"))
           (server (make-instance 'eglot-lsp-server :name "eglot-diag-test" :process proc))
           (project (cons 'transient dir))
           (flymake-list-only-diagnostics nil)
           (flymake-no-changes-timeout 0.5)
           (buffers nil))
      (unwind-protect
          (funcall fn dir server project
                   (lambda (file)
                     (let ((buf (generate-new-buffer (file-name-nondirectory file))))
                       (push buf buffers)
                       (with-current-buffer buf
                         (setq default-directory dir
                               buffer-file-name file
                               eglot--docver 0))
                       (setf (eglot--managed-buffers server) buffers)
                       buf)))
        (dolist (buf buffers)
          (when (buffer-live-p buf)
            (kill-buffer buf)))
        (when (process-live-p proc)
          (set-process-sentinel proc #'ignore)
          (delete-process proc))
        (dolist (aux (list (jsonrpc-stderr-buffer server)
                           (jsonrpc--events-buffer server)))
          (when (buffer-live-p aux)
            (kill-buffer aux)))
        (delete-directory dir t)))))

(ert-deftest eglot-publish-diagnostics-drops-stale-list-only-entry ()
  "Fresh `textDocument/publishDiagnostics' drops pre-visit list-only diagnostics."
  (eglot-diagnostics-tests--call-with-env
   (lambda (dir server project visit-file)
     (let* ((foo (expand-file-name "foo.rs" dir))
            (bar (expand-file-name "bar.rs" dir))
            (foo-uri (eglot-path-to-uri foo))
            (bar-uri (eglot-path-to-uri bar))
            (seen-project-diags-during-report :unset))
       (eglot-handle-notification
        server 'textDocument/publishDiagnostics
        :uri foo-uri :diagnostics (vector (eglot-diagnostics-tests--make-diag "stale foo")))
       (eglot-handle-notification
        server 'textDocument/publishDiagnostics
        :uri bar-uri :diagnostics (vector (eglot-diagnostics-tests--make-diag "unvisited bar")))
       (should (assoc foo flymake-list-only-diagnostics))
       (should (assoc bar flymake-list-only-diagnostics))
       (should (= (length (flymake--project-diagnostics project)) 2))
       (let ((buf (funcall visit-file foo)))
         (with-current-buffer buf
           (setq eglot--flymake-report-fn
                 (lambda (&rest _)
                   (setq seen-project-diags-during-report
                         (flymake--project-diagnostics project)))))
         (eglot-handle-notification
          server 'textDocument/publishDiagnostics
          :uri foo-uri :diagnostics []))
       (should-not (assoc foo flymake-list-only-diagnostics))
       (should (assoc bar flymake-list-only-diagnostics))
       (should (= (length seen-project-diags-during-report) 1))
       (should (equal (flymake-diagnostic-buffer (car seen-project-diags-during-report)) bar))
       (should (= (length (flymake--project-diagnostics project)) 1))
       (should (equal (flymake-diagnostic-buffer (car (flymake--project-diagnostics project)))
                      bar))))))

(ert-deftest eglot-publish-diagnostics-keeps-list-only-entry-on-stale-version ()
  "Stale-version pushes do not drop `flymake-list-only-diagnostics' until current version arrives."
  (eglot-diagnostics-tests--call-with-env
   (lambda (dir server _project visit-file)
     (let* ((foo (expand-file-name "foo.rs" dir))
            (foo-uri (eglot-path-to-uri foo)))
       (eglot-handle-notification
        server 'textDocument/publishDiagnostics
        :uri foo-uri :diagnostics (vector (eglot-diagnostics-tests--make-diag "stale foo")))
       (let ((buf (funcall visit-file foo)))
         (with-current-buffer buf
           (setq eglot--docver 2
                 eglot--flymake-report-fn (lambda (&rest _))))
         (eglot-handle-notification
          server 'textDocument/publishDiagnostics
          :uri foo-uri :version 1 :diagnostics [])
         (should (assoc foo flymake-list-only-diagnostics))
         (eglot-handle-notification
          server 'textDocument/publishDiagnostics
          :uri foo-uri :version 2 :diagnostics [])
         (should-not (assoc foo flymake-list-only-diagnostics)))))))

(ert-deftest eglot-stream-diagnostics-drops-stale-list-only-entry ()
  "Fresh `$/streamDiagnostics' pushes drop pre-visit list-only diagnostics."
  (eglot-diagnostics-tests--call-with-env
   (lambda (dir server project visit-file)
     (let* ((foo (expand-file-name "foo.rs" dir))
            (foo-uri (eglot-path-to-uri foo)))
       (eglot-handle-notification
        server 'textDocument/publishDiagnostics
        :uri foo-uri :diagnostics (vector (eglot-diagnostics-tests--make-diag "stale foo")))
       (should (assoc foo flymake-list-only-diagnostics))
       (let ((buf (funcall visit-file foo)))
         (with-current-buffer buf
           (setq eglot--flymake-report-fn (lambda (&rest _))))
         (eglot-handle-notification
          server '$/streamDiagnostics
          :uri foo-uri :diagnostics [] :token "tok" :kind "full"))
       (should-not (assoc foo flymake-list-only-diagnostics))
       (should (null (flymake--project-diagnostics project)))))))

(ert-deftest eglot-publish-diagnostics-handles-symlink-temp-dir ()
  "Pushed diagnostics round-trip cleanly under a symlinked temp dir and nil timeout."
  (let* ((base (make-temp-file "eglot-symlink-base-" t))
         (real (expand-file-name "real" base))
         (link (expand-file-name "link" base))
         (reported nil))
    (unwind-protect
        (progn
          (make-directory real)
          (make-symbolic-link real link)
          (let ((temporary-file-directory (file-name-as-directory link))
                (flymake-no-changes-timeout nil))
            (eglot-diagnostics-tests--call-with-env
             (lambda (dir server project visit-file)
               (let* ((foo (expand-file-name "foo.rs" dir))
                      (foo-uri (eglot-path-to-uri foo)))
                 (eglot-handle-notification
                  server 'textDocument/publishDiagnostics
                  :uri foo-uri
                  :diagnostics (vector (eglot-diagnostics-tests--make-diag "stale")))
                 (should (assoc foo flymake-list-only-diagnostics))
                 (let ((buf (funcall visit-file foo)))
                   (with-current-buffer buf
                     (setq eglot--flymake-report-fn
                           (lambda (&rest _) (setq reported t))))
                   (eglot-handle-notification
                    server 'textDocument/publishDiagnostics
                    :uri foo-uri :diagnostics []))
                 (should reported)
                 (should-not (assoc foo flymake-list-only-diagnostics))
                 (should (null (flymake--project-diagnostics project))))))))
      (delete-directory base t))))

(ert-deftest eglot-pulled-and-pushed-diagnostics-are-marked-together ()
  "A server that is asked and also tells: each reply reports both.
Said again the same, both keep their overlays."
  (eglot-diagnostics-tests--call-with-env
   (lambda (dir server _project visit-file)
     (let* ((foo (expand-file-name "foo.rs" dir)) (uri (eglot-path-to-uri foo)) report)
       (with-current-buffer (funcall visit-file foo)
         (insert "fn main() {}\n")
         (let ((flymake-start-on-flymake-mode nil))
           (setq-local flymake-diagnostic-functions (list (lambda (fn &rest _) (setq report fn)))
                       trusted-content :all)
           (flymake-mode 1)
           (flymake-start))
         (setq eglot--flymake-report-fn report
               eglot--pulled-diagnostics (list (vector (eglot-diagnostics-tests--make-diag "pulled")) 0 "1"))
         (cl-flet ((push-one ()
                     (eglot-handle-notification
                      server 'textDocument/publishDiagnostics
                      :uri uri :diagnostics (vector (eglot-diagnostics-tests--make-diag "pushed"))))
                   (marked () (sort (mapcar #'flymake-diagnostic-message (flymake-diagnostics)))))
           (push-one)
           (should (equal '("pulled" "pushed") (marked)))
           (let ((marks (overlays-in 1 (point-max))))
             (push-one)
             (should (equal '("pulled" "pushed") (marked)))
             (should (equal marks (overlays-in 1 (point-max))))
             ;; Outdated ones no longer count, until the server says otherwise.
             (setq eglot--docver 1)
             (eglot--flymake-report-push+pulled :force t)
             (should (equal '("pulled") (marked))))))))))

(provide 'eglot-diagnostics-tests)
;;; eglot-diagnostics-tests.el ends here
