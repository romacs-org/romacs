;;; documents-generation-tests.el --- Replacing a viewed PDF  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'documents-test-fixture)

(ert-deftest documents-reload-rejects-late-draws-and-close-during-staging ()
  (documents-tests--with-pdf file
    (let ((buffer (find-file-noselect file))
          (documents--views nil) (next 10) freed
          (documents--accepted (make-hash-table :test 'equal)))
      (unwind-protect
          (with-current-buffer buffer
            (cl-letf (((symbol-function 'romacs-document--create) (lambda (&rest _) (cl-incf next)))
                      ((symbol-function 'romacs-document--stage) #'ignore)
                      ((symbol-function 'romacs-document--publish) #'ignore)
                      ((symbol-function 'romacs-document--marks) #'ignore)
                      ((symbol-function 'romacs-surface-destroy) (lambda (id) (push id freed))))
              (setq documents--id 10 documents--pages 3 documents--size '(600 . 800))
              (documents--draw)
              (let ((first (documents-make-generation file))
                    (second (documents-make-generation file :paper "/paper"))
                    (draw '(:revision 1 :pages 3 :page 2 :top 10)))
                (documents-show-generation buffer first)
                (documents-show-generation buffer second)
                (should-error (documents-show-generation buffer first) :type 'user-error)
                (documents--event (list 'romacs-document 11 'staged draw))
                (should (= 10 documents--id))
                (documents--event (list 'romacs-document 12 'staged draw))
                (should (eq second (documents-generation)))
                (should (equal '(2 . 10) (documents--place)))
                (should (equal freed '(11)))
                (documents--event '(romacs-document 12 presented nil))
                (should (equal freed '(10 11)))
                (documents-show-generation buffer (documents-make-generation file :paper "/paper"))
                (documents--event '(romacs-document 13 failed (:error "upload failed")))
                (should (eq second (documents-generation)))
                (should-not documents--candidate)
                (documents-show-generation buffer (documents-make-generation file :paper "/paper"))
                (documents--close)
                (documents--event (list 'romacs-document 14 'staged draw))
                (should-not documents--id)
                (should-not documents--views)
                (should (eq second (documents-accepted-generation "/paper" file)))
                (should (equal freed '(12 14 13 10 11))))))
        (when (buffer-live-p buffer) (kill-buffer buffer))))))

(ert-deftest documents-revert-rejects-truncation-and-reads-the-displayed-generation ()
  (documents-tests--with-pdf file
    (let ((buffer (find-file-noselect file))
          (copy (concat file ".copy")))
      (unwind-protect
          (with-current-buffer buffer
            (setq documents--generation (documents-make-generation file)
                  documents--id 23 documents--size '(600 . 800) documents--pages 3 documents--problem nil)
            (documents--draw)
            (let ((before (visited-file-modtime))
                  (identity (documents-store-identity file)))
              (with-temp-file file (insert "%PDF-1.7\n"))
              (should-error (revert-buffer t t) :type 'document-error)
              (should (= documents--id 23))
              (should (equal before (visited-file-modtime)))
              (should (equal (get-text-property 1 'display) '(surface :id 23 :width 600 :height 800)))
              (should (string-search "Third page" (documents-query '(text 3))))
              (should (equal '(2) (documents-query-file file '(search-pages 1 3 "kidney"))))
              (documents-save-copy copy)
              (should (equal identity (documents-store-identity copy)))
              (documents--identify)
              (should (equal identity documents--identity))))
        (with-current-buffer buffer (setq documents--id nil))
        (kill-buffer buffer)))))

;;; documents-generation-tests.el ends here
