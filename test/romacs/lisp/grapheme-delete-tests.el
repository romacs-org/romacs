;;; grapheme-delete-tests.el --- Logical grapheme deletion  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'simple)

(ert-deftest grapheme-delete-mixed-text-and-undo ()
  (dolist (cluster '("ب\u0651\u064e" "ש\u05c1\u05b8" "e\u0301" "👩🏽‍💻" "🇬🇷"))
    (dolist (command '(delete-backward-char delete-forward-char))
      (with-temp-buffer
        (insert "Aא" cluster "3ب")
        (goto-char (if (eq command 'delete-forward-char) 3 (+ 3 (length cluster))))
        (let ((buffer-undo-list nil))
          (call-interactively command)
          (should (equal (buffer-string) "Aא3ب"))
          (should (= (point) 3))
          (primitive-undo 1 buffer-undo-list)
          (should (equal (buffer-string) (concat "Aא" cluster "3ب"))))))))

(ert-deftest grapheme-delete-ligature-letters-are-distinct ()
  (with-temp-buffer
    (insert "لا")
    (call-interactively 'delete-backward-char)
    (should (equal (buffer-string) "ل"))
    (insert "ا")
    (goto-char (point-min))
    (call-interactively 'delete-forward-char)
    (should (equal (buffer-string) "ا"))))

(ert-deftest grapheme-delete-region-precedes-clusters ()
  (dolist (command '(delete-backward-char delete-forward-char))
    (with-temp-buffer
      (insert "Aب\u064eש\u05b8Z")
      (goto-char 3)
      (let ((transient-mark-mode t) (delete-active-region t))
        (push-mark 5 t t)
        (call-interactively command)
        (should (equal (buffer-string) "Aب\u05b8Z"))))))

(ert-deftest grapheme-delete-explicit-character-operations ()
  (with-temp-buffer
    (insert "ب\u0651\u064e")
    (funcall 'delete-backward-char 1)
    (should (equal (buffer-string) "ب\u0651"))
    (backward-char)
    (delete-char 1)
    (should (equal (buffer-string) "ب"))))

(ert-deftest grapheme-delete-forward-lisp-composition ()
  (with-temp-buffer
    (insert "WXYZ")
    (goto-char 1)
    (cl-letf (((symbol-function 'find-composition)
               (lambda (pos) (and (= pos 1) '(1 4 t)))))
      (funcall 'delete-forward-char 1))
    (should (equal (buffer-string) "Z"))))

(ert-deftest grapheme-delete-backspace-remap ()
  (with-temp-buffer
    (emacs-lisp-mode)
    (insert "; ب\u064e")
    (call-interactively (key-binding "\177"))
    (should (equal (buffer-string) "; "))))

(ert-deftest grapheme-delete-backspace-prefix-remap ()
  (dolist (method '(untabify nil hungry all))
    (with-temp-buffer
      (emacs-lisp-mode)
      (let ((backward-delete-char-untabify-method method)
            (kill-ring nil) (kill-ring-yank-pointer nil) (last-command nil)
            (current-prefix-arg 2))
        (insert "; ב\u05bcب\u064e")
        (call-interactively (key-binding "\177"))
        (should (equal (buffer-string) "; "))
        (should (equal (car kill-ring) "ב\u05bcب\u064e"))))))

(ert-deftest grapheme-delete-backspace-hungry-prefix ()
  (dolist (method '(hungry all))
    (with-temp-buffer
      (emacs-lisp-mode)
      (let ((backward-delete-char-untabify-method method)
            (spaces (if (eq method 'all) " \r\n\t" "  \t"))
            (kill-ring nil) (kill-ring-yank-pointer nil) (last-command nil)
            (current-prefix-arg 2))
        (insert "; ב\u05bcب\u064e" spaces)
        (call-interactively (key-binding "\177"))
        (should (equal (buffer-string) "; ב\u05bc"))
        (should (equal (car kill-ring) (concat "ب\u064e" spaces)))))))

(ert-deftest grapheme-delete-untabify-reaches-tab-past-marks ()
  (with-temp-buffer
    (emacs-lisp-mode)
    (let ((backward-delete-char-untabify-method 'untabify)
          (tab-width 4) (kill-ring nil) (kill-ring-yank-pointer nil)
          (last-command nil) (current-prefix-arg 2))
      (insert ";\tب\u064e")
      (call-interactively (key-binding "\177"))
      (should (equal (buffer-string) ";  "))
      (should (equal (car kill-ring) " ب\u064e")))))

(ert-deftest grapheme-delete-prefix-kills-logical-text ()
  (let ((kill-ring nil) (kill-ring-yank-pointer nil) (last-command nil)
        (current-prefix-arg 2))
    (with-temp-buffer
      (insert "Aב\u05bcب\u064eZ")
      (goto-char 2)
      (call-interactively 'delete-forward-char)
      (should (equal (buffer-string) "AZ"))
      (should (equal (car kill-ring) "ב\u05bcب\u064e")))))

(ert-deftest grapheme-delete-respects-accessible-text ()
  (with-temp-buffer
    (insert "ب\u064e\u0651")
    (save-restriction
      (narrow-to-region 2 4)
      (call-interactively 'delete-backward-char)
      (should-error (call-interactively 'delete-backward-char) :type 'beginning-of-buffer)
      (should-error (call-interactively 'delete-forward-char) :type 'end-of-buffer))
    (should (equal (buffer-string) "ب"))))

(ert-deftest grapheme-delete-crosses-scan-chunks ()
  (let ((marks (make-string 5000 #x0651)))
    (with-temp-buffer
      (insert "aب" marks "ש" marks "z")
      (goto-char (+ 3 (length marks)))
      (call-interactively 'delete-backward-char)
      (call-interactively 'delete-forward-char)
      (should (equal (buffer-string) "az")))))

(ert-deftest grapheme-delete-emoji-needs-earlier-context ()
  (dolist (command '(delete-backward-char delete-forward-char))
    (with-temp-buffer
      (insert "א👩" (make-string 1200 #x0301) "\u200d💻ب")
      (goto-char (if (eq command 'delete-forward-char) 2 (1- (point-max))))
      (call-interactively command)
      (should (equal (buffer-string) "\u05d0\u0628")))))

(ert-deftest grapheme-delete-from-inside-cluster ()
  (with-temp-buffer
    (insert "Aب\u064e\u0651Z")
    (goto-char 3)
    (call-interactively 'delete-forward-char)
    (should (equal (buffer-string) "AبZ"))
    (insert "\u064e\u0651")
    (backward-char)
    (call-interactively 'delete-backward-char)
    (should (equal (buffer-string) "A\u0651Z"))))

(ert-deftest grapheme-delete-region-opt-out ()
  (with-temp-buffer
    (insert "Aב\u05bcZ")
    (goto-char 4)
    (let ((transient-mark-mode t) (delete-active-region nil))
      (push-mark 1 t t)
      (call-interactively 'delete-backward-char)
      (should (equal (buffer-string) "AZ")))))

(ert-deftest grapheme-delete-non-unicode-at-chunk-edge ()
  (dolist (code '(#x3fffff #xd800 #x1fffff))
    (dolist (direction '(1 -1))
      (with-temp-buffer
        (let ((padding (make-string 1023 ?x)))
          (insert "ב\u05bc" padding code padding "ب\u064e")
          (goto-char (if (> direction 0) 3 (- (point-max) 2)))
          (should (= (romacs--grapheme-char-count (* direction 1024))
                     (* direction 1024)))
          (should (= (romacs--grapheme-char-count (* direction 2048))
                     (* direction 2049)))
          (goto-char (if (> direction 0) 1026 1027))
          (call-interactively (if (> direction 0) 'delete-forward-char
                                'delete-backward-char))
          (should (equal (buffer-string) (concat "ב\u05bc" padding padding "ب\u064e"))))))))

(ert-deftest grapheme-delete-unibyte-is-bytewise ()
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert "a\r\n")
    (call-interactively 'delete-backward-char)
    (should (equal (buffer-string) "a\r"))))

;;; grapheme-delete-tests.el ends here
