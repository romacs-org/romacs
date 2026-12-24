;;; gnosis-test-assets.el --- Managed asset invariants -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; Disposable files and connections only; pin the original scene digest.
;;; Code:
(require 'ert)
(require 'gnosis-test-helpers)
(require 'gnosis-model)

(defun gnosis-test-assets--source ()
  "Create and return a disposable directory with literal byte fixtures."
  (let ((directory (expand-file-name "source" gnosis-dir)))
    (make-directory directory t)
    (with-temp-file (expand-file-name "triangle.obj" directory)
      (insert "v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n"))
    (with-temp-file (expand-file-name "scene.json" directory)
      (insert "{\"objects\":[{\"id\":\"triangle\",\"label\":\"Triangle\",\"path\":\"triangle.obj\"},{\"id\":\"other\",\"label\":\"Other triangle\",\"path\":\"triangle.obj\"}],\"initial_view\":[0,-90,1],\"license\":\"CC0; original test geometry\",\"source\":\"Gnosis ERT fixture\"}"))
    directory))

(ert-deftest gnosis-assets-model-pinned-pre-extraction-digest ()
  (gnosis-test-with-db
    (let* ((source (gnosis-test-assets--source))
           (file (expand-file-name "scene.json" source))
           ;; Measured by running gnosis-model-import at f1706baa before editing.
           (revision "f1411d34229679067f130fa88d630ae07a3afc6e9b80c9d733f0ea5924823bec"))
      (should (equal revision (gnosis-model--revision source)))
      (should (equal (concat revision "/scene.json") (gnosis-model-import file)))
      (should (gnosis-model-resolve (list (concat revision "/scene.json") "0" "0" "1")
                                    '("triangle"))))))

(ert-deftest gnosis-assets-retry-corruption-and-unrelated-preservation ()
  (gnosis-test-with-db
    (let* ((source (gnosis-test-assets--source))
           (names (list "triangle.obj"))
           (generated (list (cons "image.json" "{\"file\":\"triangle.obj\"}")))
           (before (copy-tree (list names generated)))
           (revision (gnosis-assets-import source names generated))
           (root (gnosis-assets-root))
           (other (gnosis-assets-import source '("scene.json")))
           (other-directory (expand-file-name other root))
           (file (expand-file-name "triangle.obj" (expand-file-name revision root))))
      (should (equal revision (gnosis-assets-import source names generated)))
      (should (equal before (list names generated)))
      (with-temp-file file (insert "Corrupt"))
      (should-error (gnosis-assets-import source names generated))
      (should (equal "Corrupt" (with-temp-buffer (insert-file-contents file) (buffer-string))))
      (should (equal other (gnosis-assets-revision other-directory '("scene.json")))))
    (should-not (directory-files (gnosis-assets-root) nil "^\\.import-"))))

(ert-deftest gnosis-assets-error-quit-retry-and-owner-change ()
  (gnosis-test-with-db
    (let* ((source (gnosis-test-assets--source))
           (root (gnosis-assets-root))
           (reference (gnosis-assets-import source '("scene.json")))
           (copy (symbol-function 'copy-file))
           (owner gnosis-db)
           (other (sqlite-open (expand-file-name "other.db" gnosis-dir))))
      (unwind-protect
          (progn
            (dolist (operation '(copy-file rename-file))
              (dolist (condition '(error quit))
                (cl-letf (((symbol-function operation)
                           (lambda (&rest _) (signal condition '("Injected interruption")))))
                  (should (eq condition
                              (condition-case err
                                  (gnosis-assets-import source '("triangle.obj"))
                                ((error quit) (car err))))))
                (should-not (directory-files root nil "^\\.import-"))
                (should (gnosis-assets-validate root reference '("scene.json")))))
            (cl-letf (((symbol-function 'copy-file)
                       (lambda (&rest args) (apply copy args) (setq gnosis-db other))))
              (should-error (gnosis-assets-import source '("triangle.obj"))))
            (setq gnosis-db owner)
            (should-not (directory-files root nil "^\\.import-"))
            ;; The source is rewritten while its bytes are being copied.
            (let ((published (directory-files root)))
              (cl-letf (((symbol-function 'copy-file)
                         (lambda (file &rest args)
                           (write-region "# partial\n" nil file t 'silent)
                           (apply copy file args))))
                (should-error (gnosis-assets-import source '("triangle.obj")) :type 'user-error))
              (should (equal published (directory-files root))))
            (should (stringp (gnosis-assets-import source '("triangle.obj")))))
        (setq gnosis-db owner)
        (sqlite-close other)))))

(provide 'gnosis-test-assets)
;;; gnosis-test-assets.el ends here
