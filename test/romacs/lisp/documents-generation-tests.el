;;; documents-generation-tests.el --- Replacing a viewed PDF  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'documents-test-fixture)

(ert-deftest documents-reload-rejects-late-draws-and-close-during-staging ()
  (documents-tests--with-pdf file
    (let ((buffer (find-file-noselect file))
          (documents--views nil) (next 10) freed)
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
                    (second (documents-make-generation file))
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
                (documents-show-generation buffer (documents-make-generation file))
                (documents--close)
                (documents--event (list 'romacs-document 13 'staged draw))
                (should-not documents--id)
                (should-not documents--views)
                (should (equal freed '(12 13 10 11))))))
        (when (buffer-live-p buffer) (kill-buffer buffer))))))


;;; documents-generation-tests.el ends here
