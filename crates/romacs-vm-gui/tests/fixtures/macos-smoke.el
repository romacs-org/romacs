;;; macos-smoke.el --- Exercise Mac bindings in the live editor -*- lexical-binding: t; -*-

;; The driver releases the editor only after its first focused frame.
;; Resolve the bindings in the visited buffer without posting OS events.
(defun macos-smoke-run ()
  (condition-case failure
      (if (not (file-exists-p (expand-file-name "~/painted")))
          (run-at-time 0.1 nil #'macos-smoke-run)
        (unless (equal buffer-file-name (expand-file-name "~/probe.txt"))
          (error "Unexpected probe buffer %S" (current-buffer)))
        (unless (and (eq (key-binding [?\s-s]) 'save-buffer)
                     (eq (key-binding [?\s-q]) 'save-buffers-kill-emacs))
          (error "Unexpected Command-S or Command-Q binding"))
        (unless (getenv "ROMACS_WORLD")
          (unless (and (eq isolate-boot 'world) isolate-world
                       (isolate-await
                        (isolate-spawn '(lambda () (eq isolate-boot 'world))) 60))
            (error "Worker did not restore the editor's world")))
        (if (getenv "ROMACS_WORLD")
            (macos-smoke-save)
          (run-at-time 0 nil #'macos-smoke-capture)))
    (error
     (message "macOS smoke failed: %S" failure)
     (kill-emacs 1))))

(defvar macos-smoke-value 'captured)

(defun macos-smoke-capture ()
  ;; The world worker's frozen values remain rooted until its caller returns.
  ;; A live image requires that no frozen regions are attached.
  (garbage-collect)
  (setq romacs-live-image-idle-delay 1)
  (provide 'macos-smoke-captured)
  (run-at-time 6 nil #'macos-smoke-worker))

(defun macos-smoke-worker ()
  "Verify that a fresh worker sees the private image, including our value."
  (condition-case failure
      (if (not (romacs--live-image-for '(macos-smoke-captured)))
          (run-at-time 6 nil #'macos-smoke-worker)
        (let ((last (romacs--live-image-last)))
          (unless (and (plist-get last :private) (null (plist-get last :file)))
            (error "Expected a private in-memory image, got %S" last)))
        (setq macos-smoke-value 'changed)
        (unless (eq 'captured
                    (isolate-await
                     (isolate-spawn '(lambda () (symbol-value 'macos-smoke-value))
                                    :fresh t)
                     30))
          (error "Worker missed the captured session value"))
        (macos-smoke-save))
    (error
     (message "macOS worker smoke failed: %S" failure)
     (kill-emacs 1))))

(defun macos-smoke-save ()
  (insert "Saved on macOS\n")
  (call-interactively (key-binding [?\s-s]))
  (when (buffer-modified-p) (error "Save left the buffer modified"))
  (call-interactively (key-binding [?\s-q])))

(run-at-time 0 nil #'macos-smoke-run)
