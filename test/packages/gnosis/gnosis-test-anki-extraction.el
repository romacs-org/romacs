;;; gnosis-test-anki-extraction.el --- Anki temporary ownership tests -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Free Software Foundation, Inc.

;;; Commentary:

;; Exercise extraction's temporary directory through failure and transfer.

;;; Code:

(require 'ert)
(require 'gnosis-anki)

(ert-deftest gnosis-test-anki-extraction-real-archives ()
  "Extract real legacy and compressed archives and retain valid SQLite bytes."
  (skip-unless (and (or (executable-find "7z") (executable-find "7za"))
                    (executable-find "zstd") (sqlite-available-p)))
  (let* ((root (make-temp-file "gnosis-extraction-real-" t))
         (temporary-file-directory (file-name-as-directory root))
         (default-directory (file-name-as-directory root))
         (7z (or (executable-find "7z") (executable-find "7za")))
         (database (expand-file-name "collection.anki21" root)))
    (unwind-protect
        (progn
          (let ((db (sqlite-open database)))
            (unwind-protect
                (progn
                  (sqlite-execute db "CREATE TABLE col (models TEXT)")
                  (sqlite-execute db "INSERT INTO col VALUES ('{}')")
                  (sqlite-execute db
                                  "CREATE TABLE notes (id, mid, flds, tags, guid)"))
              (sqlite-close db)))
          (copy-file database "collection.anki2")
          (should (zerop (call-process "zstd" nil nil nil "-q" database
                                      "-o" "collection.anki21b")))
          (dolist (name '("collection.anki2" "collection.anki21" "collection.anki21b"))
            (ert-info ((format "Real archive member %s" name))
              (let ((archive (concat name ".apkg")))
                (should (zerop (call-process 7z nil nil nil
                                            "a" "-tzip" archive name)))
                (let ((file (gnosis-anki--extract-db archive)))
                  (unwind-protect
                      (progn
                        (should (file-exists-p file))
                        (should (equal (secure-hash 'sha256
                                                   (with-temp-buffer
                                                     (insert-file-contents-literally file)
                                                     (buffer-string)))
                                       (secure-hash 'sha256
                                                    (with-temp-buffer
                                                      (insert-file-contents-literally database)
                                                      (buffer-string)))))
                        (should (equal (gnosis-anki--parse-anki-db file) '(0))))
                    (gnosis-anki--cleanup-temp file))
                  (should-not (file-directory-p (file-name-directory file)))))))
          (should-not (directory-files root nil "\\`gnosis-anki-")))
      (delete-directory root t))))

(provide 'gnosis-test-anki-extraction)
;;; gnosis-test-anki-extraction.el ends here
