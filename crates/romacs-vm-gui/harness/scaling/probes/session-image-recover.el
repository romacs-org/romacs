;;; session-image-recover.el --- scaling probe  -*- lexical-binding: t -*-

;; The checkpoint of a gone session of N unsaved buffers recovered: each
;; text is looked for here first, among the few buffers with its id.
(scaling-probe session-image-recover :n 200
  :setup (progn
           (scaling--session n)
           (require 'romacs-checkpoint)
           (cl-letf (((symbol-function 'romacs-checkpoint--meta)
                      (lambda () (list :version 1 :pid 99999999 :host (system-name) :boot-id (romacs-checkpoint--boot-id)))))
             (romacs-checkpoint-now))
           (rename-file romacs-checkpoint--file (expand-file-name "checkpoint-99999999-1.image" (romacs-checkpoint--directory)))
           (setq romacs-checkpoint--file nil romacs-checkpoint--last-signature nil romacs-checkpoint--last-ids nil)
           (dolist (name (scaling--names "scaling-session" n))
             (with-current-buffer name (set-buffer-modified-p nil) (kill-buffer))))
  :body (let ((result (car (romacs-checkpoint-recover))))
          (unless (and (plist-get result :ok) (= (length (plist-get result :records)) n))
            (error "Not recovered: %S" (plist-get result :error)))))
