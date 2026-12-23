;;; gnosis-test-link-quality.el --- Link and tag preservation -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; Public text mutations and bounded SQLite operations on disposable data.

;;; Code:

(require 'ert)
(require 'gnosis-test-draft-ownership)
(require 'gnosis-review)
(require 'gnosis-links)

(defun gnosis-test-link-quality--reopen ()
  "Reopen the current fixture's physical database."
  (gnosis-sqlite-close gnosis-db)
  (setq gnosis-db (gnosis-sqlite-open gnosis-test--db-file)))

(ert-deftest gnosis-test-link-quality-literal-bulk-reopen ()
  "Link literal backslashes at every outside position without other writes."
  (dolist (token '("\\1" "\\alpha" "\\&" "tail\\" "dRuG"))
    (gnosis-test-with-db
      (let* ((link "[[id:old][Keep]]")
             (text (mapconcat #'identity (list token link token link token) " "))
             (replacement (format "[[id:target][%s]]" token))
             (expected (mapconcat #'identity
                                  (list replacement link replacement link replacement) " ")))
        (gnosis-add-thema-fields "basic" text nil '("A") "Context" '("tag") 0 '("old") nil 1)
        (gnosis-add-thema-fields "basic" "Neighbor" nil '("N") "Unchanged" '("other") 0 nil nil 2)
        (let ((before (gnosis-test-draft--rows)))
          (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
            (should (equal (gnosis-bulk-link-themata '(1 2) (downcase token) "target") '(1))))
          (gnosis-test-link-quality--reopen)
          (should (equal (gnosis-get 'keimenon 'themata '(= id 1)) expected))
          (should (equal (gnosis-select 'dest 'thema-links '(= source 1) t)
                         '("old" "target")))
          ;; Restore only the intended effects, then compare every stored row.
          (gnosis-update 'themata `(= keimenon ,text) '(= id 1))
          (gnosis-sqlite-execute gnosis-db
                                "DELETE FROM thema_links WHERE source = ? AND dest = ?"
                                '(1 "target"))
          (should (equal before (gnosis-test-draft--rows))))))))

(ert-deftest gnosis-test-link-quality-native-spans ()
  "Native bracket spans and properties survive helpers and public writes."
  (dolist (link (list (org-link-make-string "id:old" "Drug [alpha] δ")
                      (org-link-make-string "id:old" "Drug\nβ")
                      (org-link-make-string "id:Drug")
                      (org-link-make-string "id:old" "Drug \\alpha")
                      (org-link-make-string "id:old" "Drug")))
    (should (string-match org-link-bracket-re link))
    (should (= (match-end 0) (length link)))
    (let* ((protected (propertize link 'face 'bold 'help-echo "retained"))
           (outside (propertize "dRuG" 'face 'italic))
           (text (concat protected " " outside))
           (copy (copy-sequence text))
           (expected (concat protected " [[id:target][" outside "]]")))
      (should-not (gnosis-utils-string-outside-links-p protected "Drug"))
      (should (gnosis-utils-string-outside-links-p text "Drug"))
      (should (equal-including-properties
               (gnosis-utils-replace-string-with-link protected "Drug" "target")
               (cons nil protected)))
      (should (equal-including-properties
               (gnosis-utils-replace-string-with-link text "Drug" "target")
               (cons t expected)))
      (should (equal-including-properties text copy))
      (gnosis-test-with-db
        (gnosis-add-thema-fields "basic" text nil '("A") "P" '("tag") 0 '("old") nil 1)
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
          (gnosis-bulk-link-themata '(1) "Drug" "target"))
        (gnosis-test-link-quality--reopen)
        (should (equal-including-properties
                 (gnosis-get 'keimenon 'themata '(= id 1)) expected)))))
  ;; This remains a text helper, not an Org document reserializer: code
  ;; examples retain the same outside-text policy as ordinary prose.
  (should (equal (cdr (gnosis-utils-replace-string-with-link
                      "#+begin_src text\nDrug\n#+end_src" "Drug" "target"))
                 "#+begin_src text\n[[id:target][Drug]]\n#+end_src")))

(ert-deftest gnosis-test-link-quality-bulk-refusal-and-rollback ()
  "Decline, quit and failure after the first real write leave no effects."
  (dolist (fault '(decline prompt-quit error quit))
    (gnosis-test-with-db
      (dolist (id '(1 2))
        (gnosis-add-thema-fields "basic" "Drug" nil '("A") "P" '("tag") 0 nil nil id))
      (let ((before (gnosis-test-draft--rows))
            (update (symbol-function 'gnosis-update))
            (writes 0) caught)
        (cl-letf (((symbol-function 'y-or-n-p)
                   (lambda (&rest _)
                     (pcase fault ('decline nil) ('prompt-quit (signal 'quit nil)) (_ t))))
                  ((symbol-function 'gnosis-update)
                   (lambda (&rest args)
                     (prog1 (apply update args)
                       (cl-incf writes)
                       (when (= writes 1)
                         (pcase fault
                           ('error (error "Injected link write failure"))
                           ('quit (signal 'quit nil))))))))
          (condition-case err (gnosis-bulk-link-themata '(1 2) "Drug" "target")
            ((error quit) (setq caught (car err)))))
        (should (eq caught (pcase fault ('decline nil) ('prompt-quit 'quit) (_ fault))))
        (should (= writes (if (memq fault '(error quit)) 1 0)))
        (gnosis-test-link-quality--reopen)
        (should (equal before (gnosis-test-draft--rows)))))))

(provide 'gnosis-test-link-quality)
;;; gnosis-test-link-quality.el ends here
