;;; project-list-tests.el --- Forgetting known projects in bulk  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'cl-lib)
(require 'ert)
(require 'project)

(defvar project-list-tests--writes nil
  "How many times the test wrote `project-list-file'.")

(defvar project-list-tests--asked nil
  "The questions the test was asked, latest first.")

(defun project-list-tests--unreachable (operation &rest args)
  "A file name handler: run OPERATION on ARGS, but `file-exists-p' fails."
  (if (eq operation 'file-exists-p)
      (signal 'file-error (list "Unreachable" (car args)))
    (let ((inhibit-file-name-handlers
           (cons #'project-list-tests--unreachable
                 (and (eq inhibit-file-name-operation operation)
                      inhibit-file-name-handlers)))
          (inhibit-file-name-operation operation))
      (apply operation args))))

(defun project-list-tests--root (name)
  "The root of the project NAME, as the project list has it."
  (abbreviate-file-name (file-name-as-directory (expand-file-name name))))

(defun project-list-tests--names (entries)
  "The names `project-list-tests--root' gave the roots of ENTRIES."
  (mapcar (lambda (entry)
            (directory-file-name (file-relative-name (car entry))))
          entries))

(defun project-list-tests--saved ()
  "The names of the projects in `project-list-file'."
  (with-temp-buffer
    (insert-file-contents project-list-file)
    (project-list-tests--names (read (current-buffer)))))

(defun project-list-tests--call (names answer body)
  "Call BODY with the projects NAMES known and saved, in a new directory.
Those named live* exist, and nobody can tell for those named far*.
ANSWER is called with each question, and returns the reply."
  (let* ((default-directory (file-name-as-directory (make-temp-file "project-list-" t)))
         (project-list-file (expand-file-name "projects.eld"))
         (project--list (mapcar (lambda (name) (list (project-list-tests--root name))) names))
         (project-prune-zombie-projects nil)
         (project-list-exclude nil)
         (file-name-handler-alist
          (cons '("/far[^/]*/\\'" . project-list-tests--unreachable) file-name-handler-alist))
         (project-list-tests--writes 0)
         (project-list-tests--asked nil)
         (write (symbol-function 'write-region)))
    (unwind-protect
        (progn
          (dolist (name names)
            (when (string-prefix-p "live" name) (make-directory name t)))
          (project--write-project-list)
          (cl-letf (((symbol-function 'write-region)
                     (lambda (start end file &rest args)
                       (when (equal file project-list-file)
                         (cl-incf project-list-tests--writes))
                       (apply write start end file args)))
                    ((symbol-function 'yes-or-no-p)
                     (lambda (question)
                       (push question project-list-tests--asked)
                       (funcall answer question))))
            (funcall body)))
      (delete-directory default-directory t))))

(defun project-list-tests--should-hold (names writes)
  "Check that memory and file hold the projects NAMES, after WRITES saves."
  (should (equal (project-list-tests--names project--list) names))
  (should (equal (project-list-tests--saved) names))
  (should (= project-list-tests--writes writes)))

(ert-deftest project-list-forgets-zombies-in-one-write ()
  (project-list-tests--call
   '("gone1" "live1" "gone2" "gone3" "live2" "gone4") #'ignore
   (lambda ()
     (should-not (project-forget-zombie-projects))
     (project-list-tests--should-hold '("live1" "live2") 1)
     (should-not (project-forget-zombie-projects))
     (project-list-tests--should-hold '("live1" "live2") 1))))

(ert-deftest project-list-first-read-and-command-save-once ()
  "A command that reads the list prunes it and forgets its own in one save."
  (let ((first
         (lambda (root) (string-match-p "gone1\\|far1" root))))
    (dolist (command (list #'project-forget-zombie-projects
                           (lambda ()
                             (cl-letf (((symbol-function 'completing-read)
                                        (lambda (&rest _) "chosen")))
                               (should (equal "chosen" (project-prompt-project-dir)))))))
      (project-list-tests--call
       '("gone1" "far1" "gone2" "live1") #'ignore
       (lambda ()
         (let ((project-prune-zombie-projects
                `((list-first-read . ,first)
                  (prompt . always) (list-write . always))))
           (setq project--list 'unset)
           (funcall command)
           (project-list-tests--should-hold '("far1" "live1") 1)
           (should (= 1 (length project-list-tests--asked)))))))
    (project-list-tests--call
     '("gone1" "live1" "live2") #'ignore
     (lambda ()
       (let ((project-prune-zombie-projects
              `((list-first-read . ,first))))
         (setq project--list 'unset)
         (should (= 1 (project-forget-projects-under (expand-file-name "live1") t)))
         (project-list-tests--should-hold '("live2") 1))))))

(ert-deftest project-list-write-prunes-once ()
  "Saving drops what the user says to, asks once for each, and saves once."
  (project-list-tests--call
   '("live1" "gone1" "far1" "far2") (lambda (question) (string-search "far1" question))
   (lambda ()
     (let ((project-prune-zombie-projects '((list-write . always))))
       (project-remember-project (cons 'transient (project-list-tests--root "live2")))
       ;; The project remembered does not exist.
       (project-list-tests--should-hold '("live1" "far2") 1)
       (should (= 2 (length project-list-tests--asked)))))))

(ert-deftest project-list-zombies-and-write-pruning-ask-once ()
  "The pruning of a save leaves alone what the command itself checked."
  (project-list-tests--call
   '("far1" "gone1" "far2" "gone2" "live1") (lambda (question) (string-search "far2" question))
   (lambda ()
     (let ((project-prune-zombie-projects
            `((interactively . ,(lambda (root) (not (string-search "gone2" root))))
              (list-write . always))))
       (project-forget-zombie-projects t)
       (project-list-tests--should-hold '("far1" "live1") 1)
       (should (= 2 (length project-list-tests--asked)))))))

(ert-deftest project-list-keeps-what-is-remembered-meanwhile ()
  "Another turn can remember projects while this one checks or asks.
Pruning for the save looks at neither these nor what was checked."
  (project-list-tests--call
   '("live1" "gone1" "far1")
   (lambda (_)
     (project--remember-dir (project-list-tests--root "far1") t)
     (project--remember-dir (project-list-tests--root "gone2") t)
     t)
   (lambda ()
     (let* (looked
            (project-prune-zombie-projects
             `((list-write . ,(lambda (root) (push root looked) t)))))
       (project-forget-zombie-projects)
       (should-not looked)
       (project-list-tests--should-hold '("gone2" "far1" "live1") 1)
       (should (= 1 (length project-list-tests--asked)))))))

(ert-deftest project-list-quit-forgets-nothing ()
  (project-list-tests--call
   '("gone1" "live1" "far1") (lambda (_) (signal 'quit nil))
   (lambda ()
     (should (eq 'quit (condition-case nil (project-forget-zombie-projects) (quit 'quit))))
     (project-list-tests--should-hold '("gone1" "live1" "far1") 0))))

(ert-deftest project-list-forgets-projects-under-in-one-write ()
  (let ((names '("live" "live/a" "live/a/b" "live2")))
    (project-list-tests--call
     names #'ignore
     (lambda ()
       (should (= 0 (project-forget-projects-under (expand-file-name "none") t)))
       (project-list-tests--should-hold names 0)
       (should (= 1 (project-forget-projects-under (expand-file-name "live/a"))))
       (project-list-tests--should-hold '("live" "live/a/b" "live2") 1)
       (should (= 2 (project-forget-projects-under (expand-file-name "live") t)))
       (project-list-tests--should-hold '("live2") 2)))))

(ert-deftest project-list-forgets-one-project-at-once ()
  (project-list-tests--call
   '("live1" "live2") #'ignore
   (lambda ()
     (project-forget-project (project-list-tests--root "live1"))
     (project-list-tests--should-hold '("live2") 1)
     (project-forget-project (project-list-tests--root "live1"))
     (project-list-tests--should-hold '("live2") 1))))

;;; project-list-tests.el ends here
