;;; comint-prompt-highlight-tests.el --- The highlight of an unfinished line -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Output that lengthens an unfinished line lengthens the prompt, and
;; what is highlighted already is left alone.  These change the
;; highlighted part between two pieces of output.

;;; Code:

(require 'ert)
(require 'shell)

(defmacro comint-prompt-highlight-tests--with-shell (process &rest body)
  "Run BODY in a `shell-mode' buffer whose output comes from PROCESS."
  (declare (indent 1))
  `(with-temp-buffer
     (let ((,process (make-pipe-process :name "prompt" :noquery t
                                        :buffer (current-buffer))))
       (unwind-protect
           (progn (shell-mode)
                  (set-marker (process-mark ,process) (point-max))
                  ,@body)
         (delete-process ,process)))))

(defun comint-prompt-highlight-tests--highlighted ()
  "The text that has the prompt's face."
  (mapconcat (lambda (pos)
               (if (memq 'comint-highlight-prompt
                         (ensure-list (get-text-property pos 'font-lock-face)))
                   (string (char-after pos))
                 ""))
             (number-sequence (point-min) (1- (point-max)))))

(ert-deftest comint-prompt-highlight-survives-colours-of-a-split-escape ()
  "Colouring from the escape character on covers text of the piece before."
  (comint-prompt-highlight-tests--with-shell process
    (comint-output-filter process "\e[32muser\e")
    (comint-output-filter process "x$ ")
    (should (equal (comint-prompt-highlight-tests--highlighted)
                   (buffer-string)))))

(ert-deftest comint-prompt-highlight-covers-what-a-filter-rewrites ()
  (comint-prompt-highlight-tests--with-shell process
    (comint-output-filter process "old")
    (add-hook 'comint-output-filter-functions
              (lambda (_)
                (save-excursion
                  (goto-char (point-min))
                  (when (search-forward "old" nil t)
                    (replace-match "new"))))
              t t)
    (comint-output-filter process "> ")
    (should (equal (comint-prompt-highlight-tests--highlighted) "new> "))))

(ert-deftest comint-prompt-highlight-leaves-what-is-past-the-process-mark ()
  (comint-prompt-highlight-tests--with-shell process
    (comint-output-filter process "abcdef")
    (add-hook 'comint-output-filter-functions
              (lambda (_) (set-marker (process-mark process) 3))
              t t)
    (comint-output-filter process "gh")
    (should (equal (comint-prompt-highlight-tests--highlighted) "ab"))))

(provide 'comint-prompt-highlight-tests)
;;; comint-prompt-highlight-tests.el ends here
