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

;; `print-secrets' is what stars these: nothing looks into them before the print.
(ert-deftest warm-restart-secrets-a-buffer-s-name-is-starred ()
  (warm-restart-secrets-tests--with
    (with-current-buffer buffer
      (rename-buffer (concat "wrs-" (warm-restart-secrets-tests--secret)))
      (setq default-directory (concat dir (warm-restart-secrets-tests--secret) "/")))
    (dolist (file (list (warm-restart-write) (plist-get (romacs-checkpoint-now) :file)))
      (should-not (string-search "UNIQUESECRET" (warm-restart-secrets-tests--bytes file)))
      (let ((records (plist-get (car (warm-restart--read file)) :buffers)))
        (should (cl-find (concat "wrs-" (make-string 12 ?*)) records :key (lambda (r) (plist-get r :name)) :test #'equal))))))

;; Two names that differ only in their secret are one name starred.
(ert-deftest warm-restart-secrets-names-starred-alike-lose-no-text ()
  (warm-restart-secrets-tests--with
    (let ((texts '("first text" "second text")) (names '("AAAA" "BBBB")) file)
      (cl-flet ((ours () (seq-filter (lambda (b) (string-prefix-p "wrs-twin-" (buffer-name b))) (buffer-list)))
                (discard (b) (with-current-buffer b (set-buffer-modified-p nil)) (kill-buffer b)))
        (unwind-protect
            (progn
              (cl-mapc (lambda (name text)
                         (with-current-buffer (generate-new-buffer "wrs-twin")
                           (text-mode) (insert text)
                           (rename-buffer (concat "wrs-twin-" (propertize name 'romacs-secret t)))))
                       names texts)
              (setq file (warm-restart-write))
              (mapc #'discard (ours))
              (warm-restart-restore-image file)
              (should (equal (sort (mapcar (lambda (b) (with-current-buffer b (buffer-string))) (ours)) #'string<) texts)))
          (mapc #'discard (ours)))))))

(ert-deftest warm-restart-secrets-a-file-visited-by-a-marked-name-comes-back ()
  ;; Its path pasted from a decrypted buffer is marked, and names a file all the same.
  (warm-restart-secrets-tests--with
    (let ((path (expand-file-name "plan.txt" dir)) visiting
          ;; Under HOME the name is abbreviated and expanded anew, without the mark.
          (abbreviated-home-dir "\\`\\'."))
      (write-region "on disk\n" nil path nil 'silent)
      (unwind-protect
          (progn
            (setq visiting (find-file-noselect (propertize path 'romacs-secret t)))
            (with-current-buffer visiting
              (should (warm-restart--secret-p buffer-file-name))
              (set-register ?p (copy-marker 3)))
            (let ((form (car (warm-restart--read (warm-restart-write)))))
              (should (cl-find path (plist-get form :buffers) :key (lambda (r) (plist-get r :file)) :test #'equal))
              (should (equal (alist-get ?p (plist-get form :registers)) (list 'file-query path 3))))
            (with-current-buffer visiting (goto-char (point-max)) (insert "typed"))
            (dolist (file (list (warm-restart-write) (plist-get (romacs-checkpoint-now) :file)))
              (should (cl-find path (plist-get (car (warm-restart--read file)) :buffers)
                               :key (lambda (r) (plist-get r :file)) :test #'equal))))
        (when visiting (with-current-buffer visiting (set-buffer-modified-p nil)) (kill-buffer visiting))))))

(ert-deftest warm-restart-secrets-what-else-marked-text-carries-is-left-out ()
  ;; org-crypt puts a checksum of the text on it, a link its address.
  (let ((value (list (propertize "UNIQUESECRET" 'romacs-secret t 'org-crypt-checksum "CHECKSUM"
                                 'htmlize-link '(:uri "UNIQUESECRET")))))
    (warm-restart-secrets-tests--with
      (with-current-buffer buffer
        (setq-local desktop-locals-to-save (append '(warm-restart-secrets-tests--local desktop-locals-to-save)
                                                   (default-value 'desktop-locals-to-save)))
        (setq-local warm-restart-secrets-tests--local value)
        (push (list 'apply #'ignore value) buffer-undo-list))
      (let ((warm-restart-image-part-functions (list (lambda () (cons 'wrs-part value)))))
        (dolist (file (list (warm-restart-write) (plist-get (romacs-checkpoint-now) :file)))
          (let ((bytes (warm-restart-secrets-tests--bytes file)))
            (should (string-search (make-string 12 ?*) bytes))
            (should-not (string-search "UNIQUESECRET" bytes))
            (should-not (string-search "CHECKSUM" bytes))))))))

;; Its stars are data, whatever its properties held.
(ert-deftest warm-restart-secrets-marked-text-with-a-marker-on-it-is-carried ()
  (warm-restart-secrets-tests--with
    (with-current-buffer buffer
      (let ((value (list "a" (propertize "UNIQUESECRET" 'romacs-secret t 'at (point-marker)))))
        (setq-local desktop-locals-to-save (append '(warm-restart-secrets-tests--local desktop-locals-to-save)
                                                   (default-value 'desktop-locals-to-save)))
        (setq-local warm-restart-secrets-tests--local value)
        (push (list 'apply #'ignore value) buffer-undo-list)))
    (dolist (file (list (warm-restart-write) (plist-get (romacs-checkpoint-now) :file)))
      (let ((record (cl-find "wrs-notes" (plist-get (car (warm-restart--read file)) :buffers)
                             :key (lambda (r) (plist-get r :name)) :test #'equal)))
        (should (equal (alist-get 'warm-restart-secrets-tests--local (plist-get record :locals)) (list "a" (make-string 12 ?*))))
        (should-not (plist-get record :undo-cut))))))

;; Whether text is secret is its own doing, never the current buffer's.
(ert-deftest warm-restart-secrets-no-alias-or-default-marks-text ()
  (warm-restart-secrets-tests--with
    (let ((data (list (propertize "OPENDATA" 'hidden t) (warm-restart-secrets-tests--secret)))
          (kill-ring (list (propertize "OPENKILL" 'hidden t))) (kill-ring-yank-pointer nil))
      (set-register ?o (propertize "OPENREGISTER" 'hidden t))
      (cl-flet ((locally () (setq-local char-property-alias-alist '((romacs-secret hidden)) default-text-properties '(romacs-secret t))))
        (with-current-buffer buffer
          (locally)
          (insert (propertize "OPENTEXT" 'hidden t))
          (setq-local desktop-locals-to-save (append '(warm-restart-secrets-tests--local desktop-locals-to-save)
                                                     (default-value 'desktop-locals-to-save)))
          (setq-local warm-restart-secrets-tests--local data)
          ;; With a marker on it, only its being a secret would make it data.
          (push (list 'apply #'ignore (propertize "OPENUNDO" 'hidden t 'at (point-marker))) buffer-undo-list))
        (dolist (from (list buffer (current-buffer)))
          (with-temp-buffer
            (when (eq from buffer) (locally))
            (should-not (romacs-secret-string-p (car data)))
            (should (romacs-secret-string-p (cadr data)))
            (should (equal (warm-restart-redacted (apply #'concat data)) (concat "OPENDATA" (make-string 12 ?*))))
            (dolist (file (list (warm-restart-write) (plist-get (romacs-checkpoint-now) :file)))
              (let* ((form (car (warm-restart--read file))) (bytes (warm-restart-secrets-tests--bytes file))
                     (record (cl-find "wrs-notes" (plist-get form :buffers) :key (lambda (r) (plist-get r :name)) :test #'equal)))
                (should-not (string-search "UNIQUESECRET" bytes))
                (should (string-search "typed notesOPENTEXT" bytes))
                (should (equal (alist-get 'warm-restart-secrets-tests--local (plist-get record :locals))
                               (list "OPENDATA" (make-string 12 ?*))))
                (should (plist-get record :undo-cut))
                (unless (plist-get form :checkpoint)
                  (should (equal (plist-get form :kill-ring) '("OPENKILL")))
                  (should (equal (alist-get ?o (plist-get form :registers)) "OPENREGISTER")))))))))))

(provide 'warm-restart-secrets-tests)
;;; warm-restart-secrets-tests.el ends here
