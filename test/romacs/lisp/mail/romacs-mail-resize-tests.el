;;; romacs-mail-resize-tests.el --- Compose divider resizing -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'ert-x)
(require 'cl-lib)
(require 'romacs-mail-send)

(declare-function romacs--run-window-change-functions "window-change")

(ert-deftest romacs-mail-resize-only-refits-the-displayed-draft ()
  (save-window-excursion
    (with-temp-buffer
      (let ((hidden (current-buffer)))
        (with-temp-buffer
          (dolist (draft (list hidden (current-buffer)))
            (with-current-buffer draft
              (insert mail-header-separator "\n")
              (romacs-mail-compose-minor-mode 1)
              (romacs-mail-send--decorate-separator)
              (overlay-put romacs-mail-send--sep-overlay 'display "short")))
          (set-window-buffer (selected-window) (current-buffer))
          (romacs--run-window-change-functions)
          (should (equal (overlay-get romacs-mail-send--sep-overlay 'display)
                         (get-text-property 0 'display (romacs-ui-rule))))
          (with-current-buffer hidden
            (should (equal (overlay-get romacs-mail-send--sep-overlay 'display) "short"))))))))

(ert-deftest romacs-mail-divider-is-never-in-the-mail-sent ()
  "The file handed to the daemon has the words typed and no rule."
  (ert-with-temp-directory dir
    :suffix "-rmail"
    (let ((process-environment (cons (concat "XDG_RUNTIME_DIR=" dir) process-environment))
          (romacs-mail-accounts '(("Work" :address "me@example.org" :smtp "smtp.example.org:587")))
          (romacs-mail--conn (romacs-mail--conn-make))
          (message-confirm-send nil) (message-kill-buffer-on-exit nil) (inhibit-message t) (sent nil))
      (setf (romacs-mail--conn-hello romacs-mail--conn) (romacs-agent-rpc-object "capabilities" ["send"]))
      (cl-letf (((symbol-function 'romacs-layer-notify) #'ignore)
                ((symbol-function 'romacs-mail-request)
                 (lambda (_method params &rest _)
                   (push (with-temp-buffer (insert-file-contents (gethash "path" params)) (buffer-string)) sent))))
        (save-window-excursion
          (romacs-mail-compose "a@example.org" "s")
          (should (equal (overlay-get romacs-mail-send--sep-overlay 'display)
                         (get-text-property 0 'display (romacs-ui-rule))))
          (message-goto-body)
          (insert "typed words\n")
          (message-send)
          (kill-buffer)))
      (should (= (length sent) 1))
      (should (string-suffix-p "\n\ntyped words\n" (car sent)))
      (should-not (string-search "─" (car sent)))
      (should-not (string-search mail-header-separator (car sent))))))

;;; romacs-mail-resize-tests.el ends here
