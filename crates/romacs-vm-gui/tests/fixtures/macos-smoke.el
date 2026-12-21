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
        (insert "Saved on macOS\n")
        (call-interactively (key-binding [?\s-s]))
        (when (buffer-modified-p) (error "Save left the buffer modified"))
        (call-interactively (key-binding [?\s-q])))
    (error
     (message "macOS smoke failed: %S" failure)
     (kill-emacs 1))))

(run-at-time 0 nil #'macos-smoke-run)
