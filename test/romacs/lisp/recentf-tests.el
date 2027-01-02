;;; recentf-tests.el --- The list of recent files  -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'recentf)
(require 'romacs-test-selection)

(defmacro recentf-tests--with-list (files &rest body)
  "Evaluate BODY in the list of recent FILES, noting in `opened' what it opens."
  (declare (indent 1) (debug t))
  `(let* ((recentf-list ,files) (opened nil) (buffer nil)
          (recentf-menu-action (lambda (file) (push file opened)))
          (recentf-menu-filter nil))
     (ignore opened)
     (save-window-excursion
       (unwind-protect
           (progn (recentf-open-files) (setq buffer (current-buffer)) ,@body)
         (when (buffer-live-p buffer) (kill-buffer buffer))))))

(defun recentf-tests--shown ()
  "The ids of the rows listed, in order."
  (mapcar (lambda (row) (plist-get row :id)) (romacs-list-shown-rows)))

(defun recentf-tests--key (key)
  "Run what KEY runs here."
  (setq last-nonmenu-event nil)
  (call-interactively (key-binding (kbd key))))

(defconst recentf-tests--files
  (append (mapcar (lambda (n) (format "/tmp/first/%d.txt" n)) (number-sequence 1 10))
          '("/tmp/src/a.el" "/tmp/src/b.py" "/tmp/doc/c.el"))
  "More files than have a digit.")

(ert-deftest recentf-hides-url-passwords ()
  (let ((url "https://demo:invented@example.invalid/page"))
    (recentf-tests--with-list (list url)
      (should (string-search "example" (buffer-string)))
      (should-not (string-search "invented" (buffer-string)))
      (should (equal (recentf-tests--shown) (list url))))))

(ert-deftest recentf-list-opens-the-file-at-point-and-by-digit ()
  (recentf-tests--with-list recentf-tests--files
    (should (equal (recentf-tests--shown) recentf-tests--files))
    (recentf-tests--key "n")
    (recentf-tests--key "RET")
    (should (equal opened '("/tmp/first/2.txt")))
    (should-not (buffer-live-p buffer))
    (recentf-open-files)
    (recentf-tests--key "0")
    (should (equal (car opened) "/tmp/first/10.txt"))))

(ert-deftest recentf-list-names-each-digit-by-its-live-key ()
  (recentf-tests--with-list recentf-tests--files
    (should (string-match-p "\\`  1 .*1\\.txt" (buffer-substring (pos-bol) (pos-eol))))
    (let ((recentf-show-file-shortcuts-flag nil))
      (recentf-tests--key "g")
      (should-not (string-match-p "\\`  1 " (buffer-substring (pos-bol) (pos-eol)))))))

(ert-deftest recentf-list-marking-drops-the-selection ()
  "m goes on to the next file once it has drawn."
  (recentf-tests--with-list '("/tmp/alpha.el" "/tmp/beta.el")
    (romacs-test-select "alpha")
    (execute-kbd-macro "m")
    (should (equal (recentf--file) "/tmp/beta.el"))
    (should-not (romacs-test-copied))))

