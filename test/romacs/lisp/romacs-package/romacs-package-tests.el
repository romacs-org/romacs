;;; romacs-package-tests.el --- GNU's installer, off the main VM  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Against GNU's own package-resources archive, so no network.

;;; Code:

(require 'ert)
(require 'romacs-package)

(defconst romacs-package-tests--archive
  (expand-file-name "../../../../test/gnu/test/lisp/emacs-lisp/package-resources/"
                    (file-name-directory (or load-file-name buffer-file-name))))

(defmacro romacs-package-tests--with-archive (&rest body)
  "Run BODY with a private package directory and GNU's test archive."
  (declare (indent 0))
  `(let* ((package-user-dir (make-temp-file "romacs-package-" t))
          (package-gnupghome-dir (expand-file-name "gnupg" package-user-dir))
          (package-archives `(("test" . ,romacs-package-tests--archive)))
          (package-check-signature nil)
          (package-selected-packages nil)
          (package-alist nil)
          (package-activated-list nil)
          (package-archive-contents nil)
          (load-path load-path))
     (unwind-protect
         (progn (package-refresh-contents) (package-read-all-archive-contents) ,@body)
       (delete-directory package-user-dir t))))

(defun romacs-package-tests--elc-files ()
  (directory-files-recursively package-user-dir "\\.elc\\'"))

