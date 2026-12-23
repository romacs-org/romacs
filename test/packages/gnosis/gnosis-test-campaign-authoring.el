;;; gnosis-test-campaign-authoring.el --- Native authoring regressions -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; Exercise disjoint clozes, editor acquisition and committed save identities.

;;; Code:

(require 'gnosis-test-draft-ownership)

(ert-deftest gnosis-test-campaign-authoring-cloze-spans ()
  (dolist (case '(("alpha" ("alpha" "alpha") nil)
                  ("alpha" ("alpha" "pha") nil)
                  ("alpha alpha" ("alpha" "alpha") t)
                  ("ababa" ("ab" "aba") t)
                  ("12.2 and 2" ("2" "2") t)
                  ("transporter" ("port") t)))
    (should (eq (gnosis-cloze-check (car case) (cadr case)) (nth 2 case)))
  (dolist (case '(("alpha alpha" ("alpha" "alpha"))
                  ("ababa" ("ab" "aba"))
                  ("12.2 and 2" ("2" "2"))
                  ("transporter" ("port"))))
    (gnosis-test-with-db
      (gnosis-test-draft--with-editor
        (gnosis-add-thema "cloze" (car case) nil
                          (mapconcat #'identity (cadr case) gnosis-export-separator))
        (call-interactively (key-binding (kbd "C-c C-c")))
        (should (equal (gnosis-get 'answer 'themata) (cadr case)))
        (should (cl-every #'identity
                          (gnosis-cloze--spans (gnosis-get 'keimenon 'themata)
                                               (gnosis-get 'answer 'themata)))))))))

(ert-deftest gnosis-test-campaign-authoring-save-identities ()
  (dolist (case '(("basic" "Question" "Answer" 1)
                  ("double" "Question" "Answer" 2)
                  ("cloze" "{c1:alpha} {c2:beta}" nil 2)))
    (gnosis-test-with-db
      (gnosis-test-draft--with-editor
        (gnosis-add-thema (nth 0 case) (nth 1 case) nil (nth 2 case))
        (let (seen)
          (let ((gnosis-save-hook
                 (list (lambda (id)
                         (should (gnosis-get 'id 'themata `(= id ,id)))
                         (push id seen)))))
            (call-interactively (key-binding (kbd "C-c C-c"))))
          (should (= (length seen) (nth 3 case)))
          (should (equal (sort seen #'<)
                         (sort (gnosis-select 'id 'themata nil t) #'<)))
          (let ((id (car seen)))
            (setq seen nil)
            (gnosis-edit-thema id)
            (let ((gnosis-save-hook (list (lambda (saved) (push saved seen)))))
              (call-interactively (key-binding (kbd "C-c C-c"))))
            (should (equal seen (list id)))))))))

(ert-deftest gnosis-test-campaign-authoring-save-failure-and-cancel ()
  (gnosis-test-with-db
    (gnosis-test-draft--with-editor
      (let (seen)
        (gnosis-add-thema "double" "Forward" nil "Reverse")
        (sqlite-execute gnosis-db
                        "CREATE TRIGGER fail_reverse BEFORE INSERT ON themata
                         WHEN NEW.keimenon = '\"Reverse\"'
                         BEGIN SELECT RAISE(ABORT, 'controlled failure'); END")
        (let ((gnosis-save-hook (list (lambda (id) (push id seen))))
              (rows (gnosis-test-draft--rows)))
          (should-error (call-interactively (key-binding (kbd "C-c C-c")))
                        :type 'user-error)
          (should-not seen)
          (should (equal rows (gnosis-test-draft--rows)))
          (call-interactively (key-binding (kbd "C-c C-k")))
          (should-not seen)
          (should (equal rows (gnosis-test-draft--rows))))))))

(provide 'gnosis-test-campaign-authoring)
;;; gnosis-test-campaign-authoring.el ends here
