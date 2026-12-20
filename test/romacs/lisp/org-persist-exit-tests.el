;;; org-persist-exit-tests.el --- Org storage at exit  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'cl-lib)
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

(defun org-persist-exit-tests--collection (source)
  "Find the indexed collection for SOURCE."
  (cl-find source org-persist--index :test #'equal
           :key (lambda (item) (plist-get (plist-get item :associated) :file))))

(defun org-persist-exit-tests--record (source)
  "Return the on-disk record associated with SOURCE."
  (let* ((collection (org-persist-exit-tests--collection source))
         (record (expand-file-name (plist-get collection :persist-file)
                                   org-persist-directory)))
    (should (file-exists-p record))
    record))

(ert-deftest org-persist-exit-removes-expired-record-and-copy-only ()
  (org-persist-exit-tests--with-storage
    (ert-with-temp-file live :suffix ".org" :text "* Live"
      (ert-with-temp-file expired :suffix ".org" :text "* Expired"
        (let* ((keep (org-persist-register 'file live :expiry 'never :write-immediately t))
               (drop (org-persist-register 'file expired :expiry nil :write-immediately t))
               (retained (org-persist-exit-tests--record live))
               (record (org-persist-exit-tests--record expired)))
          (should (file-exists-p keep))
          (should (file-exists-p drop))
          (org-persist-gc)
          (should-not (file-exists-p record))
          (should-not (file-exists-p drop))
          (should (file-exists-p expired))
          (should (file-exists-p keep))
          (should (file-exists-p retained)))))))

(ert-deftest org-persist-exit-checks-age-and-function-expiry ()
  (org-persist-exit-tests--with-storage
    (ert-with-temp-file source :suffix ".org"
      (org-persist-register "age" source :expiry 1 :write-immediately t)
      (let ((record (org-persist-exit-tests--record source)))
        (org-persist-gc)
        (should (file-exists-p record))
        (let ((collection (org-persist-exit-tests--collection source)))
          (setf (plist-get collection :last-access) (- (float-time) (* 2 86400))))
        (org-persist-gc)
        (should-not (file-exists-p record)))
      (org-persist-register "predicate" source :write-immediately t
                            :expiry (lambda (item)
                                      (equal source (plist-get (plist-get item :associated) :file))))
      (let ((record (org-persist-exit-tests--record source)))
        (org-persist-gc)
        (should-not (file-exists-p record))))))

(ert-deftest org-persist-exit-drops-missing-local-files-but-keeps-web-urls ()
  (org-persist-exit-tests--with-storage
    (let ((missing (expand-file-name "missing.org" org-persist-directory))
          (web "https://example.invalid/notes.org"))
      (org-persist-register "local" missing :write-immediately t)
      (org-persist-register "web" (list :file web :key "web") :write-immediately t)
      (let ((record (org-persist-exit-tests--record missing))
            (url (org-persist-exit-tests--record web)))
        (org-persist-gc)
        (should-not (file-exists-p record))
        (should (file-exists-p url))))))

(ert-deftest org-persist-exit-applies-remote-policy-in-index-order ()
  (pcase-dolist (`(,policy ,first ,second)
                 '((nil nil nil) (t t t) (check-existence t nil) (1 nil t)))
    (org-persist-exit-tests--with-storage
      (let* ((org-persist-remote-files policy)
             (present "/mock:/present")
             (missing "/mock:/missing")
             checks
             (handler (lambda (op file &rest _)
                        (pcase op
                          ('expand-file-name file)
                          ('file-remote-p "/mock:")
                          ('file-exists-p (push file checks) (equal file present))
                          (_ (error "Unexpected remote operation %S" op)))))
             (file-name-handler-alist
              (cons (cons "\\`/mock:" handler) file-name-handler-alist)))
        (org-persist-register "second" missing :write-immediately t)
        (org-persist-register "first" present :write-immediately t)
        (let ((one (org-persist-exit-tests--record present))
              (two (org-persist-exit-tests--record missing)))
          (org-persist-gc)
          (should (eq (file-exists-p one) first))
          (should (eq (file-exists-p two) second))
          (should (equal (nreverse checks)
                         (and (eq policy 'check-existence) (list present missing)))))))))

;;; org-persist-exit-tests.el ends here
