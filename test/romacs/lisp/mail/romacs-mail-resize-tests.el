;;; romacs-mail-resize-tests.el --- The divider of a draft -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'ert-x)
(require 'cl-lib)
(require 'romacs-mail-send)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-mail-buffer-test-support))

(ert-deftest romacs-mail-divider-is-a-rule-while-the-mode-is-on ()
  "The rule fits any width as it is drawn: nothing runs when a window changes."
  (romacs-mail-test-buffers--excursion
    (with-temp-buffer
      (insert "To: a@example.org\n" mail-header-separator "\nbody\n")
      (let ((at (progn (goto-char (point-min)) (pos-bol 2))))
        (romacs-mail-compose-minor-mode 1)
        (should (equal (get-char-property at 'display) (get-text-property 0 'display (romacs-ui-rule))))
        (should (equal (get-char-property at 'face) (get-text-property 0 'face (romacs-ui-rule))))
        (should-not (local-variable-p 'window-size-change-functions))
        (romacs-mail-compose-minor-mode -1)
        (should-not (overlays-in (point-min) (point-max)))
        ;; A new major mode ends the minor one too.
        (romacs-mail-compose-minor-mode 1)
        (text-mode)
        (should-not (overlays-in (point-min) (point-max)))))))

(ert-deftest romacs-mail-divider-is-never-in-the-mail-sent ()
  "The file handed to the daemon has the words typed and no rule."
  (romacs-mail-test-buffers--excursion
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
          (romacs-mail-compose "a@example.org" "s")
          (should (equal (overlay-get romacs-mail-send--sep-overlay 'display)
                         (get-text-property 0 'display (romacs-ui-rule))))
          (message-goto-body)
          (insert "typed words\n")
          (message-send)
          (kill-buffer))
        (should (= (length sent) 1))
        (should (string-suffix-p "\n\ntyped words\n" (car sent)))
        (should-not (string-search "─" (car sent)))
        (should-not (string-search mail-header-separator (car sent)))))))

;;; romacs-mail-resize-tests.el ends here
