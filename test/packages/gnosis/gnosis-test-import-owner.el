;;; gnosis-test-import-owner.el --- Import view ownership -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Exercise public import commands with real disposable SQLite destinations.

;;; Code:

(require 'ert)
(require 'gnosis-test-helpers)
(require 'gnosis-export-import)

(defmacro gnosis-test-import-owner--with-preview (&rest body)
  "Run BODY with an owned preview and disposable source and destination."
  (declare (indent 0) (debug t))
  `(gnosis-test-with-db
     (save-window-excursion
       (let* ((buffers (buffer-list))
              (file (expand-file-name "incoming.gnosis" gnosis-dir))
              preview)
         (unwind-protect
             (progn
               (gnosis-test--add-basic-thema "Incoming α" "Answer" nil nil 101)
               (gnosis-export-db file)
               (gnosis-sqlite-execute gnosis-db "UPDATE themata SET keimenon = ?"
                                      '("Local β"))
               (gnosis-import-db file)
               (setq preview (current-buffer))
               ,@body)
           (dolist (buffer (seq-difference (buffer-list) buffers))
             (when (buffer-live-p buffer)
               (with-current-buffer buffer (set-buffer-modified-p nil))
               (kill-buffer buffer))))))))

(defun gnosis-test-import-owner--facts (file)
  "Return the identity of FILE and every row in the current database."
  (cons (gnosis-import--file-sha256 file)
        (mapcar (lambda (row)
                  (cons (car row) (sqlite-select gnosis-db
                                                (format "SELECT * FROM %s" (car row)))))
                (sqlite-select gnosis-db
                               "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name"))))

(defun gnosis-test-import-owner--sentinel (&optional how)
  "Repurpose the current view as a file with unsaved text.
When HOW is `detach' or `save', detach afterward without changing major
mode, for `save' after saving the text."
  (set-visited-file-name (expand-file-name "successor.txt" gnosis-dir) t)
  (let ((inhibit-read-only t))
    (erase-buffer)
    (insert "Successor UNSAVED γ"))
  (when (eq how 'save) (save-buffer))
  (when (memq how '(detach save)) (set-visited-file-name nil t)))

(defun gnosis-test-import-owner--check-sentinel (buffer)
  "Require BUFFER to hold the unsaved text of a successor."
  (with-current-buffer buffer
    (should (equal "Successor UNSAVED γ" (buffer-string)))
    (should (buffer-modified-p))))

(defun gnosis-test-import-owner--accept ()
  "Press the apply key, answering yes."
  (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
    (call-interactively (key-binding (kbd "a")))))

(defun gnosis-test-import-owner--detail ()
  "Press RET on the first thema and return its detail buffer."
  (goto-char (point-min))
  (save-window-excursion (call-interactively (key-binding (kbd "RET"))))
  gnosis-import--detail-buffer)

(ert-deftest gnosis-import-owner-preserves-named-foreign-buffers ()
  "Names alone never grant authority to erase a draft or visiting buffer.
An earlier preview is as foreign to the next one."
  (dolist (visiting '(nil t))
    (gnosis-test-import-owner--with-preview
      (let ((first (list (buffer-string) gnosis-import--source-id))
            (other (expand-file-name "other.gnosis" gnosis-dir))
            foreign)
        (rename-buffer "first preview")
        (dolist (name '("*Gnosis Import*" "*Gnosis Import Detail*"))
          (with-current-buffer (generate-new-buffer name)
            (when visiting
              (set-visited-file-name (expand-file-name "draft.txt" gnosis-dir) t)
              (rename-buffer name))
            (insert name)
            (push (list (current-buffer) name buffer-file-name) foreign)))
        (gnosis-export-db other)
        (gnosis-sqlite-execute gnosis-db "UPDATE themata SET keimenon = ?" '("Local C"))
        (let ((facts (gnosis-test-import-owner--facts other)))
          (gnosis-import-db other)
          (gnosis-test-import-owner--detail)
          (should (equal facts (gnosis-test-import-owner--facts other))))
        (pcase-dolist (`(,buffer ,text ,filename) foreign)
          (with-current-buffer buffer
            (should (equal text (buffer-string)))
            (should (buffer-modified-p))
            (should (equal filename buffer-file-name))))
        (with-current-buffer preview
          (should (equal first (list (buffer-string) gnosis-import--source-id)))
          (gnosis-test-import-owner--detail))))))

