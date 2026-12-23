;;; gnosis-test-aliases-codec.el --- Alias exchange tests -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

(require 'ert)
(require 'gnosis-export-import)

(ert-deftest gnosis-test-aliases-native-lossless ()
  (dolist (aliases '(nil ("--flag" "- literal" "-" " α β " "[x] literal")))
    (with-temp-buffer
      (org-mode)
      (gnosis-export--insert-thema "NEW" "basic" "Q" nil "canonical"
                                   "Explanation" '("tag") nil aliases)
      (let ((entry (car (gnosis-export-parse-themata))))
        (should (equal aliases (nth 8 entry)))
        (should (equal '("canonical") (nth 4 entry)))
        (let* (saved
               (gnosis-thema-types
                `(("basic" . ,(lambda (&rest args) (setq saved args))))))
          (should-not (gnosis-save-thema entry))
          (should (= 10 (length saved)))
          (should (equal aliases (nth 9 saved))))))))

(require 'gnosis-test-helpers)

(ert-deftest gnosis-test-aliases-save-reopen ()
  (gnosis-test-with-db
    (let ((id (gnosis-test--add-basic-thema "Question" "Canonical" '("tag"))))
      (with-temp-buffer
        (org-mode)
        (gnosis-export--insert-thema (number-to-string id) "basic" "Question"
                                     nil "Canonical" "" '("tag") nil '("Alias"))
        (should-not (gnosis-save-thema (car (gnosis-export-parse-themata)))))
      (gnosis-sqlite-close gnosis-db)
      (setq gnosis-db (gnosis-sqlite-open gnosis-test--db-file))
      (with-temp-buffer
        (org-mode)
        (gnosis-export--insert-themata (list id))
        (should (equal '("Alias") (nth 8 (car (gnosis-export-parse-themata))))))
      (with-temp-buffer
        (org-mode)
        (gnosis-export--insert-thema (number-to-string id) "basic" "Question"
                                     nil "Canonical" "" '("tag"))
        (should-not (gnosis-save-thema (car (gnosis-export-parse-themata)))))
      (should-not (gnosis-get 'accepted-aliases 'themata `(= id ,id)))
      (should (equal '("Canonical") (gnosis-get 'answer 'themata `(= id ,id)))))))

(provide 'gnosis-test-aliases-codec)
;;; gnosis-test-aliases-codec.el ends here
