;;; image-dired-edit-tests.el --- Editing images' comments and tags  -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'image-dired)

(defmacro image-dired-edit-tests--with-form (&rest body)
  "Evaluate BODY in the form for a.jpg, with a comment and two tags, and b.jpg."
  (declare (debug t))
  `(let* ((dir (make-temp-file "image-dired-edit-" t))
          (image-dired-dir dir) (image-dired-tags-db-file (expand-file-name "db" dir))
          (make-backup-files nil)
          (a (expand-file-name "a.jpg" dir)) (b (expand-file-name "b.jpg" dir)))
     (unwind-protect
         (save-window-excursion
           (image-dired-write-comments (list (cons a "a cat")))
           (image-dired-write-tags (list (cons a "pet") (cons a "c++")))
           (cl-letf (((symbol-function 'dired-get-marked-files) (lambda (&rest _) (list a b))))
             (image-dired-dired-edit-comment-and-tags))
           ,@body)
       (when-let* ((form (get-buffer "*Image-Dired Edit Meta Data*"))) (kill-buffer form))
       (delete-directory dir t))))

(defun image-dired-edit-tests--key (key)
  "Run what KEY runs here."
  (call-interactively (key-binding (kbd key))))

(defun image-dired-edit-tests--tags (file)
  "FILE's tags in the database."
  (remove "" (image-dired-list-tags file)))

(defun image-dired-edit-tests--database ()
  "Return the database bytes without decoding them."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally image-dired-tags-db-file)
    (buffer-string)))

(ert-deftest image-dired-metadata-rejects-unrepresentable-filenames-before-writing ()
  (image-dired-edit-tests--with-form
   (let ((before (image-dired-edit-tests--database)))
     (dolist (file (list (concat b ";extra") (concat b "\nextra")))
       (should-error (image-dired-write-comments (list (cons a "changed") (cons file "new")))
                     :type 'user-error)
       (should-error (image-dired-remove-tag (list a file) "pet") :type 'user-error)
       (should (equal before (image-dired-edit-tests--database)))))))

(ert-deftest image-dired-metadata-rejects-ambiguous-tags ()
  (image-dired-edit-tests--with-form
   (let ((before (image-dired-edit-tests--database)))
     (dolist (tags '("comment:blue" "sky;comment:blue" "sky;sea\nblue"))
       (should-error (image-dired-write-tags (list (cons a "new") (cons b tags)))
                     :type 'user-error)
       (should (equal before (image-dired-edit-tests--database)))))))

(ert-deftest image-dired-metadata-rejects-comment-delimiters ()
  (image-dired-edit-tests--with-form
   (let ((before (image-dired-edit-tests--database)))
     (dolist (comment '("sky;blue" "sky\nblue"))
       (should-error (image-dired-write-comments (list (cons a comment))) :type 'user-error)
       (should (equal before (image-dired-edit-tests--database)))))))

(ert-deftest image-dired-metadata-clearing-a-comment-cannot-promote-a-tag ()
  (image-dired-edit-tests--with-form
   (write-region (concat b ";comment:old;comment:blue\n") nil image-dired-tags-db-file t 'silent)
   (let ((before (image-dired-edit-tests--database)))
     (should-error (image-dired-write-comments (list (cons a "new") (cons b "")))
                   :type 'user-error)
     (should (equal before (image-dired-edit-tests--database))))))

(ert-deftest image-dired-metadata-reads-and-updates-the-first-duplicate ()
  (image-dired-edit-tests--with-form
   (let ((duplicate (concat a ";comment:second;other\n")))
     (write-region duplicate nil image-dired-tags-db-file t 'silent)
     (should (equal (image-dired-get-comment a) "a cat"))
     (image-dired-write-comments (list (cons a "first")))
     (should (equal (image-dired-get-comment a) "first"))
     (should (equal (image-dired-edit-tests--database)
                    (concat a ";comment:first;pet;c++\n" duplicate))))))

(ert-deftest image-dired-metadata-clearing-comments-keeps-only-tagged-rows ()
  (image-dired-edit-tests--with-form
   (image-dired-write-comments (list (cons b "only comment")))
   (image-dired-write-comments (list (cons a "") (cons b "")))
   (should-not (image-dired-get-comment a))
   (should-not (image-dired-get-comment b))
   (should (equal (image-dired-edit-tests--database) (concat a ";pet;c++\n")))))

(ert-deftest image-dired-metadata-matches-whole-filenames ()
  (image-dired-edit-tests--with-form
   (let ((short (string-remove-suffix ".jpg" a)))
     (image-dired-write-tags (list (cons short "sea")))
     (image-dired-write-comments (list (cons short "beach")))
     (should (equal (image-dired-get-comment a) "a cat"))
     (should (equal (image-dired-edit-tests--tags a) '("pet" "c++")))
     (should (equal (image-dired-get-comment short) "beach"))
     (should (equal (image-dired-edit-tests--tags short) '("sea"))))))

(ert-deftest image-dired-metadata-reads-exact-case-and-boundaries ()
  (image-dired-edit-tests--with-form
   (let ((case-fold-search t))
     (should-not (image-dired-get-comment (string-remove-suffix ".jpg" a)))
     (should-not (image-dired-edit-tests--tags (string-remove-suffix ".jpg" a))))))

(ert-deftest image-dired-metadata-distinguishes-case ()
  (image-dired-edit-tests--with-form
   (let ((case-fold-search t))
     (should-not (image-dired-edit-tests--tags (upcase a)))
     (image-dired-write-comments (list (cons (upcase a) "another")))
     (should (equal (image-dired-get-comment a) "a cat"))
     (should (equal (image-dired-get-comment (upcase a)) "another")))))

(ert-deftest image-dired-metadata-adds-and-removes-whole-tags ()
  (image-dired-edit-tests--with-form
   (image-dired-write-tags (list (cons a "cathedral;Cat") (cons a "cat") (cons b "cat")))
   (should (equal (image-dired-edit-tests--tags a) '("pet" "c++" "cathedral" "Cat" "cat")))
   (image-dired-remove-tag (list a b) "cat")
   (should (equal (image-dired-edit-tests--tags a) '("pet" "c++" "cathedral" "Cat")))
   (should-not (image-dired-edit-tests--tags b))
   (should (equal (image-dired-edit-tests--database)
                  (concat a ";comment:a cat;pet;c++;cathedral;Cat\n")))))

(defun image-dired-edit-tests--io (operation)
  "Count database reads and saves made by OPERATION."
  (let ((read-file (symbol-function 'insert-file-contents))
        (save (symbol-function 'save-buffer)) (reads 0) (saves 0))
    (cl-letf (((symbol-function 'insert-file-contents)
               (lambda (path &rest args)
                 (when (equal path image-dired-tags-db-file) (cl-incf reads))
                 (apply read-file path args)))
              ((symbol-function 'save-buffer)
               (lambda (&rest args)
                 (when (equal buffer-file-name image-dired-tags-db-file) (cl-incf saves))
                 (apply save args))))
      (funcall operation))
    (list reads saves)))

(ert-deftest image-dired-metadata-first-write-saves-once ()
  (let* ((dir (make-temp-file "image-dired-first-" t))
         (parent (expand-file-name "private" dir))
         (image-dired-tags-db-file (expand-file-name "db" parent)))
    (unwind-protect
        (progn
          (should-not (file-exists-p image-dired-tags-db-file))
          (should (equal (image-dired-edit-tests--io
                          (lambda () (image-dired-write-tags '(("photo.jpg" . "sky;sea")))))
                         '(0 1)))
          (should (equal (image-dired-edit-tests--database) "photo.jpg;sky;sea\n"))
          (should (= (file-modes parent) #o700))
          (should (= (file-modes image-dired-tags-db-file) #o600)))
      (delete-directory dir t))))

(ert-deftest image-dired-metadata-one-read-per-display-and-form ()
  (image-dired-edit-tests--with-form
   (image-dired-edit-cancel)
   (let ((image-dired-thumbnail-buffer (generate-new-buffer " thumbnails"))
         (image-dired-line-up-method 'none))
     (unwind-protect
         (dolist (n '(4 8))
           (let ((files (cons a (cl-loop for i from 1 below n
                                         collect (expand-file-name (format "%d.jpg" i) dir)))))
             (cl-letf (((symbol-function 'dired-get-marked-files) (lambda (&rest _) files))
                       ((symbol-function 'image-dired-create-thumb) #'ignore)
                       ((symbol-function 'image-dired-insert-image) (lambda (&rest _) (insert "x"))))
               (should (equal (image-dired-edit-tests--io #'image-dired-display-thumbs) '(1 0)))
               (with-current-buffer image-dired-thumbnail-buffer
                 (should (equal (get-text-property 1 'comment) "a cat"))
                 (should (= (buffer-size) n)))
               (should (equal (image-dired-edit-tests--io #'image-dired-dired-edit-comment-and-tags) '(1 0)))
               (should (= (length (image-dired-edit--fields)) (* 2 n)))
               (image-dired-edit-cancel))))
       (kill-buffer image-dired-thumbnail-buffer)))))

(ert-deftest image-dired-marked-thumbnails-share-a-tag-update ()
  (image-dired-edit-tests--with-form
   (with-temp-buffer
     (let ((image-dired-thumbnail-buffer (current-buffer)))
       (dolist (file (list a b)) (insert (propertize "x" 'original-file-name file) " "))
       (cl-letf (((symbol-function 'image-dired-thumb-file-marked-p) (lambda () t))
                 ((symbol-function 'completing-read) (lambda (&rest _) "cat;dog")))
         (should (equal (image-dired-edit-tests--io #'image-dired-tag-thumbnail) '(1 1)))
         (should (equal (get-text-property 1 'tags) '("pet" "c++" "cat" "dog")))
         (should (equal (get-text-property 3 'tags) '("cat" "dog"))))))))

(ert-deftest image-dired-edit-commits-all-fields-together ()
  (image-dired-edit-tests--with-form
   (image-dired-write-tags (list (cons "other" "left") (cons b "keep") (cons "last" "right")))
   (insert "new ")
   (image-dired-edit-next)
   (delete-region (point) (pos-eol))
   (insert "dog")
   (image-dired-edit-next)
   (insert "sea")
   (should (equal (image-dired-edit-tests--io #'image-dired-edit-save) '(1 1)))
   (should (equal (image-dired-edit-tests--tags a) '("dog")))
   (should (equal (image-dired-get-comment b) "sea"))
   (should (equal (image-dired-edit-tests--database)
                  (concat a ";comment:new a cat;dog\nother;left\n" b ";comment:sea;keep\nlast;right\n")))))

(ert-deftest image-dired-edit-saves-what-changed-and-only-that ()
  (image-dired-edit-tests--with-form
   (should (looking-at-p "a cat$"))
   (delete-region (point) (pos-eol))
   (insert "a dog;\nasleep")
   (image-dired-edit-tests--key "TAB")
   (should (looking-at-p "pet,c\\+\\+$"))
   (delete-region (point) (pos-eol))
   (insert "pet, dog")
   (image-dired-edit-tests--key "RET")
   (image-dired-edit-tests--key "RET")
   (insert "sea")
   (image-dired-edit-tests--key "C-c C-c")
   (should (equal (image-dired-get-comment a) "a dog asleep"))
   (should (equal (sort (image-dired-edit-tests--tags a) #'string<) '("dog" "pet")))
   (should (equal (image-dired-edit-tests--tags b) '("sea")))
   (should-not (image-dired-get-comment b))
   (should-not (get-buffer "*Image-Dired Edit Meta Data*"))))

(ert-deftest image-dired-edit-cancel-and-an-untouched-form-write-nothing ()
  (dolist (key '("C-c C-k" "C-c C-c"))
    (image-dired-edit-tests--with-form
     (let ((before (image-dired-edit-tests--database)))
       (when (equal key "C-c C-k") (insert "never "))
       (image-dired-edit-tests--key key)
       (should (equal before (image-dired-edit-tests--database)))))))

(ert-deftest image-dired-edit-takes-text-in-its-fields-alone ()
  (image-dired-edit-tests--with-form
   (should (= (length (image-dired-edit--fields)) 4))
   (dotimes (n 4)
     (goto-char (aref (vconcat (image-dired-edit--fields)) n)) (insert "x")
     (goto-char (pos-eol)) (insert "y")
     (should-error (delete-char 1) :type 'text-read-only)
     (goto-char (pos-bol))
     (should-error (insert "z") :type 'text-read-only))
   (dolist (end (list (point-min) (point-max)))
     (goto-char end)
     (should-error (insert "z") :type 'text-read-only))
   (image-dired-edit-tests--key "<backtab>")
   (should (looking-at-p "xy$"))))

(ert-deftest image-dired-edit-saves-what-is-outside-a-narrowing ()
  (image-dired-edit-tests--with-form
   (insert "one ")
   (image-dired-edit-tests--key "TAB")
   (image-dired-edit-tests--key "TAB")
   (insert "two")
   (narrow-to-region (pos-bol) (pos-bol 2))
   (image-dired-edit-tests--key "C-c C-c")
   (should (equal (image-dired-get-comment a) "one a cat"))
   (should (equal (image-dired-get-comment b) "two"))))

(ert-deftest image-dired-refresh-reads-each-source-without-per-thumb-search ()
  (let* ((dir (make-temp-file "thumb-marks-" t))
         (image-dired-thumbnail-buffer (generate-new-buffer " thumbnails"))
         (image-dired-thumb-visible-marks t)
         (dired-marker-char ?+) (dired-del-marker ?!)
         (search (symbol-function 'dired-goto-file)) (searches 0) sources)
    (unwind-protect
        (with-current-buffer image-dired-thumbnail-buffer
          (dolist (name '("a" "b"))
            (let* ((subdir (expand-file-name name dir))
                   (file (expand-file-name "same.jpg" subdir)))
              (make-directory subdir)
              (write-region "" nil file nil 'silent)
              (push (dired-noselect subdir) sources)
              (with-current-buffer (car sources)
                (should (dired-goto-file file))
                (if (equal name "a") (dired-mark 1) (dired-flag-file-deletion 1)))
              (insert (propertize "x" 'original-file-name file 'associated-dired-buffer (car sources)) " ")))
          (cl-letf (((symbol-function 'dired-goto-file)
                     (lambda (path) (setq searches (1+ searches)) (funcall search path))))
            (image-dired--thumb-update-marks)
            (should (memq 'image-dired-thumb-mark (ensure-list (get-text-property 1 'face))))
            (should (memq 'image-dired-thumb-flagged (ensure-list (get-text-property 3 'face))))
            (dolist (source sources) (with-current-buffer source (dired-unmark-all-marks)))
            (image-dired--thumb-update-marks)
            (should-not (get-text-property 1 'face))
            (should-not (get-text-property 3 'face))
            (should (zerop searches))))
      (mapc #'kill-buffer sources)
      (kill-buffer image-dired-thumbnail-buffer)
      (delete-directory dir t))))

;;; image-dired-edit-tests.el ends here
