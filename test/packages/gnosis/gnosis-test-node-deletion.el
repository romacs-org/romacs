;;; gnosis-test-node-deletion.el --- Node deletion boundaries -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; One-target deletion, on two files that share a basename, and what remains
;; when the file or its index fails.

;;; Code:

(require 'ert)
(require 'gnosis-test-helpers)
(require 'gnosis-nodes)

(defmacro gnosis-test-node-deletion--with-files (&rest body)
  "Run BODY with indexed files A and B, of one basename, both visited."
  (declare (indent 0) (debug t))
  `(gnosis-test-with-db
     (let* ((gnosis-nodes-dir (expand-file-name "nodes" gnosis-dir))
            (gnosis-journal-file nil)
            (org-id-track-globally nil)
            (a (expand-file-name "same.org" gnosis-nodes-dir))
            (b (expand-file-name "sub/same.org" gnosis-nodes-dir)))
       (make-directory (file-name-directory b) t)
       (dolist (entry (list (cons a "a") (cons b "b")))
         (with-temp-file (car entry)
           (insert (format ":PROPERTIES:\n:ID: node-%s\n:END:\n#+title: %s\n#+filetags: :kept:\n[[id:node-%s]]\n"
                           (cdr entry) (cdr entry) (cdr entry))))
         (gnosis-nodes-update-file (car entry)))
       (let ((ab (find-file-noselect a))
             (bb (find-file-noselect b)))
         (unwind-protect
             (progn ,@body)
           (dolist (buffer (list ab bb))
             (when (buffer-live-p buffer)
               (with-current-buffer buffer
                 (set-buffer-modified-p nil)
                 (let ((kill-buffer-query-functions nil))
                   (kill-buffer buffer))))))))))

(defun gnosis-test-node-deletion--index (&optional id)
  "Return the node, tag and link index, or only what belongs to node ID."
  (mapcar (lambda (table)
            (gnosis-select '* (car table) (and id `(= ,(cdr table) ,id))))
          '((nodes . id) (node-tag . node-id) (node-links . source))))

(defun gnosis-test-node-deletion--delete (answer &optional file)
  "Delete FILE, or the current buffer's, giving ANSWER to the confirmation.
Return the signal, such as `user-error' or `quit', that ended it.  ANSWER may be `quit'."
  (cl-letf (((symbol-function 'y-or-n-p)
             (lambda (&rest _) (if (eq answer 'quit) (signal 'quit nil) answer))))
    (condition-case err
        (progn (if file (gnosis-nodes-delete-file file)
                 (call-interactively #'gnosis-nodes-delete-file))
               nil)
      ((error quit) (car err)))))

(ert-deftest gnosis-test-node-deletion-explicit-target ()
  "Only the named file goes, whoever asks and whether or not it is visited."
  (dolist (caller '(other-node nonfile unvisited))
    (ert-info ((format "%s" caller))
      (gnosis-test-node-deletion--with-files
        (let ((kept (gnosis-test-node-deletion--index "node-a")) prompt)
          (when (eq caller 'unvisited) (kill-buffer bb))
          (with-temp-buffer
            (with-current-buffer (if (eq caller 'other-node) ab (current-buffer))
              (cl-letf (((symbol-function 'y-or-n-p) (lambda (text) (setq prompt text) t)))
                (gnosis-nodes-delete-file b))))
          (should (string-match-p (regexp-quote b) prompt))
          (should-not (file-exists-p b))
          (should-not (buffer-live-p bb))
          (should (file-exists-p a))
          (should (buffer-live-p ab))
          (should (seq-every-p #'identity kept))
          (should (equal kept (gnosis-test-node-deletion--index))))))))

(ert-deftest gnosis-test-node-deletion-refused-without-effect ()
  "A deletion that does not start leaves files, buffers and index alone."
  (dolist (case '((declined nil) (quit quit) (file-error error) (file-quit quit)
                  (transaction user-error) (outside user-error) (nonfile user-error)))
    (ert-info ((format "%S" case))
      (gnosis-test-node-deletion--with-files
        (let ((before (gnosis-test-node-deletion--index))
              (outside (expand-file-name "outside.org" gnosis-dir))
              (delete (symbol-function 'delete-file))
              (kind (car case)))
          (with-temp-file outside (insert "Outside"))
          (cl-letf (((symbol-function 'delete-file)
                     (lambda (&rest args)
                       (pcase kind
                         ('file-error (error "File fault"))
                         ('file-quit (signal 'quit nil))
                         (_ (apply delete args))))))
            (with-temp-buffer
              (with-current-buffer (if (eq kind 'nonfile) (current-buffer) ab)
                (should
                 (eq (cadr case)
                     (pcase kind
                       ('transaction (gnosis-sqlite-with-transaction gnosis-db
                                       (gnosis-test-node-deletion--delete t)))
                       ('outside (gnosis-test-node-deletion--delete t outside))
                       ('declined (gnosis-test-node-deletion--delete nil))
                       ('quit (gnosis-test-node-deletion--delete 'quit))
                       (_ (gnosis-test-node-deletion--delete t))))))))
          (should (equal before (gnosis-test-node-deletion--index)))
          (should (seq-every-p #'file-exists-p (list a b outside)))
          (should (seq-every-p #'buffer-live-p (list ab bb)))
          (should (equal (buffer-file-name ab) a)))))))

(ert-deftest gnosis-test-node-deletion-index-retry ()
  "After the file is gone, a failed index keeps its evidence for a retry.
The retry cleans that index only, and deletes no other file."
  (dolist (target '(a b))
    (dolist (fault '(file-error file-quit sql index-quit))
      (ert-info ((format "%s: %s" target fault))
        (gnosis-test-node-deletion--with-files
          (pcase-let* ((`(,file ,buffer ,other ,kept)
                        (if (eq target 'a) (list a ab b "node-b") (list b bb a "node-a")))
                       (before (gnosis-test-node-deletion--index))
                       (kept (gnosis-test-node-deletion--index kept))
                       (delete (symbol-function 'delete-file))
                       (forget (symbol-function 'gnosis-nodes--delete)))
            (when (eq fault 'sql)
              (sqlite-execute gnosis-db "CREATE TRIGGER refuse BEFORE DELETE ON node_tag
                                         BEGIN SELECT RAISE(ABORT, 'index fault'); END"))
            (with-current-buffer buffer
              (cl-letf (((symbol-function 'delete-file)
                         (lambda (&rest args)
                           (apply delete args)
                           (pcase fault
                             ('file-error (error "After deletion"))
                             ('file-quit (signal 'quit nil)))))
                        ((symbol-function 'gnosis-nodes--delete)
                         (lambda (&rest args)
                           (apply forget args)
                           (when (eq fault 'index-quit) (signal 'quit nil)))))
                (should (eq (gnosis-test-node-deletion--delete t)
                            (if (memq fault '(file-error sql)) 'error 'quit)))))
            (should-not (file-exists-p file))
            (should (equal before (gnosis-test-node-deletion--index)))
            (should (buffer-live-p buffer))
            (should-not (buffer-file-name buffer))
            (when (eq fault 'sql) (sqlite-execute gnosis-db "DROP TRIGGER refuse"))
            (with-current-buffer buffer
              (cl-letf (((symbol-function 'delete-file)
                         (lambda (&rest _) (ert-fail "The retry deleted a file"))))
                (should-not (gnosis-test-node-deletion--delete t))))
            (should-not (buffer-live-p buffer))
            (should (equal kept (gnosis-test-node-deletion--index)))
            (should (file-exists-p other))))))))

(ert-deftest gnosis-test-node-deletion-modified-buffer-refusal ()
  "A refused buffer kill preserves edits without silently recreating FILE."
  (gnosis-test-node-deletion--with-files
    (with-current-buffer ab
      (goto-char (point-max))
      (insert "Unsaved recovery text\n")
      (setq-local kill-buffer-query-functions (list (lambda () nil)))
      (let ((text (buffer-string))
            (mode major-mode))
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
          (call-interactively #'gnosis-nodes-delete-file))
        (should (buffer-live-p ab))
        (should-not (buffer-file-name))
        (should (buffer-modified-p))
        (should (eq mode major-mode))
        (should (equal text (buffer-string)))
        (should-not (file-exists-p a))
        (should-not (gnosis-get 'id 'nodes '(= id "node-a")))
        ;; Native save must request a destination, not reuse the deleted path.
        (cl-letf (((symbol-function 'read-file-name)
                   (lambda (&rest _) (signal 'quit nil))))
          (condition-case nil (save-buffer) (quit nil)))
        (should-not (file-exists-p a))))))

(ert-deftest gnosis-test-node-deletion-recovery-save-as ()
  "Reconciliation must not reclaim a recovery buffer saved elsewhere."
  (gnosis-test-node-deletion--with-files
    (let ((recovered (expand-file-name "recovered.org" gnosis-nodes-dir))
          text)
      (sqlite-execute gnosis-db
                      "CREATE TRIGGER fail_delete BEFORE DELETE ON node_tag BEGIN SELECT RAISE(ABORT, 'index fault'); END")
      (with-current-buffer bb
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
          (should-error (gnosis-nodes-delete-file)))
        (sqlite-execute gnosis-db "DROP TRIGGER fail_delete")
        ;; The retained ID can make the index hook refuse after bytes were
        ;; saved.  Either way, native write-file has reassociated the buffer.
        (condition-case nil (write-file recovered) (error nil))
        (should (equal buffer-file-name recovered))
        (should (file-exists-p recovered))
        (goto-char (point-max))
        (insert "Unsaved successor text\n")
        (setq text (buffer-string)))
      (with-temp-buffer
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
          (gnosis-nodes-delete-file b)))
      (should-not (gnosis-get 'id 'nodes '(= id "node-b")))
      (should (file-exists-p recovered))
      (should (buffer-live-p bb))
      (with-current-buffer bb
        (should (equal buffer-file-name recovered))
        (should (equal text (buffer-string)))
        (should (buffer-modified-p))
        ;; The successor file now owns the ID.
        (save-buffer)
        (should (equal "recovered.org" (gnosis-get 'file 'nodes '(= id "node-b")))))
      (should (file-exists-p a))
      (should (buffer-live-p ab))
      (should (gnosis-get 'id 'nodes '(= id "node-a"))))))

(ert-deftest gnosis-test-node-deletion-recovery-owner ()
  "A recovery buffer cannot clean up the index of another database."
  (gnosis-test-node-deletion--with-files
    (with-current-buffer bb
      (cl-letf (((symbol-function 'gnosis-nodes--delete-file)
                 (lambda (&rest _) (error "SQL unavailable"))))
        (should (eq 'error (gnosis-test-node-deletion--delete t))))
      (gnosis-test-with-db
        (gnosis--insert-into 'nodes '(["node-b" "sub/same.org" "Other" 0 nil "0" "hash"]))
        (let ((before (gnosis-test-node-deletion--index)))
          (should (eq 'user-error (gnosis-test-node-deletion--delete t)))
          (should (equal before (gnosis-test-node-deletion--index))))))))

(provide 'gnosis-test-node-deletion)
;;; gnosis-test-node-deletion.el ends here
