;;; gnosis-test-source-choice.el --- Optional source selection -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

(require 'ert)
(require 'gnosis-review-test-support)
(require 'gnosis-lecture)

(ert-deftest gnosis-source-collision-and-empty-selection ()
  (gnosis-test-with-db
    (let* ((file (expand-file-name "lecture.pdf" gnosis-dir))
           (citation (gnosis-lecture--citation file 2))
           (label (caar (gnosis-lecture-sources citation)))
           (buffer (generate-new-buffer " *source*"))
           opened)
      (unwind-protect
          (progn
            (gnosis-add-thema-fields "basic" "Question" nil '("Answer") citation
                                    nil 0 '("source") nil 101)
            (cl-letf (((symbol-function 'gnosis-study-topic-candidates)
                       (lambda (&rest _) (list (cons label "source"))))
                      ((symbol-function 'completing-read)
                       (lambda (_prompt candidates &rest _)
                         (should (= 2 (length (delete-dups (mapcar #'car candidates)))))
                         (caar candidates)))
                      ((symbol-function 'gnosis-nodes-goto-id)
                       (lambda (id) (setq opened id) (switch-to-buffer buffer))))
              (gnosis-view-linked-node 101)
              (should (equal opened "source"))
              (setq opened nil)
              (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "")))
                (should-error (gnosis-view-linked-node 101) :type 'user-error))
              (should-not opened)))
        (kill-buffer buffer)))))

(provide 'gnosis-test-source-choice)
;;; gnosis-test-source-choice.el ends here
