;;; gnosis-test-from-node.el --- Node-to-thema workflow tests -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:

;; Exercise creation and saving through the ordinary editor with isolated data.

;;; Code:

(require 'ert)
(require 'gnosis)
(require 'gnosis-export-import)
(require 'gnosis-test-helpers)

(defmacro gnosis-test-from-node--with-source (text &rest body)
  "Show an Org buffer containing TEXT and run BODY at its end."
  (declare (indent 1) (debug t))
  `(gnosis-test-with-db
     (save-window-excursion
       (let ((register-alist nil)
             (gnosis-save-hook nil)
             (gnosis-review-editing-p nil)
             (transient-mark-mode t))
         (with-temp-buffer
           (org-mode)
           (insert ,text)
           (switch-to-buffer (current-buffer))
           (unwind-protect
               (progn ,@body)
             (dolist (name '("*Gnosis NEW*" "*Gnosis Edit*"))
               (when (get-buffer name) (kill-buffer name)))))))))

(defconst gnosis-test-from-node--root ":PROPERTIES:\n:ID: root\n:END:\n"
  "The start of a file with its own ID.")

(defun gnosis-test-from-node--select (text)
  "Insert and select TEXT, leaving point at its end."
  (push-mark (point) t t)
  (insert (propertize text 'face 'bold))
  (activate-mark))

(ert-deftest gnosis-test-from-node-save-journey ()
  "Compose beside the source and save its exact backlink through the editor."
  (gnosis-test-from-node--with-source
      (concat gnosis-test-from-node--root "* Source\n:PROPERTIES:\n:ID: child\n:END:\nPassage")
    (let ((source (current-buffer)) (position (point))
          (text (buffer-string)))
      (gnosis-add-thema-from-node)
      (should (derived-mode-p 'gnosis-edit-mode))
      (should (get-buffer-window source))
      (insert "What is recalled?")
      (search-forward "** Answer")
      (forward-line)
      (insert "The answer")
      (gnosis-save)
      (should (eq (current-buffer) source))
      (should (= (point) position))
      (should (equal (buffer-string) text))
      (should-not (get-buffer "*Gnosis NEW*"))
      (should (equal (gnosis-select '[type keimenon answer] 'themata)
                     '(("basic" "What is recalled?" ("The answer")))))
      (should (equal (gnosis-select 'parathema 'extras nil t)
                     '("[[id:child][Source]]")))
      (should (equal (gnosis-select 'dest 'thema-links nil t)
                     '("child"))))))

(ert-deftest gnosis-test-from-node-nearest-id ()
  "Resolve headings, non-ID descendants, root bodies and narrowed subtrees."
  (pcase-dolist
      (`(,text ,id ,narrow)
       '(("Body" "root" nil)
         ("* No ID\nBody" "root" nil)
         ("* Parent\n:PROPERTIES:\n:ID: parent\n:END:\n** Child\nBody" "parent" nil)
         ("* Parent\n:PROPERTIES:\n:ID: parent\n:END:\n** Child\nBody" "parent" t)
         ("* Parent\n:PROPERTIES:\n:ID: parent\n:END:\n** Child\n:PROPERTIES:\n:ID: child\n:END:\nBody"
          "child" nil)))
    (ert-info ((format "%S narrowed %s" text narrow))
      (gnosis-test-from-node--with-source (concat gnosis-test-from-node--root text)
        (when narrow (org-narrow-to-subtree))
        (gnosis-add-thema-from-node)
        (let ((thema (car (gnosis-export-parse-themata))))
          (should-not (nth 2 thema))
          (should (equal (gnosis-extract-id-links (nth 5 thema)) (list id))))))))

(ert-deftest gnosis-test-from-node-selected-answer ()
  "A plain selection becomes the exact answer, and stays so when edited.
Only outer whitespace is trimmed."
  (dolist (answer '("Απάντηση — café\nΔεύτερη γραμμή\n\nAnother paragraph." "-90" "--flag"))
    (ert-info (answer)
      (gnosis-test-from-node--with-source gnosis-test-from-node--root
        (gnosis-test-from-node--select (concat "\n" answer "\n\n"))
        (gnosis-add-thema-from-node)
        (should-not (nth 2 (car (gnosis-export-parse-themata))))
        (insert "Question")
        (call-interactively (key-binding (kbd "C-c C-c")))
        (dotimes (_ 2)
          (should (equal (list (list "Question" (list answer)))
                         (gnosis-select '[keimenon answer] 'themata)))
          (should (equal '("[[id:root][Source]]") (gnosis-select 'parathema 'extras nil t)))
          (gnosis-edit-thema (car (gnosis-select 'id 'themata nil t)))
          (call-interactively (key-binding (kbd "C-c C-c"))))))))

(ert-deftest gnosis-test-from-node-refusals-have-no-effects ()
  "Refuse a missing source ID and selections one basic answer cannot hold.
Source, selection, windows and data stay as they were."
  (pcase-dolist
      (`(,label ,text ,selection)
       `((not-org ,(concat gnosis-test-from-node--root "Body") nil)
         (no-id "* No ID\nBody" nil)
         (sibling-id "* Sibling\n:PROPERTIES:\n:ID: sibling\n:END:\n* No ID\nBody" nil)
         ,@(mapcar (lambda (selection) (list selection gnosis-test-from-node--root selection))
                   '("Alpha\n- Beta" "Alpha\n- \nBeta" "- Alpha"
                     "Alpha\n** Nested\nBeta" "Alpha\n** Parathema\nInjected"
                     "Alpha\n* Thema\n:PROPERTIES:\n:GNOSIS_ID: NEW\n:GNOSIS_TYPE: basic\n:END:\n** Answer\nInjected"
                     "   \n  "))))
    (ert-info ((format "%s" label))
      (gnosis-test-from-node--with-source text
        (when (eq label 'not-org) (fundamental-mode))
        (when selection (gnosis-test-from-node--select selection))
        (let ((state (lambda () (list (current-buffer) (buffer-string) (point) (mark t)
                                      mark-active register-alist)))
              (windows (current-window-configuration)))
          (let ((before (funcall state)))
            (should-error (gnosis-add-thema-from-node) :type 'user-error)
            (should (equal before (funcall state))))
          (should (compare-window-configurations windows (current-window-configuration)))
          (should-not (get-buffer "*Gnosis NEW*"))
          (should-not (gnosis-select 'id 'themata)))))))

(ert-deftest gnosis-test-from-node-preserve-draft ()
  "Neither creation entry point may erase an existing unsaved draft."
  (gnosis-test-from-node--with-source (concat gnosis-test-from-node--root "Body")
    (gnosis-add-thema-from-node)
    (insert "Keep this draft")
    (let ((text (buffer-string))
          (saved-register (get-register :gnosis-edit)))
      (should-error (gnosis-add-thema "basic") :type 'user-error)
      (should (equal text (buffer-string)))
      (should (eq saved-register (get-register :gnosis-edit)))
      (select-window (next-window))
      (should-error (gnosis-add-thema-from-node) :type 'user-error)
      (should (equal text (with-current-buffer "*Gnosis NEW*" (buffer-string))))
      (should (eq saved-register (get-register :gnosis-edit))))))

(ert-deftest gnosis-test-from-node-cancel ()
  "Cancel returns to the unmodified source and does not create a thema."
  (gnosis-test-from-node--with-source (concat gnosis-test-from-node--root "Body")
    (set-buffer-modified-p nil)
    (let ((source (current-buffer)) (position (point)))
      (gnosis-add-thema-from-node)
      (insert "Abandoned question")
      (gnosis-edit-quit)
      (should (eq source (current-buffer)))
      (should (= position (point)))
      (should-not (buffer-modified-p))
      (should-not (get-buffer "*Gnosis NEW*"))
      (should-not (gnosis-select 'id 'themata)))))

(provide 'gnosis-test-from-node)
;;; gnosis-test-from-node.el ends here
