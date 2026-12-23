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

(ert-deftest gnosis-test-campaign-authoring-native-inline-refusal ()
  (skip-unless (not noninteractive))
  (gnosis-test-with-db
    (gnosis-test--add-basic-thema "Unrelated" "A" nil nil 111)
    (gnosis-scheduler-accept-review (gnosis-scheduler-event-id) 111 'success
                                   1780000000000000 (gnosis--today-int))
    (dolist (question '("{c1:a}x {c1:a b}"
                        "{c1:valid} {c2:a}x {c2:a b}"))
      (gnosis-test-draft--with-editor
        (gnosis-add-thema "cloze" question)
        (let ((draft (current-buffer))
              (text (buffer-string))
              (rows (gnosis-test-draft--rows))
              seen)
          (let ((gnosis-save-hook (list (lambda (id) (push id seen)))))
            (should-error (execute-kbd-macro (kbd "C-c C-c"))
                          :type 'user-error))
          (should-not seen)
          (should (equal rows (gnosis-test-draft--rows)))
          (should (buffer-live-p draft))
          (should (eq draft (current-buffer)))
          (should (equal text (buffer-string)))
          (should-not buffer-read-only)
          (should-not gnosis--draft-saved-p)
          (execute-kbd-macro (kbd "C-c C-k"))
          (should (equal rows (gnosis-test-draft--rows))))))))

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

(ert-deftest gnosis-test-campaign-authoring-native-recursive-save ()
  (skip-unless (not noninteractive))
  (gnosis-test-with-db
    (gnosis-test--add-basic-thema "Question" "Answer" nil nil 123)
    (gnosis-test-draft--with-editor
      (dolist (key '("C-c C-c" "C-c C-k"))
        (gnosis-edit-thema 123)
        (let ((gnosis-review-editing-p t)
              (before (gnosis-test-draft--rows))
              seen)
          (let ((gnosis-save-hook (list (lambda (id) (push id seen))))
                (unread-command-events (listify-key-sequence (kbd key))))
            (recursive-edit))
          (should (equal seen (and (equal key "C-c C-c") '(123))))
          (should (equal before (gnosis-test-draft--rows)))
          (should-not (get-buffer "*Gnosis Edit*")))))))

(provide 'gnosis-test-campaign-authoring)
;;; gnosis-test-campaign-authoring.el ends here