(ert-deftest recentf-list-removes-the-marked-files-else-the-one-at-point ()
  (recentf-tests--with-list recentf-tests--files
    (recentf-tests--key "m")
    (recentf-tests--key "m")
    (recentf-tests--key "p")
    (recentf-tests--key "u")
    (should (equal recentf--marked '("/tmp/first/1.txt")))
    (recentf-tests--key "d")
    (should (equal recentf-list (cdr recentf-tests--files)))
    (should (equal (recentf-tests--shown) recentf-list))
    (let ((file (plist-get (romacs-list-row) :id)))
      (recentf-tests--key "d")
      (should-not (member file recentf-list))
      (should (= (length recentf-list) (- (length recentf-tests--files) 2))))))

(ert-deftest recentf-list-of-given-files-loses-the-removed-ones ()
  (recentf-tests--with-list recentf-tests--files
    (let ((recentf-max-menu-items 11))
      (recentf-open-more-files)
      (should (equal (recentf-tests--shown) '("/tmp/src/b.py" "/tmp/doc/c.el")))
      (recentf-tests--key "d")
      (should (equal (recentf-tests--shown) '("/tmp/doc/c.el")))
      (should-not (member "/tmp/src/b.py" recentf-list))
      (kill-buffer))))

(ert-deftest recentf-list-groups-under-sub-menus-that-fold ()
  (recentf-tests--with-list recentf-tests--files
    (let* ((recentf-menu-filter #'recentf-arrange-by-dir) (first (seq-take recentf-tests--files 10)))
      (recentf-tests--key "g")
      (should (equal (nthcdr 10 (recentf-tests--shown))
                     '(("/tmp/src/") "/tmp/src/a.el" "/tmp/src/b.py" ("/tmp/doc/") "/tmp/doc/c.el")))
      (romacs-list-goto '("/tmp/src/"))
      (recentf-tests--key "TAB")
      (should (equal (recentf-tests--shown) (append first '(("/tmp/src/") ("/tmp/doc/") "/tmp/doc/c.el"))))
      (should (equal (plist-get (romacs-list-row) :id) '("/tmp/src/")))
      (recentf-tests--key "RET")
      (should (member "/tmp/src/a.el" (recentf-tests--shown)))
      (should-not opened))))

(ert-deftest recentf-list-filter-keeps-each-digit-with-its-file ()
  (recentf-tests--with-list (append recentf-tests--files '("/tmp/doc/Σημειώσεις.org"))
    (setq recentf--filter "ΣΗΜΕΙΏΣΕΙΣ")
    (recentf-tests--key "g")
    (should (equal (recentf-tests--shown) '("/tmp/doc/Σημειώσεις.org")))
    (setq recentf--filter "txt 3")
    (recentf-tests--key "g")
    (should (equal (recentf-tests--shown) '("/tmp/first/3.txt")))
    (should (string-match-p "\\`  3 " (buffer-string)))
    (setq recentf--filter "nowhere")
    (recentf-tests--key "g")
    (should (string-match-p "No recent file matches" (buffer-string)))
    (should-error (recentf-tests--key "RET") :type 'user-error)))

(ert-deftest recentf-list-drawn-anew-while-narrowed-is-whole-once ()
  (recentf-tests--with-list (copy-sequence recentf-tests--files)
    (dolist (key '("m" "g" "D"))
      (widen)
      (romacs-list-goto (nth 3 recentf-list))
      (narrow-to-region (pos-bol) (pos-bol 2))
      (cl-letf (((symbol-function 'y-or-n-p) #'always)) (recentf-tests--key key))
      (widen)
      (ert-info (key :prefix "After: ")
        (should (equal (recentf-tests--shown) recentf-list))))))

(ert-deftest recentf-mode-loads-no-view-library ()
  "Keeping the recent list loads nothing its view alone needs."
  (let ((out (with-temp-buffer
               (call-process (expand-file-name invocation-name invocation-directory) nil t nil "-Q" "--batch" "--eval"
                             (prin1-to-string
                              '(let ((before features))
                                 (require 'recentf)
                                 (setq recentf-save-file (make-temp-name "/tmp/recentf-tests-"))
                                 (recentf-mode 1)
                                 (setq kill-emacs-hook nil)
                                 (princ (format "new:%S" (seq-difference features before))))))
               (buffer-string))))
    (ert-info (out)
      (should (string-match "new:(\\(.*\\))" out))
      (let ((new (split-string (match-string 1 out))))
        (should (member "recentf" new))
        (should-not (seq-intersection new '("wid-edit" "tree-widget" "romacs-sections" "romacs-list-rows"
                                            "romacs-key-hint" "romacs-icons")))))))

;;; recentf-tests.el ends here
