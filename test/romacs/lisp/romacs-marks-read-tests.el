;;; romacs-marks-read-tests.el --- Safe reviewed marks updates  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'cl-lib)
(require 'ert)
(require 'ert-x)
(require 'vc-change-marks)

(defmacro romacs-marks-read-tests--with-file (&rest body)
  (declare (indent 0))
  `(ert-with-temp-directory dir :suffix "-reviewed"
     (let ((file (expand-file-name "reviewed" dir))
           (vc-change-marks--cache (make-hash-table :test #'equal))
           (vc-change-marks-changed-functions nil))
       ,@body)))

(defun romacs-marks-read-tests--bytes (file)
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (buffer-string)))

(defun romacs-marks-read-tests--mark (marks)
  (vc-change-marks-set marks '("new" . "2") t))

(ert-deftest romacs-marks-read-invalid-input-is-display-only ()
  (dolist (text '("" "nil" "(:reviewed (" "(:reviewed nil :changes nil) ("
                  "(:reviewed ((a . 1) (b . 2)) :changes #<buffer x>)"
                  "(:other nil)" "(:reviewed ((a . 1) broken) :changes nil)"
                  "(:reviewed nil :changes ((\"topic\")))"))
    (romacs-marks-read-tests--with-file
      (with-temp-file file (insert text))
      (let ((before (romacs-marks-read-tests--bytes file))
            (called nil))
        (should (zerop (hash-table-count (plist-get (vc-change-marks-read file) :reviewed))))
        (let ((err (should-error (vc-change-marks-update file (lambda (_) (setq called t)))
                                 :type 'user-error)))
          (should (string-search file (error-message-string err))))
        (should-not called)
        (should (equal before (romacs-marks-read-tests--bytes file)))))))

(ert-deftest romacs-marks-read-io-error-preserves-file ()
  (romacs-marks-read-tests--with-file
    (with-temp-file file (insert "(:reviewed ((a . 1)) :changes nil)\n"))
    (let ((before (romacs-marks-read-tests--bytes file)))
      (cl-letf (((symbol-function 'insert-file-contents)
                 (lambda (&rest _) (signal 'file-error (list "Cannot read" file)))))
        (should (zerop (hash-table-count (plist-get (vc-change-marks-read file) :reviewed))))
        (should-error (vc-change-marks-update file #'romacs-marks-read-tests--mark)
                      :type 'file-error))
      (should-not (gethash file vc-change-marks--cache))
      (should (equal before (romacs-marks-read-tests--bytes file))))))

(ert-deftest romacs-marks-read-failed-rename-leaves-view-untouched ()
  (romacs-marks-read-tests--with-file
    (with-temp-file file (insert "(:reviewed ((a . 1)) :changes nil)\n"))
    (let ((before (romacs-marks-read-tests--bytes file))
          (view (vc-change-marks-read file)))
      (cl-letf (((symbol-function 'rename-file)
                 (lambda (&rest _) (signal 'file-error (list "Cannot rename" file)))))
        (should-error (vc-change-marks-update file #'romacs-marks-read-tests--mark)
                      :type 'file-error))
      (should (equal before (romacs-marks-read-tests--bytes file)))
      (should (eq view (vc-change-marks-read file)))
      (should-not (gethash '("new" . "2") (plist-get view :reviewed))))))

(ert-deftest romacs-marks-read-create-and-merge-despite-stale-cache ()
  (romacs-marks-read-tests--with-file
    (vc-change-marks-update file #'romacs-marks-read-tests--mark)
    (should (gethash '("new" . "2")
                     (plist-get (vc-change-marks-parse (romacs-marks-read-tests--bytes file))
                                :reviewed)))
    (with-temp-file file
      (insert "(:reviewed ((\"old\" . \"1\")) :changes ((\"topic\" \"id\" (\"old\" . \"1\"))))\n"))
    (setcar (gethash file vc-change-marks--cache) (vc-change-marks--time file))
    (vc-change-marks-update file #'romacs-marks-read-tests--mark)
    (clrhash vc-change-marks--cache)
    (let ((marks (vc-change-marks-read file)))
      (should (gethash '("new" . "2") (plist-get marks :reviewed)))
      (should (equal (vc-change-marks-progress marks "topic" "id") '(1 . 1))))))

(provide 'romacs-marks-read-tests)
;;; romacs-marks-read-tests.el ends here
