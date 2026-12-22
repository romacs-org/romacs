;;; warm-restart-secrets-tests.el --- No secret reaches an image -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Text marked `romacs-secret' is starred wherever data that is carried
;; can hold it, and what holds it here stays as it is.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'warm-restart)

(defvar warm-restart-secrets-tests--local nil "A package's data, carried with its buffer.")

(defun warm-restart-secrets-tests--secret () (propertize "UNIQUESECRET" 'romacs-secret t))

(defun warm-restart-secrets-tests--holders ()
  "A secret in each container an image carries, as (NAME . VALUE)."
  (let ((secret #'warm-restart-secrets-tests--secret))
    (list (cons 'list (list "a" (funcall secret) 'b))
          (cons 'pair (cons "a" (funcall secret)))
          (cons 'vector (vector "a" (vector (funcall secret))))
          (cons 'table-value (let ((table (make-hash-table :test #'equal))) (puthash "k" (list (funcall secret)) table) table))
          (cons 'table-key (let ((table (make-hash-table :test #'equal))) (puthash (funcall secret) "v" table) table))
          (cons 'property (propertize "a" 'hint (vector (funcall secret)))))))

(defmacro warm-restart-secrets-tests--with (&rest body)
  (declare (indent 0))
  `(let* ((dir (file-name-as-directory (make-temp-file "romacs-wr-secrets-" t)))
          (warm-restart-directory (expand-file-name "images/" dir))
          (romacs-checkpoint-directory (expand-file-name "checkpoints/" dir))
          (romacs-checkpoint--owner-pid nil) (romacs-checkpoint--file nil)
          (romacs-checkpoint--last-signature nil) (romacs-checkpoint--last-ids nil)
          (register-alist nil) (warm-restart-image-part-functions nil)
          (buffer (generate-new-buffer "wrs-notes")))
     (unwind-protect
         (progn (with-current-buffer buffer (text-mode) (buffer-enable-undo) (insert "typed notes"))
                ,@body)
       (with-current-buffer buffer (set-buffer-modified-p nil))
       (kill-buffer buffer)
       (delete-directory dir t))))

(defun warm-restart-secrets-tests--bytes (file)
  (with-temp-buffer (insert-file-contents-literally file) (buffer-string)))

(ert-deftest warm-restart-secrets-in-any-container-are-starred ()
  (pcase-dolist (`(,name . ,value) (warm-restart-secrets-tests--holders))
    (ert-info ((format "%s" name))
      (let ((before (prin1-to-string value)))
        (warm-restart-secrets-tests--with
          (set-register ?a value)
          (with-current-buffer buffer
            (setq-local desktop-locals-to-save (append '(warm-restart-secrets-tests--local desktop-locals-to-save)
                                                       (default-value 'desktop-locals-to-save)))
            (setq-local warm-restart-secrets-tests--local value)
            (push (list 'apply #'ignore value) buffer-undo-list)
            (push (cons nil (list 'hint value 1 5)) buffer-undo-list))
          (let ((warm-restart-image-part-functions (list (lambda () (cons 'wrs-part value)))))
            (dolist (file (list (warm-restart-write) (plist-get (romacs-checkpoint-now) :file)))
              (should-not (string-search "UNIQUESECRET" (warm-restart-secrets-tests--bytes file)))
              ;; Carried, but for its secret.
              (let* ((form (car (warm-restart--read file)))
                     (record (cl-find "wrs-notes" (plist-get form :buffers)
                                      :key (lambda (r) (plist-get r :name)) :test #'equal)))
                (should (assq 'warm-restart-secrets-tests--local (plist-get record :locals)))
                (unless (plist-get form :checkpoint)
                  (should (assq ?a (plist-get form :registers)))
                  (should (assq 'wrs-part (plist-get form :parts))))))))
        (should (equal (prin1-to-string value) before))))))

(ert-deftest warm-restart-secrets-a-circular-register-is-carried ()
  (warm-restart-secrets-tests--with
    (let ((ring (list 1 (warm-restart-secrets-tests--secret))))
      (setcdr (cdr ring) ring)
      (set-register ?c ring)
      (let ((carried (alist-get ?c (plist-get (car (warm-restart--read (warm-restart-write))) :registers))))
        (should (equal (list (nth 0 carried) (nth 1 carried)) (list 1 (make-string 12 ?*))))
        (should (eq (nthcdr 2 carried) carried))))))

(ert-deftest warm-restart-secrets-in-circular-data-are-starred ()
  (let* ((secret (warm-restart-secrets-tests--secret)) (shared (vector secret "b"))
         (ring (list "a" shared shared)))
    (setcdr (last ring) ring)
    (aset shared 1 ring)
    (dolist (keep '(nil t))
      (let ((copy (warm-restart--strip ring keep)))
        (should (equal (aref (nth 1 copy) 0) (make-string 12 ?*)))
        (should (eq (nth 1 copy) (nth 2 copy)))
        (should (eq (nthcdr 3 copy) copy))
        (should (eq (aref (nth 1 copy) 1) copy))))
    (should (equal-including-properties (aref shared 0) (warm-restart-secrets-tests--secret)))))

(ert-deftest warm-restart-secrets-data-without-one-is-not-copied ()
  (let ((value (list "a" (vector 1 (propertize "b" 'face 'bold)) (make-hash-table))))
    (should (eq (warm-restart--strip value t) value)))
  ;; A register's strings lose their properties all the same.
  (should (equal-including-properties (warm-restart--strip (vector (propertize "b" 'face 'bold))) ["b"])))

(provide 'warm-restart-secrets-tests)
;;; warm-restart-secrets-tests.el ends here
