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
     (let ((before (with-temp-buffer (insert-file-contents image-dired-tags-db-file) (buffer-string))))
       (when (equal key "C-c C-k") (insert "never "))
       (image-dired-edit-tests--key key)
       (should (equal before (with-temp-buffer (insert-file-contents image-dired-tags-db-file) (buffer-string))))))))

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

;;; image-dired-edit-tests.el ends here
