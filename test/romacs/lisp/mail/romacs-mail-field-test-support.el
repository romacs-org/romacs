;;; romacs-mail-field-test-support.el --- Typing searches over indexed mail  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(eval-and-compile
  (when-let* ((file (or (macroexp-file-name) buffer-file-name))
              (load-path (cons (file-name-directory file) load-path)))
    (require 'romacs-mail-daemon-test-support)))
(require 'romacs-mail-search-field)
(require 'romacs-mail-search-typing)

(defvar romacs-mail-search-field-tests--wrong nil "What went wrong under a key of `--type'.")

(defun romacs-mail-search-field-tests--mails (count)
  "COUNT mails, each its own thread, every tenth about boats and the rest lamps."
  (cl-loop for n from 100 below (+ 100 count)
           collect (list (number-to-string n) (format "m%d" n) (format "%s %d" (if (zerop (% n 10)) "Boats" "Lamps") n))))

(defmacro romacs-mail-search-field-tests--with (count &rest body)
  "BODY where Mail has COUNT threads, and a list of all is in the one window."
  (declare (indent 1) (debug t))
  `(let ((romacs-mail-find-live-delay 0) (romacs-mail-query-history nil) (enable-recursive-minibuffers t))
     (romacs-mail-identity-tests--with (romacs-mail-search-field-tests--mails ,count)
       (romacs-mail-search-field-tests--list "*")
       ,@body)))

(defun romacs-mail-search-field-tests--settled-p ()
  "Whether this list shows what it was last asked."
  (and romacs-mail-search--source (romacs-mail-search-state-settled-p romacs-mail-search--state)))

(defun romacs-mail-search-field-tests--list (query)
  "Show the list of QUERY, whole."
  (romacs-mail-search query)
  (set-buffer (window-buffer))
  (should (romacs-mail-e2e--wait #'romacs-mail-search-field-tests--settled-p)))

(defun romacs-mail-search-field-tests--asked-p ()
  "Whether what is typed in this minibuffer has its answer: the list that
follows it, in the window asked from, shows all that the text finds there."
  (let ((minibuffer (current-buffer)) (text (string-trim (minibuffer-contents-no-properties))))
    (with-current-buffer (window-buffer (minibuffer-selected-window))
      (and (eq minibuffer (car romacs-mail-search--follower))
           (romacs-mail-search-field-tests--settled-p)
           ;; A list with a base is being filtered; a preview has none.
           (equal (romacs-mail-search--query)
                  (if-let* ((base (romacs-mail-search-state-base romacs-mail-search--state))) (romacs-mail-find-combine-query base text)
                    text))))))

(defun romacs-mail-search-field-tests--type (keys &rest does)
  "Type KEYS, where each <f6> does the next of DOES, a function, and <f5>
waits until what is typed has its answer."
  (setq romacs-mail-search-field-tests--wrong nil)
  (cl-flet ((key (do) (lambda () (interactive)
                        (condition-case err (funcall do) ((error quit) (push err romacs-mail-search-field-tests--wrong))))))
    (minibuffer-with-setup-hook
        (lambda ()
          (local-set-key [f5] (key (lambda () (should (romacs-mail-e2e--wait #'romacs-mail-search-field-tests--asked-p)))))
          (local-set-key [f6] (key (lambda () (funcall (pop does))))))
      (condition-case nil (execute-kbd-macro (kbd keys)) (quit nil))))
  (should-not romacs-mail-search-field-tests--wrong))

(provide 'romacs-mail-field-test-support)
;;; romacs-mail-field-test-support.el ends here
