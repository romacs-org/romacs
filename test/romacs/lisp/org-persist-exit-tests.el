;;; org-persist-exit-tests.el --- Org storage at exit  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'ert-x)
(require 'org-persist)

(defmacro org-persist-exit-tests--with-storage (&rest body)
  (declare (indent 0))
  `(ert-with-temp-directory root :suffix "-persist"
     (let ((org-persist-directory root)
           (org-persist--index nil)
           (org-persist--index-hash nil)
           (org-persist--index-age nil)
           (org-persist--wrote-to-disk nil))
       ,@body)))

(defvar org-persist-exit-tests--data nil)

(ert-deftest org-persist-exit-keeps-references-and-writes-latest-data ()
  (org-persist-exit-tests--with-storage
    (ert-with-temp-file source :suffix ".org" :text "* Test"
      (let* ((org-persist-exit-tests--data 'initial)
             (copy (org-persist-register 'file source :write-immediately t))
             (orphan (expand-file-name "orphan" org-persist-directory)))
        (org-persist-register 'org-persist-exit-tests--data nil :write-immediately t)
        (org-persist-register "session" nil :expiry nil :write-immediately t)
        (org-persist-write-all)
        (write-region "unused" nil orphan nil 'silent)
        (setq org-persist-exit-tests--data 'latest)
        (org-persist-gc)
        (should (file-exists-p copy))
        (should-not (file-exists-p orphan))
        (should (file-exists-p (expand-file-name org-persist-index-file
                                                 org-persist-directory)))
        (org-persist-write-all)
        (setq org-persist--index nil org-persist--index-hash nil
              org-persist-exit-tests--data nil)
        (should (equal (org-persist-read 'file source) copy))
        (should (eq (org-persist-read 'org-persist-exit-tests--data) 'latest))
        (should-not (org-persist-read "session"))))))

(ert-deftest org-persist-exit-defers-orphans-while-another-session-is-active ()
  (org-persist-exit-tests--with-storage
    (org-persist-register "live" nil :write-immediately t)
    (let ((other (time-add before-init-time 1))
          (file (expand-file-name "pending" org-persist-directory)))
      (let ((before-init-time other)) (org-persist--refresh-gc-lock))
      (org-persist--refresh-gc-lock)
      (write-region "pending" nil file nil 'silent)
      (org-persist-gc)
      (should (file-exists-p file))
      (let ((before-init-time other)) (org-persist-gc))
      (should-not (file-exists-p file)))))

;;; org-persist-exit-tests.el ends here
