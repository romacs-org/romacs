;;; romacs-mail-address-tests.el --- Recipient completion -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'romacs-mail-address)
(require 'romacs-complete)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-mail-buffer-test-support))

(ert-deftest romacs-mail-address-waits-for-the-current-query ()
  "An older answer must not turn a pending lookup into a miss."
  (romacs-mail-test-buffers--excursion
    (let ((on romacs-complete-mode) (romacs-complete-map (copy-keymap romacs-complete-map))
          (executing-kbd-macro t) (unread-command-events (list 'f7 ?n 'f7 'f7 ?n 'f7 ?\r))
          (ann (romacs-agent-rpc-object "name" "Ann" "address" "ann@example.org"))
          replies seen)
      (define-key romacs-complete-map [f7]
        (lambda () (interactive)
          (romacs-complete--update)
          (pcase (length seen)
            (1 (funcall (cdr (assoc "a" replies)) nil nil))
            (2 (funcall (cdr (assoc "an" replies)) nil nil))
            (3 (funcall (cdr (assoc "ann" replies)) (romacs-agent-rpc-object "addresses" (vector ann)) nil)))
          (romacs-complete--update)
          (romacs-complete--lay-out)
          (push (length romacs-complete--lines) seen)))
      (unwind-protect
          (cl-letf (((symbol-function 'frame-creation-function) #'romacs--create-frame)
                    ((symbol-function 'romacs-mail-request)
                     (lambda (_ args cb &rest _) (push (cons (gethash "text" args) cb) replies))))
            (romacs-complete-mode 1)
            (should (equal (romacs-mail-address-read "Recipient: " "a") "Ann <ann@example.org>"))
            (should (equal (nreverse seen) '(0 0 1 1))))
        (unless on (romacs-complete-mode -1))))))

(ert-deftest romacs-mail-address-completes-a-person-as-one-entry ()
  "Offer the address unchanged for a name or exact match, even with query punctuation."
  (romacs-mail-test-buffers--excursion
    (with-temp-buffer
      (insert "To: \"Doe, Ann\" <a@example.org>, (HQ), b@example.org\n\n")
      (search-backward "(HQ)")
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_ table _pred _match initial &rest _)
                   (should (equal initial "(HQ)"))
                   (with-temp-buffer
                     (let* ((completion-styles nil)
                            (address "jk@example.org")
                            (person (romacs-agent-rpc-object "name" "Jan \"Jo\" (HQ)" "address" address))
                            (inputs (list "\"Jo" address initial)))
                       (setq romacs-mail-find--people (make-hash-table :test #'equal))
                       (dolist (typed inputs)
                         (puthash (cons nil typed) (vector person) romacs-mail-find--people))
                       (let ((found (mapcar (lambda (typed)
                                              (car (completion-all-completions typed table nil (length typed))))
                                            inputs)))
                         (should (equal found (list address address address)))
                         (car (last found))))))))
        (funcall (romacs-mail-address-at-point)))
      (should (equal (buffer-string)
                     "To: \"Doe, Ann\" <a@example.org>, \"Jan \\\"Jo\\\" (HQ)\" <jk@example.org>, b@example.org\n\n")))))

(ert-deftest romacs-mail-address-refuses-a-changed-recipient ()
  "An edit during the prompt must survive, even when point stays on Ann."
  (romacs-mail-test-buffers--excursion
    (dolist (change '(append replace move))
      (with-temp-buffer
        (insert "To: Ann\n\n")
        (goto-char (point-min))
        (end-of-line)
        (let (edited)
          (cl-letf (((symbol-function 'completing-read)
                     (lambda (_ _table _pred _match initial &rest _)
                       (should (equal initial "Ann"))
                       (pcase change
                         ('append (save-excursion (insert ", bob@example.org")))
                         ('replace (delete-char -3) (insert "Eve"))
                         ('move (goto-char (point-min))))
                       (setq edited (buffer-string))
                       "ann@example.org")))
            (should-error (funcall (romacs-mail-address-at-point)) :type 'user-error)
            (should (equal (buffer-string) edited))))))))

(ert-deftest romacs-mail-address-stays-in-the-draft ()
  "Switching or killing the draft must never redirect completion to another buffer."
  (romacs-mail-test-buffers--excursion
    (dolist (kill '(nil t))
      (with-temp-buffer
        (let ((other (current-buffer)))
          (insert "To: Ann\n\n")
          (goto-char (point-min))
          (end-of-line)
          (with-temp-buffer
            (insert "To: Ann\n\n")
            (goto-char (point-min))
            (end-of-line)
            (cl-letf (((symbol-function 'completing-read)
                       (lambda (&rest _)
                         (when kill (kill-buffer))
                         (set-buffer other)
                         "ann@example.org")))
              (should-error (funcall (romacs-mail-address-at-point)) :type 'user-error)))
          (should (equal (buffer-string) "To: Ann\n\n")))))))

(ert-deftest romacs-mail-address-expands-an-alias-and-accepts-a-manual-address ()
  "Expand an alias before prompting and leave both neighbours of a manual entry intact."
  (romacs-mail-test-buffers--excursion
    (with-temp-buffer
      (let ((local-abbrev-table (make-abbrev-table)))
        (define-abbrev local-abbrev-table "team" "team@example.org" nil :system t)
        (insert "To: team, Ann, bob@example.org\n\n")
        (goto-char (point-min))
        (search-forward "team")
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (_ _table _pred match initial &rest _)
                     (should-not match)
                     (should (equal initial "Ann"))
                     "ann@example.org")))
          (funcall (romacs-mail-address-at-point))
          (search-forward "Ann")
          (funcall (romacs-mail-address-at-point)))
        (should (equal (buffer-string) "To: team@example.org, ann@example.org, bob@example.org\n\n"))))))

(provide 'romacs-mail-address-tests)
;;; romacs-mail-address-tests.el ends here
