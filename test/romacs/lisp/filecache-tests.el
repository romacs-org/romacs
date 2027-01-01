;;; filecache-tests.el --- Adding to and deleting from the file cache -*- lexical-binding: t; -*-

;;; Commentary:
;; Adding many files checks all of them first and then adds them through an
;; index.  These tests hold that to adding the files one by one, and to the
;; cache as it is once the checks are over, whatever they let happen.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'filecache)

(defmacro filecache-tests--with-checks (on-check &rest body)
  "Run BODY with file checks that read no disk.
ON-CHECK is called with each name checked, and every file exists."
  (declare (indent 1))
  `(cl-letf (((symbol-function 'file-truename) #'identity)
             ((symbol-function 'file-exists-p)
              (lambda (file) (funcall ,on-check file) t)))
     (let ((inhibit-message t)
           (file-cache-ignore-case nil)
           (file-cache-alist nil))
       ,@body)))

(defun filecache-tests--add-one-by-one (files cache ignore-case)
  "Return CACHE with FILES added in turn, each looked up in the whole cache."
  (let ((cache (copy-tree cache)))
    (dolist (file files cache)
      (let* ((name (file-name-nondirectory file))
             (dir (file-name-directory file))
             (entry (assoc-string name cache ignore-case)))
        (cond ((null entry) (push (list name dir) cache))
              ((not (member dir (cdr entry)))
               (setcdr entry (cons dir (cdr entry)))))))))

(defun filecache-tests--files (n rng)
  "Return N random file names, many of them alike, using RNG."
  (cl-loop repeat n
           collect (concat (nth (cl-random 3 rng) '("/a/" "/b/" "/b/c/"))
                           (nth (cl-random 4 rng) '("x" "X" "é" "\x3fffe9"))
                           (number-to-string (cl-random 6 rng)))))

(ert-deftest filecache-bulk-add-matches-adding-one-by-one ()
  "Order, spelling, directories and the entries themselves stay the same."
  (let ((rng (cl-make-random-state 23))
        (checks 0))
    (filecache-tests--with-checks (lambda (_) (cl-incf checks))
      (dolist (ignore-case '(nil t))
        (dolist (size '(0 1 5 10 11 40))
          (dotimes (_ 15)
            (let* ((file-cache-ignore-case ignore-case)
                   ;; A name given twice, and a unibyte one, in the cache.
                   (cache (list (list "x1" "/old/") (list "x1" "/older/")
                                (list (unibyte-string 233 ?2) "/raw/")
                                (list "X3" "/old/" "/a/")))
                   (files (filecache-tests--files size rng))
                   (expected (filecache-tests--add-one-by-one
                              files cache ignore-case))
                   (file-cache-alist cache))
              (file-cache-add-file-list files)
              (should (equal file-cache-alist expected))
              ;; The old entries are changed in place.
              (should (eq (last file-cache-alist 4) cache)))))))
    (should (= checks (* 2 15 (+ 0 1 5 10 11 40))))))

(ert-deftest filecache-bulk-add-keeps-the-files-before-a-failure ()
  "An error or a quit at one file still adds those before it, and gets out."
  (dolist (size '(4 20))
    (dolist (condition '(error quit))
      (let ((files (cl-loop for i below size collect (format "/d/f%d" i)))
            (bad (format "/d/f%d" (- size 2))))
        (filecache-tests--with-checks
            (lambda (file) (when (equal file bad) (signal condition '("stop"))))
          (should (equal (condition-case err
                             (file-cache-add-file-list files)
                           ((error quit) err))
                         (list condition "stop")))
          (should (equal (nreverse (mapcar #'car file-cache-alist))
                         (cl-loop for i below (- size 2)
                                  collect (format "f%d" i)))))))))

(ert-deftest filecache-bulk-add-sees-changes-made-during-a-check ()
  "A turn let in by a file check can clear or fill the cache."
  (let ((files (cl-loop for i below 20 collect (format "/d/f%d" i))))
    (dolist (change '(clear fill))
      (filecache-tests--with-checks
          (lambda (file)
            (when (equal file "/d/f15")
              (if (eq change 'clear)
                  (file-cache-clear-cache)
                (push (list "f16" "/other/") file-cache-alist))))
        (setq file-cache-alist (list (list "f3" "/old/") (list "f17" "/old/")))
        (file-cache-add-file-list files)
        ;; Nothing went to an entry that had left the cache, and no name
        ;; has two entries.
        (should (= (length file-cache-alist) 20))
        (should (equal (cdr (assoc "f3" file-cache-alist))
                       (if (eq change 'clear) '("/d/") '("/d/" "/old/"))))
        (should (equal (cdr (assoc "f16" file-cache-alist))
                       (if (eq change 'clear) '("/d/") '("/d/" "/other/"))))))))

(ert-deftest filecache-bulk-add-looks-up-each-name-once ()
  "Adding to a full cache compares no name with every cached one."
  (let* ((lookups 0)
         (assoc-string (symbol-function 'assoc-string)))
    (cl-letf (((symbol-function 'assoc-string)
               (lambda (&rest args)
                 (cl-incf lookups)
                 (apply assoc-string args))))
      (filecache-tests--with-checks #'ignore
        (dolist (size '(100 400))
          (setq lookups 0)
          (file-cache-add-file-list
           (cl-loop for i below size collect (format "/%d/f%d" size i)))
          (should (= lookups 0)))
        (should (= (length file-cache-alist) 400))
        ;; The counter counts: one file is looked up in the list itself.
        (file-cache-add-file "/d/one")
        (should (= lookups 1))))))

(ert-deftest filecache-tree-and-program-output-are-filtered ()
  "Adding a tree, or the names a program wrote, leaves out unwanted files."
  (let* ((dir (file-name-as-directory (make-temp-file "filecache-" t)))
         (sub (file-name-as-directory (expand-file-name "sub" dir)))
         (inhibit-message t))
    (unwind-protect
        (progn
          (make-directory sub)
          (dolist (file '("one.el" "one.elc" "sub/one.el" "sub/two.o" "two.el~"))
            (write-region "" nil (expand-file-name file dir) nil 'silent))
          (let ((file-cache-alist nil)
                (true-dir (file-truename dir)))
            (file-cache-add-directory-recursively dir)
            (should (equal (mapcar #'car file-cache-alist) '("one.el")))
            (should (equal (sort (copy-sequence (cdar file-cache-alist))
                                 #'string<)
                           (list true-dir (concat true-dir "sub/"))))
            (setq file-cache-alist nil)
            (with-temp-buffer
              (insert dir "one.elc\n" dir "one.el\n" sub "one.el\n")
              (file-cache--add-from-buffer))
            (should (equal file-cache-alist
                           (list (list "one.el" (concat true-dir "sub/")
                                       true-dir))))))
      (delete-directory dir t))))

(ert-deftest filecache-delete-regexp-keeps-the-rest-in-order ()
  "Deleting by regexp removes the entries whose own name matches."
  (let ((cache '(("a.el" "/1/") ("B.EL" "/2/") ("c.o" "/3/") ("d.el" "/4/"))))
    (dolist (case '((t "\\.el\\'" ("c.o"))
                    (nil "\\.el\\'" ("B.EL" "c.o"))
                    (t "nothing" ("a.el" "B.EL" "c.o" "d.el"))
                    (t "" nil)))
      (let ((case-fold-search (nth 0 case))
            (file-cache-alist (copy-tree cache)))
        (should-not (file-cache-delete-file-regexp (nth 1 case)))
        (should (equal (mapcar #'car file-cache-alist) (nth 2 case)))))
    ;; Names that differ in case, cached before the option was set.
    (let ((file-cache-ignore-case t)
          (case-fold-search nil)
          (file-cache-alist (list (list "Foo" "/1/") (list "foo" "/2/"))))
      (file-cache-delete-file-regexp "\\`foo\\'")
      (should (equal file-cache-alist '(("Foo" "/1/")))))
    (let ((file-cache-alist cache))
      (should-error (file-cache-delete-file-regexp "\\(") :type 'invalid-regexp)
      (should (eq file-cache-alist cache)))))

(provide 'filecache-tests)

;;; filecache-tests.el ends here
