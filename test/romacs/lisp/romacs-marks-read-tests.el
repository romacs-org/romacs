;;; romacs-marks-read-tests.el --- Safe reviewed marks updates  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'cl-lib)
(require 'ert)
(require 'ert-x)
(require 'vc-change-marks)

(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (cl-letf (((symbol-function 'ert-set-test) #'ignore))
    (require 'vc-change-marks-tests)))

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

;; Making the temporary file can let another turn run: its mark is kept.
(ert-deftest romacs-marks-read-keeps-a-mark-made-during-a-write ()
  (romacs-marks-read-tests--with-file
    (let ((make (symbol-function 'make-temp-file)) (nested nil))
      (cl-letf (((symbol-function 'make-temp-file)
                 (lambda (&rest args)
                   (unless nested
                     (setq nested t)
                     (vc-change-marks-update file (lambda (marks) (vc-change-marks-set marks '("peer" . "1") t))))
                   (apply make args))))
        (vc-change-marks-update file #'romacs-marks-read-tests--mark)))
    (clrhash vc-change-marks--cache)
    (should (= 2 (hash-table-count (plist-get (vc-change-marks-read file) :reviewed))))))

;; Asking the file's time can let another turn read or publish the marks, or quit.
(ert-deftest romacs-marks-read-around-a-publish-shares-its-table ()
  (dolist (case '(read-during-publish publish-during-read quit-in-publish))
    (romacs-marks-read-tests--with-file
      (with-temp-file file (insert "(:reviewed ((a . 1)) :changes nil)\n"))
      (let* ((view (vc-change-marks-read file)) (table (plist-get view :reviewed))
             (time (symbol-function 'vc-change-marks--time)) (nested nil)
             (update (lambda () (vc-change-marks-update file #'romacs-marks-read-tests--mark))))
        (cl-letf (((symbol-function 'vc-change-marks--time)
                   (lambda (path)
                     (let ((asked (funcall time path)))
                       (unless nested
                         (setq nested t)
                         (pcase case
                           ('read-during-publish (vc-change-marks-read path))
                           ('publish-during-read (sleep-for 0.01) (funcall update))
                           ('quit-in-publish (signal 'quit nil))))
                       asked))))
          (pcase case
            ('publish-during-read (vc-change-marks-read file))
            ('quit-in-publish (should (condition-case nil (progn (funcall update) nil) (quit t))))
            (_ (funcall update))))
        (should nested)
        (should (eq (plist-get (vc-change-marks-read file) :reviewed) table))
        (should (gethash '("new" . "2") table))
        (vc-change-marks-update file (lambda (marks) (vc-change-marks-set marks '("new" . "2") nil)))
        (should-not (gethash '("new" . "2") table))))))

;; The file was missing when its time was asked, and there when it was read.
(ert-deftest romacs-marks-read-while-the-file-is-made-keeps-its-marks ()
  (romacs-marks-read-tests--with-file
    (let* ((table (plist-get (vc-change-marks-read file) :reviewed))
           (time (symbol-function 'vc-change-marks--time)) (nested nil))
      (cl-letf (((symbol-function 'vc-change-marks--time)
                 (lambda (path)
                   (prog1 (funcall time path)
                     (unless nested
                       (setq nested t)
                       (vc-change-marks-update file #'romacs-marks-read-tests--mark))))))
        (setcar (gethash file vc-change-marks--cache) 'stale)
        (should (eq (plist-get (vc-change-marks-read file) :reviewed) table)))
      (should nested)
      (should (gethash '("new" . "2") table)))))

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

(ert-deftest romacs-marks-read-reopening-with-truncated-progress ()
  (vc-change-marks-tests--with-repo
    (let ((tree (expand-file-name "feat" scratch)))
      (vc-change-marks-tests--git root "worktree" "add" "-q" "-b" "feat" tree)
      (vc-change-marks-tests--commit tree "c.txt" "c\n" "feature c")
      (let* ((review (vc-change-marks-tests--review root))
             (id (list 'worktree tree))
             (view (vc-change-marks-tests--opened review id))
             (file (vc-change-marks-file 'Git root))
             (broken "(:reviewed ((\"c.txt\" . \"1\""))
        (write-region broken nil file nil 'silent)
        (clrhash vc-change-marks--cache)
        (should (eq view (vc-change-marks-tests--opened review id)))
        (should-error (vc-change-marks-tests--mark view "c.txt") :type 'user-error)
        (should (equal broken (romacs-marks-read-tests--bytes file)))))))

(ert-deftest romacs-marks-read-open-views-share-successful-toggles ()
  (dolist (existing '(nil t))
    (vc-change-marks-tests--with-repo
      (when existing
        (vc-change-marks-update (vc-change-marks-file 'Git root) #'romacs-marks-read-tests--mark))
      (let ((first (vc-change-marks-tests--view root "HEAD~1" "HEAD"))
            (second (vc-change-marks-tests--view root "HEAD~1" "main")))
        (vc-change-marks-tests--mark first "a.txt")
        (with-current-buffer second
          (goto-char (point-min))
          (vc-change-next-unreviewed)
          (should (equal (plist-get (romacs-section-data (vc-change--entry-at-point)) :file)
                         "b.txt")))
        (vc-change-marks-tests--mark second "a.txt")
        (should-not (vc-change-marks-tests--reviewed first))))))

(provide 'romacs-marks-read-tests)
;;; romacs-marks-read-tests.el ends here
