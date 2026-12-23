;;; gnosis-test-links-plans.el --- Confirmed link mutations -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; Native SQLite/source fixtures for confirmation ownership and convergence.

;;; Code:

(require 'ert)
(require 'gnosis-test-link-quality)
(require 'gnosis-nodes)

(defun gnosis-test-links-plans--node (id &optional journal)
  "Index a real source with ID, in the JOURNAL directory when non-nil."
  (let* ((gnosis-nodes-dir (expand-file-name "nodes" gnosis-dir))
         (gnosis-journal-dir (expand-file-name "journal" gnosis-dir))
         (dir (if journal gnosis-journal-dir gnosis-nodes-dir))
         (file (expand-file-name (concat id ".org") dir)))
    (make-directory dir t)
    (with-temp-file file
      (insert ":PROPERTIES:\n:ID: " id "\n:END:\n#+title: " id "\n"))
    (gnosis-nodes-update-file file)))

(defun gnosis-test-links-plans--seed ()
  "Create selected content with nonempty scheduled and practice evidence."
  (gnosis-add-thema-fields "basic" "Drug [[id:lost][Source]]" nil '("A") "P" '("tag") 0 '("lost") nil 1)
  (gnosis-add-thema-fields "basic" "Neighbor" nil '("N") "P" '("tag") 0 nil nil 2)
  (gnosis-scheduler-accept-review (make-string 64 ?a) 1 'success 1000000 (gnosis--today-int))
  (gnosis--insert-into 'practice-events '(["practice" 1 "session" 1 1 3])))

(defun gnosis-test-links-plans--run (command)
  "Run maintenance COMMAND, or for `bulk' link \"Drug\" to \"target\"."
  (if (eq command 'bulk) (gnosis-bulk-link-string "Drug" "target")
    (call-interactively command)))

(ert-deftest gnosis-test-links-plans-drift-refused ()
  "A change made while the confirmation is open defeats the stale plan."
  (dolist (case '((bulk edit delete)
                  (gnosis-links-cleanup text context index node journal new-edge node-edge)
                  (gnosis-links-sync text context index node journal new-edge node-edge)))
    (dolist (change (cdr case))
      (ert-info ((format "%s after %s" (car case) change))
        (gnosis-test-with-db
          (gnosis-test-links-plans--seed)
          (gnosis-test-links-plans--node "valid")
          (gnosis--insert-into 'thema-links '([1 "valid"]))
          (let (after-prompt)
            (cl-letf (((symbol-function 'y-or-n-p)
                       (lambda (&rest _)
                         (should-not gnosis-sqlite--transaction-dbs)
                         (pcase change
                           ('edit (gnosis-update-thema 1 "Revised Drug" nil '("B") "New P" '("tag") nil))
                           ('delete (gnosis-delete-themata '(1)))
                           ('text (gnosis-update 'themata '(= keimenon "Drug [[id:valid]]") '(= id 1)))
                           ('index (gnosis-sqlite-execute gnosis-db "DELETE FROM thema_links WHERE dest = ?" '("lost")))
                           ('node (gnosis-test-links-plans--node "lost"))
                           ('context (gnosis-update 'extras '(= parathema "P [[id:valid]]") '(= id 1)))
                           ('journal (gnosis-test-links-plans--node "lost" t))
                           ('node-edge (gnosis--insert-into 'node-links '(["valid" "lost"])))
                           ('new-edge (gnosis--insert-into 'thema-links '([2 "lost"]))))
                         (setq after-prompt (gnosis-test-draft--rows))
                         t)))
              (should-error (gnosis-test-links-plans--run (car case)) :type 'user-error))
            (gnosis-test-link-quality--reopen)
            (should (equal after-prompt (gnosis-test-draft--rows)))))))))

(ert-deftest gnosis-test-links-plans-successor-database ()
  "Neither standalone bulk linking nor maintenance may acquire a successor."
  (dolist (command '(bulk gnosis-links-cleanup gnosis-links-sync))
    (gnosis-test-with-db
      (gnosis-test-links-plans--seed)
      (let* ((original gnosis-db)
             (original-rows (gnosis-test-draft--rows))
             (other (gnosis-sqlite-open (expand-file-name "other.db" gnosis-dir)))
             other-rows)
        (unwind-protect
            (progn
              (let ((gnosis-db other))
                (gnosis-db-init)
                (gnosis-test-links-plans--seed)
                (gnosis-test-links-plans--node "lost")
                (setq other-rows (gnosis-test-draft--rows)))
              (cl-letf (((symbol-function 'y-or-n-p)
                         (lambda (&rest _)
                           (should-not gnosis-sqlite--transaction-dbs)
                           (setq gnosis-db other) t)))
                (should-error (gnosis-test-links-plans--run command) :type 'user-error))
              (should (eq gnosis-db other))
              (should (equal other-rows (gnosis-test-draft--rows)))
              (setq gnosis-db original)
              (should (equal original-rows (gnosis-test-draft--rows))))
          (setq gnosis-db original)
          (gnosis-sqlite-close other))))))

(ert-deftest gnosis-test-links-plans-sync-converges ()
  "Unavailable authored links stay reported, then native node arrival repairs."
  (gnosis-test-with-db
    (gnosis-test-links-plans--seed)
    (gnosis-test-links-plans--node "valid")
    (gnosis-test-links-plans--node "stale")
    (gnosis-update 'themata '(= keimenon "Drug [[id:lost]] [[id:valid]] [[id:journal]]") '(= id 1))
    (gnosis--insert-into 'thema-links '([1 "stale"]))
    (let ((text (gnosis-get 'keimenon 'themata '(= id 1))) snapshot messages)
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t))
                ((symbol-function 'message)
                 (lambda (format &rest args) (push (apply #'format format args) messages))))
        (call-interactively #'gnosis-links-sync)
        (should (equal (gnosis-select '* 'thema-links) '((1 "valid"))))
        (setq snapshot (gnosis-test-draft--rows))
        (dotimes (_ 3) (call-interactively #'gnosis-links-sync))
        (should (equal snapshot (gnosis-test-draft--rows)))
        (should (string-match-p "unavailable" (car messages)))
        (should (equal (sort (gnosis--missing-links) (lambda (a b) (string< (cadr a) (cadr b))))
                       '((1 "journal") (1 "lost"))))
        (gnosis-test-links-plans--node "lost")
        (gnosis-test-links-plans--node "journal" t)
        (call-interactively #'gnosis-links-sync)
        (setq snapshot (gnosis-test-draft--rows))
        (call-interactively #'gnosis-links-sync)
        (should (equal snapshot (gnosis-test-draft--rows))))
      (gnosis-test-link-quality--reopen)
      (should (equal text (gnosis-get 'keimenon 'themata '(= id 1))))
      (should (equal (sort (gnosis-select 'dest 'thema-links '(= source 1) t) #'string<)
                     '("journal" "lost" "valid"))))))

(ert-deftest gnosis-test-links-plans-cancel-and-fault ()
  "Declining, quitting or failing after the first write changes nothing.
The same command then succeeds, and never touches the study history."
  (dolist (command '(bulk gnosis-links-cleanup gnosis-links-sync))
    (dolist (fault '(decline prompt-quit error quit))
      (ert-info ((format "%s: %s" command fault))
        (gnosis-test-with-db
          (gnosis-test-links-plans--seed)
          (let* ((before (gnosis-test-draft--rows))
                 (writer (if (eq command 'bulk) 'gnosis-update 'gnosis--delete-orphaned-links))
                 (write (symbol-function writer))
                 written caught)
            (cl-letf (((symbol-function 'y-or-n-p)
                       (lambda (&rest _)
                         (should-not gnosis-sqlite--transaction-dbs)
                         (pcase fault ('decline nil) ('prompt-quit (signal 'quit nil)) (_ t))))
                      ((symbol-function writer)
                       (lambda (&rest args)
                         (apply write args)
                         (setq written t)
                         (signal fault '("Injected failure")))))
              (condition-case err (gnosis-test-links-plans--run command)
                ((error quit) (setq caught (car err)))))
            (should (eq caught (pcase fault ('decline nil) ('prompt-quit 'quit) (_ fault))))
            (should (eq written (and (memq fault '(error quit)) t)))
            (gnosis-test-link-quality--reopen)
            (should (equal before (gnosis-test-draft--rows)))
            (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
              (gnosis-test-links-plans--run command))
            (should (equal (gnosis-select '* 'thema-links)
                           (and (eq command 'bulk) '((1 "lost") (1 "target")))))
            (dolist (table '("review_events" "practice_events" "scheduler_state"))
              (should (cdr (assoc table before)))
              (should (equal (assoc table before)
                             (assoc table (gnosis-test-draft--rows)))))))))))

(provide 'gnosis-test-links-plans)
;;; gnosis-test-links-plans.el ends here