(ert-deftest romacs-package-installs-with-gnus-code-and-compiles-nothing ()
  (romacs-package-tests--with-archive
    (package-install 'simple-single)
    (should (package-installed-p 'simple-single))
    (should (require 'simple-single nil t))
    (should-not (romacs-package-tests--elc-files))))

(ert-deftest romacs-package-saves-selected-beside-the-packages ()
  (romacs-package-tests--with-archive
    (package-install 'simple-single)
    (should (memq 'simple-single package-selected-packages))
    (should (equal (with-temp-buffer
                     (insert-file-contents (romacs-package--selected-file))
                     (read (current-buffer)))
                   package-selected-packages))))

(ert-deftest romacs-package-an-interrupted-save-keeps-the-selection ()
  "A write cut short leaves the list saved before, whole."
  (let* ((package-user-dir (make-temp-file "romacs-package-save-" t)) (after-init-time t)
         (package-selected-packages nil) (write (symbol-function 'write-region)))
    (unwind-protect
        (progn
          (romacs-package--save-selected '(one two))
          (cl-letf (((symbol-function 'write-region)
                     (lambda (start end file &rest rest)
                       (when (and (null end) (null start)) (setq start (point-min) end (min 3 (point-max))))
                       (apply write start end file rest)
                       (unless (equal start "") (error "Cut short")))))
            (should-error (romacs-package--save-selected '(one two three))))
          (setq package-selected-packages nil)
          (romacs-package--read-selected)
          (should (equal package-selected-packages '(one two)))
          (should (equal (directory-files package-user-dir nil "selected") '("selected-packages.eld"))))
      (delete-directory package-user-dir t))))

(ert-deftest romacs-package-installs-in-a-worker ()
  "A worker installs; the session takes the result in when it ends.
A worker needs a world to adopt: harness/packages_live.py runs the session."
  (skip-unless (eq isolate-boot 'world))
  (romacs-package-tests--with-archive
    (should-not (package-installed-p 'simple-single))
    (let ((future (romacs-package--spawn 'package-install '(simple-single))))
      (should (isolate-await future 120))
      (should-not (assq 'simple-single package-alist))
      (should-not (memq 'simple-single package-activated-list))
      (romacs-package--settled (isolate-await future 120))
      (should (package-installed-p 'simple-single))
      (should (memq 'simple-single package-activated-list))
      (should (memq 'simple-single package-selected-packages))
      (should (require 'simple-single nil t))
      (should-not (romacs-package-tests--elc-files)))))

(ert-deftest romacs-package-worker-failure-reaches-the-session ()
  (skip-unless (eq isolate-boot 'world))
  (romacs-package-tests--with-archive
    (let ((future (romacs-package--spawn 'package-install '(no-such-package))))
      (should-error (isolate-await future 120))
      (should-not (package-installed-p 'no-such-package)))))

(ert-deftest romacs-package-cold-callers-share-a-worker ()
  "Two requests made before delivery get the same fetch of the local archive."
  (let ((isolate-boot 'source)
        (isolate-zygotes nil))
    (romacs-package-tests--with-archive
      (let* ((package-archive-contents nil)
             (future (romacs-package--refresh)))
        (should (eq future (romacs-package--refresh)))
        (romacs-package--settled (isolate-await future 30))
        (should (assq 'simple-single package-archive-contents))
        (should-not romacs-package--refreshes)))))

(ert-deftest romacs-package-cold-refresh-outlives-a-waiter ()
  "Two callers share a refresh.  A failed refresh allows a new attempt."
  (romacs-package-tests--with-archive
    (let ((package-archive-contents nil)
          (package--initialized t)
          (await (symbol-function 'isolate-await))
          jobs)
      (cl-letf (((symbol-function 'romacs-package--session-p) (lambda () t))
                ((symbol-function 'romacs-package--spawn)
                 (lambda (command args)
                   (should (eq command 'package-refresh-contents))
                   (should-not args)
                   (car (push (romacs--isolate-future nil 0 nil) jobs)))))
        ;; The first caller quits while the worker is still fetching.
        (cl-letf (((symbol-function 'isolate-await)
                   (lambda (_) (signal 'quit nil))))
          (should (eq (condition-case nil (package--archives-initialize)
                        (quit 'interrupted))
                      'interrupted)))
        (cl-letf (((symbol-function 'isolate-await)
                   (lambda (future)
                     (romacs--isolate-resolve future 'error '(file-error ("offline")))
                     (funcall await future))))
          (should-error (package--archives-initialize) :type 'file-error))
        (should (= (length jobs) 1))
        ;; The next attempt succeeds, reading the fixture's local archive.
        (cl-letf (((symbol-function 'isolate-await)
                   (lambda (future)
                     (romacs--isolate-resolve future 'done nil)
                     (funcall await future))))
          (package--archives-initialize))
        (should (= (length jobs) 2))
        (should (assq 'simple-single package-archive-contents))))))

(ert-deftest romacs-package-settling-twice-leaves-one-descriptor ()
  (romacs-package-tests--with-archive
    (package-install 'simple-single)
    (romacs-package--settled)
    (romacs-package--settled)
    (should (= 1 (length (cdr (assq 'simple-single package-alist)))))))

(ert-deftest romacs-package-deleting-the-last-empties-the-selection ()
  (romacs-package-tests--with-archive
    (let ((after-init-time (current-time)))
      (package-install 'simple-single)
      (package-delete (cadr (assq 'simple-single package-alist)))
      (should-not package-selected-packages)
      (should-not (with-temp-buffer
                    (insert-file-contents (romacs-package--selected-file))
                    (read (current-buffer)))))))

(defun romacs-package-tests--other-archive ()
  "Return a second archive with a distinguishable copy of simple-single."
  (let ((dir (expand-file-name "other/" package-user-dir)))
    (make-directory dir)
    (copy-file (expand-file-name "archive-contents" romacs-package-tests--archive)
               (expand-file-name "archive-contents" dir))
    (with-temp-file (expand-file-name "simple-single-1.3.el" dir)
      (insert-file-contents
       (expand-file-name "simple-single-1.3.el" romacs-package-tests--archive))
      (goto-char (point-max))
      (insert "\n;; From the other archive\n"))
    (cons "other" dir)))

(ert-deftest romacs-package-menu-installs-from-the-selected-archive ()
  "Two archives offer the same version with different contents."
  (dolist (first '(nil t))
    (romacs-package-tests--with-archive
      (let* ((other (romacs-package-tests--other-archive))
             (package-archives (if first (cons other package-archives)
                                 (append package-archives (list other))))
             (package--initialized nil))
        (package-refresh-contents)
        (package-read-all-archive-contents)
        (with-temp-buffer
          (package-menu-mode)
          (let ((package-menu--hide-packages nil))
            (package-menu--refresh '(simple-single)))
          (should (= (length tabulated-list-entries) 2))
          (let ((chosen (cl-find "other" (mapcar #'car tabulated-list-entries)
                                 :key #'package-desc-archive :test #'equal)))
            (should chosen)
            (romacs-package--job 'package-menu--perform-transaction
                                 (romacs-package--crossing (list (list chosen) nil)))))
        (with-temp-buffer
          (insert-file-contents
           (expand-file-name "simple-single-1.3/simple-single.el" package-user-dir))
          (should (search-forward "From the other archive" nil t)))))))

(ert-deftest romacs-package-a-descriptor-crosses-by-name-and-version ()
  (romacs-package-tests--with-archive
    (let* ((desc (cadr (assq 'simple-single package-archive-contents)))
           (crossing (romacs-package--crossing (list desc 'other))))
      (should (eq (romacs-package--crossed (car crossing)) desc))
      (should (eq (cadr crossing) 'other))
      (setf (package-desc-version desc) '(2 0))
      (should-error (romacs-package--crossed crossing) :type 'user-error))))

(ert-deftest romacs-package-installed-selection-keeps-its-directory ()
  (romacs-package-tests--with-archive
    (let* ((archive (cadr (assq 'simple-single package-archive-contents)))
           (one (copy-package-desc archive))
           (two (copy-package-desc archive))
           (package-alist (list (list 'simple-single one two))))
      (setf (package-desc-dir one) "/one/simple-single-1.3"
            (package-desc-dir two) "/two/simple-single-1.3")
      (let ((installed (romacs-package--crossing two)))
        (should (eq (romacs-package--crossed (romacs-package--crossing archive)) archive))
        (should (eq (romacs-package--crossed installed) two))
        (let ((package-alist (list (list 'simple-single one))))
          (should-error (romacs-package--crossed installed) :type 'user-error))))))

(ert-deftest romacs-package-lisp-callers-get-gnus-call ()
  "A Lisp caller, and anything out of a session, expects the package afterwards."
  (romacs-package-tests--with-archive
    (let ((this-command 'other))
      (package-install 'simple-single)
      (should (package-installed-p 'simple-single)))))

(defvar romacs-package-tests--autoloads nil)

(defun romacs-package-tests--write (name version result)
  "An installed package NAME at VERSION whose function NAME returns RESULT."
  (let ((dir (expand-file-name (format "%s-%s" name version) package-user-dir)))
    (make-directory dir t)
    (with-temp-file (expand-file-name (format "%s-pkg.el" name) dir)
      (prin1 `(define-package ,(symbol-name name) ,version "doc" nil) (current-buffer)))
    (with-temp-file (expand-file-name (format "%s-autoloads.el" name) dir)
      (prin1 `(push ,version romacs-package-tests--autoloads) (current-buffer))
      (prin1 '(add-to-list 'load-path (directory-file-name (file-name-directory load-file-name)))
             (current-buffer)))
    (with-temp-file (expand-file-name (format "%s.el" name) dir)
      (prin1 `(progn (defun ,name () ',result) (provide ',name)) (current-buffer)))
    dir))

(ert-deftest romacs-package-activation-transitions ()
  "Keep the leading descriptors in order and retire only superseded paths."
  (let* ((before '((same . "/same") (gone . "/gone") (upgrade . "/old")))
         (same (package-desc-create :name 'same :dir "/same"))
         (new (package-desc-create :name 'new :dir "/new"))
         (old (package-desc-create :name 'upgrade :dir "/old"))
         (upgrade (package-desc-create :name 'upgrade :dir "/upgrade"))
         (after `((new ,new) (same ,same) (upgrade ,upgrade ,old)))
         (actions (romacs-package--activations before after)))
    (should (equal actions (list (cons new nil) (cons upgrade "/old"))))
    (should (eq (caar actions) new))
    (should (eq (caadr actions) upgrade))
    (should (equal (romacs-package--obsolete-dirs before after)
                   '("/gone" "/old")))))

(ert-deftest romacs-package-removal-retires-both-directory-spellings ()
  (romacs-package-tests--with-archive
    (let* ((name (intern (format "rp-del-%d" (random 1000000))))
           (romacs-package-tests--autoloads nil)
           (dir (romacs-package-tests--write name "1.0" 'one)))
      (romacs-package--settled)
      (should (member dir load-path))
      (push (file-name-as-directory dir) load-path)
      (romacs-package--settled)
      (should (equal romacs-package-tests--autoloads '("1.0")))
      (delete-directory dir t)
      (romacs-package--settled)
      (should-not (member dir load-path))
      (should-not (member (file-name-as-directory dir) load-path)))))

(ert-deftest romacs-package-an-upgrade-reloads-what-the-old-one-loaded ()
  "The session runs the new code, with the old directory off `load-path'."
  (romacs-package-tests--with-archive
    (let ((name (intern (format "rp-up-%d" (random 1000000))))
          (romacs-package-tests--autoloads nil))
      (let ((old (romacs-package-tests--write name "1.0" 'one)))
        (romacs-package--settled)
        (require name)
        (should (eq (funcall name) 'one))
        (romacs-package-tests--write name "2.0" 'two)
        (delete-directory old t)
        (romacs-package--settled)
        (should (eq (funcall name) 'two))
        (should (equal romacs-package-tests--autoloads '("2.0" "1.0")))
        (should-not (member old load-path))
        (should-not (member (directory-file-name old) load-path))))))

(ert-deftest romacs-package-merging-a-worker-selection-is-idempotent ()
  (let* ((selected (list 'kept 'dropped))
         (changes '((installed) . (dropped)))
         (merged (romacs-package--merge-selection selected changes)))
    (should (equal selected '(kept dropped)))
    (should (memq 'installed merged))
    (should (memq 'kept merged))
    (should-not (memq 'dropped merged))
    (should (eq (romacs-package--merge-selection selected '(nil . nil)) selected))
    (should (equal (romacs-package--merge-selection merged changes) merged))
    (should-not (romacs-package--merge-selection '(dropped) '(nil dropped)))))

(ert-deftest romacs-package-a-job-changes-the-selection-it-changed ()
  "A selection made while a job ran survives its result."
  (romacs-package-tests--with-archive
    (let ((after-init-time (current-time)))
      (setq package-selected-packages '(made-meanwhile dropped))
      (romacs-package--settled '((installed) . (dropped)))
      (should (memq 'installed package-selected-packages))
      (should (memq 'made-meanwhile package-selected-packages))
      (should-not (memq 'dropped package-selected-packages)))))

(provide 'romacs-package-tests)
;;; romacs-package-tests.el ends here