(ert-deftest gnosis-import-owner-file-association-retires-commands ()
  "Association, saving and detachment cannot revive apply, detail or refresh."
  (dolist (how '(associate detach save))
    (ert-info ((symbol-name how))
      (gnosis-test-import-owner--with-preview
        (let ((facts (gnosis-test-import-owner--facts file))
              (refresh revert-buffer-function))
          (gnosis-test-import-owner--sentinel how)
          (should-error (gnosis-test-import-owner--accept) :type 'user-error)
          (should-error (call-interactively (key-binding (kbd "RET"))) :type 'user-error)
          (dotimes (_ 2)
            (should-error (funcall refresh nil t) :type 'user-error))
          (should (eq (eq how 'save) (not (buffer-modified-p))))
          (should (equal "Successor UNSAVED γ" (buffer-string)))
          (should (equal facts (gnosis-test-import-owner--facts file))))))))

(ert-deftest gnosis-import-owner-confirmation ()
  "Only a yes on the same live preview applies it.
Declining, quitting, or replacing the preview or the database while the
question is open changes no database and kills no successor."
  (dolist (answer '(refresh decline quit associate detach mode kill database))
    (ert-info ((symbol-name answer))
      (gnosis-test-import-owner--with-preview
        (let* ((facts (gnosis-test-import-owner--facts file))
               (text (buffer-string))
               (original gnosis-db)
               (other (expand-file-name "other.gnosis" gnosis-dir))
               (second (gnosis-sqlite-open (expand-file-name "second.db" gnosis-dir)))
               other-facts successor)
          (unwind-protect
              (progn
                (let ((gnosis-db second))
                  (gnosis-db-init)
                  (gnosis-test--add-basic-thema "Other incoming" "B" nil nil 101)
                  (gnosis-export-db other)
                  (gnosis-sqlite-execute gnosis-db "UPDATE themata SET keimenon = ?"
                                         '("Other local"))
                  (setq other-facts (gnosis-test-import-owner--facts other)))
                (cl-letf (((symbol-function 'y-or-n-p)
                           (lambda (&rest _)
                             (pcase answer
                               ((or 'associate 'detach)
                                (gnosis-test-import-owner--sentinel answer))
                               ('mode (gnosis-import-diff-mode))
                               ('kill (kill-buffer preview))
                               ('refresh (funcall revert-buffer-function nil t))
                               ('quit (signal 'quit nil))
                               ('database (setq gnosis-db second)))
                             (unless (memq answer '(refresh decline))
                               (gnosis-import-db (if (eq answer 'database) other file))
                               (setq successor (current-buffer)))
                             (not (eq answer 'decline)))))
                  (should (eq (pcase answer ('refresh 'applied) ('quit 'quit) (_ 'user-error))
                              (condition-case err
                                  (progn (call-interactively (key-binding (kbd "a"))) 'applied)
                                ((user-error quit) (car err))))))
                (setq gnosis-db second)
                (should (equal other-facts (gnosis-test-import-owner--facts other)))
                (setq gnosis-db original)
                (if (eq answer 'refresh)
                    (should (equal "Incoming α" (gnosis-get 'keimenon 'themata '(= id 101))))
                  (should (equal facts (gnosis-test-import-owner--facts file))))
                (cond ((memq answer '(decline quit)) (should (equal text (buffer-string))))
                      (successor
                       (with-current-buffer successor
                         (should (derived-mode-p 'gnosis-import-diff-mode))
                         (should (string-search
                                  (if (eq answer 'database) "Other incoming" "Incoming α")
                                  (buffer-string))))))
                (when (memq answer '(associate detach))
                  (gnosis-test-import-owner--check-sentinel preview)))
            (setq gnosis-db original)
            (sqlite-close second)))))))

(ert-deftest gnosis-import-owner-detail-buffer ()
  "Repeated details reuse their buffer until it is repurposed.
A saved successor is still foreign after detachment."
  (dolist (how '(refresh associate detach))
    (ert-info ((symbol-name how))
      (gnosis-test-import-owner--with-preview
        (let ((detail (gnosis-test-import-owner--detail)))
          (if (eq how 'refresh)
              (call-interactively (key-binding (kbd "g")))
            (with-current-buffer detail
              (gnosis-test-import-owner--sentinel how)
              (rename-buffer "*Gnosis Import Detail*")
              (set-buffer-modified-p nil)))
          (let ((again (gnosis-test-import-owner--detail)))
            (should (eq (eq how 'refresh) (eq detail again)))
            (with-current-buffer again
              (should buffer-read-only)
              (should-not (buffer-modified-p))
              (should (string-search "Incoming α" (buffer-string)))))
          (unless (eq how 'refresh)
            (with-current-buffer detail
              (should (equal "Successor UNSAVED γ" (buffer-string)))
              (should-not (buffer-modified-p)))))))))

(ert-deftest gnosis-import-owner-postcommit-cleanup-keeps-successor ()
  "Successful apply cannot kill a successor selected by post-commit work."
  (dolist (repurpose '(nil t))
    (ert-info ((format "repurpose %s" repurpose))
      (gnosis-test-import-owner--with-preview
        (let (successor)
          (cl-letf (((symbol-function 'gnosis-import--commit)
                     (lambda (&rest _)
                       (unless repurpose
                         (pop-to-buffer (generate-new-buffer "successor")))
                       (gnosis-test-import-owner--sentinel 'detach)
                       (setq successor (current-buffer)))))
            (gnosis-test-import-owner--accept))
          (should (equal "Incoming α" (gnosis-get 'keimenon 'themata '(= id 101))))
          (should (eq repurpose (eq successor preview)))
          (should (eq successor (window-buffer)))
          (gnosis-test-import-owner--check-sentinel successor))))))

(ert-deftest gnosis-import-owner-transaction-drift-rolls-back ()
  "Ownership lost around real writes rolls back before transaction commit."
  (gnosis-test-import-owner--with-preview
    (let ((facts (gnosis-test-import-owner--facts file))
          (writer (symbol-function 'gnosis-import--write-changes))
          reached)
      (cl-letf (((symbol-function 'gnosis-import--write-changes)
                 (lambda (&rest args)
                   (apply writer args)
                   (setq reached t)
                   (gnosis-test-import-owner--sentinel 'detach))))
        (should-error (gnosis-test-import-owner--accept) :type 'user-error))
      (should reached)
      (should (equal facts (gnosis-test-import-owner--facts file)))
      (gnosis-test-import-owner--check-sentinel preview))))

(ert-deftest gnosis-import-owner-refresh-hook-keeps-ownership ()
  "Run native refresh hooks, but never render over a successor they install."
  (gnosis-test-import-owner--with-preview
    (let ((text (buffer-string))
          reached)
      (let ((tabulated-list-revert-hook (list (lambda () (setq reached t)))))
        (call-interactively (key-binding (kbd "g"))))
      (should reached)
      (should (equal text (buffer-string)))
      (let ((tabulated-list-revert-hook
             (list (lambda () (gnosis-test-import-owner--sentinel 'detach)))))
        (should-error (call-interactively (key-binding (kbd "g"))) :type 'user-error))
      (gnosis-test-import-owner--check-sentinel preview))))

(provide 'gnosis-test-import-owner)
;;; gnosis-test-import-owner.el ends here
