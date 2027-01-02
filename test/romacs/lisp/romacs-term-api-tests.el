;;; romacs-term-api-tests.el --- Direct unit tests for `romacs-term-input' and `romacs-term-snapshot' -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Direct tests of the public terminal input and snapshot engines in
;; `lisp/terminal/romacs-term-input.el' and `lisp/terminal/romacs-term-snapshot.el'
;; without going through MCP wrappers.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-term-input)
(require 'romacs-term-snapshot)

(defun romacs-term-api-tests--make-buf (name session &optional text)
  "Create a fake terminal buffer NAME owning SESSION with optional TEXT."
  (let ((buf (generate-new-buffer name)))
    (with-current-buffer buf
      (romacs-term-mode)
      (setq-local romacs-term-session session)
      (when text
        (let ((inhibit-read-only t))
          (insert text))))
    buf))

(defun romacs-term-api-tests--kill (buf)
  "Kill fake terminal buffer BUF quietly."
  (when (buffer-live-p buf)
    (let ((romacs-term--closing t))
      (with-current-buffer buf
        (setq-local kill-buffer-query-functions nil)
        (setq-local romacs-term-session nil))
      (kill-buffer buf))))

(ert-deftest romacs-term-input-encode-keys-aliases-and-validation ()
  "`romacs-term-encode-keys' accepts aliases/lists/vectors and rejects bad keys."
  (should (equal (romacs-term-encode-keys ["ctrl+c" "esc" "enter"] nil 0)
                 '("\C-c" "\e" "\r")))
  (should (equal (romacs-term-encode-keys '("alt+x" "tab") nil 0)
                 '("\ex" "\t")))
  (dolist (bad (list [] nil [""] ["ctrl+"] ["super+a"] ["not-a-key"] '("RET" . "ESC")))
    (should-error (romacs-term-encode-keys bad nil 0) :type 'user-error)))

(ert-deftest romacs-term-input-encode-text-bracketed-and-plain ()
  "`romacs-term-encode-text' strips escape/ETX inside bracketed paste and normalizes newlines."
  (should (equal (romacs-term-encode-text "plain" nil t) "plain"))
  (should (equal (romacs-term-encode-text "a\nb" nil t) "\e[200~a\nb\e[201~"))
  (should (equal (romacs-term-encode-text "hi\e[201~bad\C-c" t t) "\e[200~hi[201~bad\e[201~"))
  (should (equal (romacs-term-encode-text "a\r\nb\nc" t nil) "a\rb\rc")))

(ert-deftest romacs-term-input-send-keys-and-text-atomic ()
  "`romacs-term-send-keys' validates all keys before writing; `romacs-term-send-text' honors paste."
  (let ((buf (romacs-term-api-tests--make-buf "*term-api-input*" 901))
        (sent nil)
        (running t))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs--term-running-p) (lambda (_) running))
                  ((symbol-function 'romacs--term-state)
                   (lambda (_) (list :running running :bracketed-paste t
                                     :application-cursor nil :kitty-flags 0)))
                  ((symbol-function 'romacs--term-send) (lambda (_ bytes) (push bytes sent))))
          (should-error (romacs-term-send-keys buf ["RET" "bad-key-name"]) :type 'user-error)
          (should-not sent)
          (should (= 2 (romacs-term-send-keys buf '("ctrl+c" "RET"))))
          (should (equal (nreverse sent) '("\C-c" "\r")))
          (setq sent nil)
          (let ((res (romacs-term-send-text buf "l1\nl2")))
            (should (eq t (plist-get res :sent)))
            (should (eq t (plist-get res :bracketed-paste)))
            (should (equal sent '("\e[200~l1\nl2\e[201~"))))
          (setq running nil sent nil)
          (should-error (romacs-term-send-text buf "hi") :type 'user-error)
          (should-not sent))
      (romacs-term-api-tests--kill buf))))

(ert-deftest romacs-term-snapshot-unwrap-redact-and-read ()
  "`romacs-term-snapshot-read' unwraps soft breaks, redacts concealed spans, and reads OSC 133."
  (let ((buf (romacs-term-api-tests--make-buf "*term-api-snap*" 902)))
    (unwind-protect
        (progn
          (with-current-buffer buf
            (let ((inhibit-read-only t))
              (insert "a" (propertize "\n" 'romacs-term-soft-wrap t) "b\n"
                      "pw: secret\n"
                      (propertize "tok" 'romacs-term-hidden t) "!\n")))
          (let* ((screen-start (with-current-buffer buf
                                 (goto-char (point-min))
                                 (search-forward "pw:")
                                 (line-beginning-position)))
                 (secret-start (+ screen-start 4))
                 (secret-end (+ secret-start 6))
                 (marks (list (list 1 1 screen-start (with-current-buffer buf (point-max)) 0))))
            (cl-letf (((symbol-function 'romacs--term-running-p) #'always)
                      ((symbol-function 'romacs--term-state)
                       (lambda (_) (list :running t :screen-start screen-start
                                         :hidden-ranges (list (cons secret-start secret-end)))))
                      ((symbol-function 'romacs--term-marks) (lambda (_) marks)))
              (should (eq buf (romacs-term-buffer-by-session 902)))
              (should (equal (romacs-term-latest-mark buf) (car marks)))
              (let ((vis (romacs-term-snapshot-read buf "visible" 80)))
                (should (equal (plist-get vis :text) "pw:       \n   !\n")))
              (let ((unw (romacs-term-snapshot-read buf "recent-unwrapped" 10)))
                (should (string-prefix-p "ab\n" (plist-get unw :text))))
              (let ((out (romacs-term-snapshot-read buf "last-output" 80)))
                (should (equal (plist-get out :text) "pw: secret\ntok!\n"))
                (should-not (plist-get out :note)))
              (should-error (romacs-term-snapshot-read buf "bogus" 80) :type 'user-error))))
      (romacs-term-api-tests--kill buf))))

(ert-deftest romacs-term-snapshot-prompt-check-and-watch-hooks ()
  "`romacs-term-check-empty-prompt' validates idle prompts; watch helpers install and clean hooks."
  (let ((buf (romacs-term-api-tests--make-buf "*term-api-watch*" 903 "$ "))
        (romacs-term-output-hook nil)
        (romacs-term-close-hook nil)
        (out-fn (lambda () nil))
        (close-fn (lambda () nil))
        (kill-fn (lambda () nil)))
    (unwind-protect
        (progn
          (let ((err (should-error
                      (romacs-term-check-empty-prompt buf '(1 3 nil nil nil) '(:shell-foreground nil))
                      :type 'user-error)))
            (should-not (string-match-p "require_prompt" (error-message-string err))))
          (let ((err (should-error
                      (romacs-term-check-empty-prompt buf '(1 3 nil nil nil) '(:shell-foreground nil) nil " (custom hint)")
                      :type 'user-error)))
            (should (string-match-p "custom hint" (error-message-string err))))
          (should-error
           (romacs-term-check-empty-prompt buf '(1 3 5 nil nil) '(:shell-foreground t))
           :type 'user-error)
          (romacs-term-check-empty-prompt buf '(1 3 nil nil nil) '(:shell-foreground t) 1000)
          (let ((handlers (list :output out-fn :close close-fn :kill kill-fn)))
            (romacs-term-watch-add-hooks handlers buf)
            (should (memq out-fn romacs-term-output-hook))
            (should (memq close-fn romacs-term-close-hook))
            (should (memq kill-fn (buffer-local-value 'kill-buffer-hook buf)))
            (romacs-term-watch-remove-buffer-hook buf kill-fn)
            (romacs-term-watch-remove-hooks handlers)
            (should-not (memq out-fn romacs-term-output-hook))
            (should-not (memq close-fn romacs-term-close-hook))
            (should-not (memq kill-fn (buffer-local-value 'kill-buffer-hook buf)))))
      (romacs-term-api-tests--kill buf))))

(provide 'romacs-term-api-tests)
;;; romacs-term-api-tests.el ends here
