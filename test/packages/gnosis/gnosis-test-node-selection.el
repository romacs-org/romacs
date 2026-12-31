;;; gnosis-test-node-selection.el --- Exact node selection -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Use indexed Org files, not fabricated rows, to check selection and visits.

;;; Code:

(require 'ert)
(require 'gnosis-test-helpers)
(require 'gnosis-nodes)
(require 'gnosis-journal)

(defmacro gnosis-test-node-selection--with-vault (&rest body)
  "Run BODY with disposable indexed files and visiting buffers."
  (declare (indent 0) (debug t))
  `(gnosis-test-with-db
     (let ((gnosis-nodes-dir (expand-file-name "nodes" gnosis-dir))
           (gnosis-journal-dir (expand-file-name "journal" gnosis-dir))
           (gnosis-journal-file nil)
           (org-id-track-globally nil)
           (org-id-locations nil)
           (make-backup-files nil)
           (create-lockfiles nil))
       (make-directory gnosis-nodes-dir t)
       (make-directory gnosis-journal-dir t)
       (unwind-protect
           (save-window-excursion ,@body)
         (dolist (buffer (buffer-list))
           (when (and (buffer-file-name buffer)
                      (file-in-directory-p (buffer-file-name buffer) gnosis-dir))
             (with-current-buffer buffer (set-buffer-modified-p nil))
             (kill-buffer buffer)))))))

(defun gnosis-test-node-selection--file (name id title &optional tags body journal)
  "Write and index NAME with ID, TITLE, TAGS and BODY.
When JOURNAL is non-nil, use the journal directory and index."
  (let ((file (expand-file-name name (if journal gnosis-journal-dir
                                     gnosis-nodes-dir))))
    (with-temp-file file
      (insert (format ":PROPERTIES:\n:ID: %s\n:END:\n#+title: %s\n#+filetags: %s\n\n%s"
                      id title (or tags "") (or body ""))))
    (gnosis-nodes-update-file file)
    file))

(ert-deftest gnosis-test-node-selection-title-helper-preserves-decoration ()
  "The legacy tagged-title helper maps selected labels, never strips text."
  (let* ((title "Org  #literal title")
         (gnosis-nodes-completing-read-func
          (lambda (_prompt values) (car (all-completions "" values)))))
    (should (equal title (gnosis-nodes-find--with-tags
                         nil `((,title "(\"tag\")")))))))

(ert-deftest gnosis-test-node-selection-duplicate-find-and-insert ()
  "Plain/tagged pickers retain namesake IDs for root and heading targets."
  (dolist (show-tags '(nil t))
    (gnosis-test-node-selection--with-vault
      (gnosis-test-node-selection--file
       "first.org" "first" "Shared" ":same:"
       "* Child\n:PROPERTIES:\n:ID: first-child\n:END:\n")
      (let* ((file (gnosis-test-node-selection--file
                    "second.org" "second" "Shared" ":same:"
                    "* Child\n:PROPERTIES:\n:ID: second-child\n:END:\n"))
             (gnosis-nodes-show-tags show-tags))
        (dolist (target '("second" "second-child"))
          (let* ((title (if (equal target "second") "Shared" "Shared:Child"))
                 (gnosis-nodes-completing-read-func
                  (lambda (_prompt values)
                    (or (seq-find (lambda (label)
                                    (and (string-prefix-p title label)
                                         (string-match-p "second.org" label)))
                                  (all-completions "" values))
                        ;; A baseline title-only picker cannot identify either file.
                        title))))
            (call-interactively #'gnosis-nodes-find)
            (should (equal buffer-file-name file))
            (should (equal (org-id-get) target))
            (with-temp-buffer
              (org-mode)
              (gnosis-nodes-insert nil)
              (goto-char (point-min))
              (should (equal (org-element-property :path (org-element-context)) target))
              (should (equal (buffer-string) (format "[[id:%s][%s]]" target title))))))))))

(ert-deftest gnosis-test-node-selection-link-picker ()
  "Loading org-id must not replace Note with an outline or raw ID prompt."
  (gnosis-test-node-selection--with-vault
    (gnosis-test-node-selection--file "source.org" "chosen" "Βίος")
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (org-mode)
      (execute-kbd-macro (kbd "C-c C-l Note RET Βίος RET"))
      (should (equal (buffer-string) "[[id:chosen][Βίος]]")))))

(ert-deftest gnosis-test-node-selection-backlinks-retain-id ()
  "Backlinks do not escape their filtered set through a title lookup."
  (gnosis-test-node-selection--with-vault
    (gnosis-test-node-selection--file "first.org" "first" "Shared")
    (let ((file (gnosis-test-node-selection--file
                 "second.org" "second" "Shared" nil "[[id:target][Target]]\n"))
          (destination (gnosis-test-node-selection--file "target.org" "target" "Target")))
      (find-file destination)
      (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "Shared")))
        (call-interactively #'gnosis-nodes-visit-backlinks))
      (should (equal buffer-file-name file))
      (should (equal (org-id-get) "second")))))

(ert-deftest gnosis-test-node-selection-new-title-still-creates ()
  "An unmatched title creates a draft, with its exact literal title."
  (gnosis-test-node-selection--with-vault
    (let* ((title "New: [α]  #literal")
           (gnosis-nodes-timestring nil)
           (gnosis-nodes-templates '(("Empty" . (lambda () ""))))
           (gnosis-nodes-completing-read-func (lambda (&rest _) title)))
      (call-interactively #'gnosis-nodes-find)
      (should (buffer-modified-p))
      (should (equal (cadr (assoc "TITLE" (org-collect-keywords '("TITLE")))) title))
      (should (org-id-get))
      (should-not (file-exists-p buffer-file-name)))))

(ert-deftest gnosis-test-node-selection-insertion-descriptions-and-origin ()
  "Node/journal insertion keeps exact labels and custom/region descriptions."
  (dolist (journal '(nil t))
    (gnosis-test-node-selection--with-vault
      (let* ((title "Literal: [α]  #tag")
             (file (gnosis-test-node-selection--file
                    "source.org" "source" title ":tag:"
                    "* Origin\nInsert here.\n* Hidden\nKeep.\n" journal))
             (gnosis-nodes-show-tags t)
             (gnosis-nodes-completing-read-func
              (lambda (_prompt collection) (car (all-completions "" collection)))))
        (find-file file)
        (search-forward "* Origin") (org-narrow-to-subtree)
        (search-forward "Insert here.")
        (let ((start (point)) (min (point-min)))
          (gnosis-nodes-insert nil journal)
          (should (= min (point-min)))
          (should (buffer-narrowed-p))
          (should (equal (buffer-substring start (point))
                         (format "[[id:source][%s]]" title)))
          (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "Custom α")))
            (gnosis-nodes-insert t journal))
          (should (string-match-p "\\[\\[id:source\\]\\[Custom α\\]\\]" (buffer-string)))
          (let ((transient-mark-mode t))
            (insert "Region description")
            (push-mark (- (point) (length "Region description")) t t)
            (gnosis-nodes-insert nil journal))
          (should (string-match-p "\\[\\[id:source\\]\\[Region description\\]\\]" (buffer-string))))))))

(ert-deftest gnosis-test-node-selection-empty-filter-does-not-create ()
  "An empty tag filter cannot select a global namesake or create a draft."
  (gnosis-test-node-selection--with-vault
    (gnosis-test-node-selection--file "known.org" "known" "Known")
    (with-temp-buffer
      (org-mode)
      (insert "Origin draft")
      (let ((origin (current-buffer))
            (gnosis-nodes-completing-read-func (lambda (&rest _) "Known")))
        (should-error (gnosis-nodes-find-by-tag "missing") :type 'user-error)
        (should (eq (current-buffer) origin))
        (should (equal (buffer-string) "Origin draft"))))))

(defun gnosis-test-node-selection--created-link (same)
  "Check insertion origin after creation next to the SAME unindexed name."
  (gnosis-test-node-selection--with-vault
    (let* ((file (gnosis-test-node-selection--file
                  (if same "Created.org" "origin.org") "root"
                  (if same "Created" "Origin") nil
                  "* Child\n:PROPERTIES:\n:ID: child\n:END:\nInsert here.\n* Other\nKeep.\n"))
           (gnosis-nodes-timestring nil)
           (gnosis-nodes-completing-read-func (lambda (&rest _) "Created")))
      (when same (gnosis--delete 'nodes))
      (find-file file)
      (search-forward "* Child") (org-narrow-to-subtree)
      (search-forward "Insert here.")
      (let ((origin (current-buffer)) (min (point-min)) (start (point)))
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) (ert-fail "Unexpected prompt")))
                  ;; Keep the SAME file unindexed, as an encrypted note is.
                  ((symbol-function 'gnosis-nodes-refresh) #'ignore))
          (gnosis-nodes-insert nil))
        (should (eq origin (current-buffer)))
        (should (= min (point-min)))
        (should (buffer-narrowed-p))
        (goto-char start)
        (let ((id (org-element-property :path (org-element-context))))
          (should (stringp id))
          (should-not (member id '("nil" "child")))
          (if same
              (progn
                (should-not (equal id "root"))
                (should-not (gnosis-nodes-select 'file 'nodes '(= id "root")))
                (should (equal (gnosis-get 'file 'nodes `(= id ,id)) "Created-2.org")))
            (should (gnosis-nodes-select 'file 'nodes `(= id ,id)))))
        (should (file-exists-p (expand-file-name "Created.org" gnosis-nodes-dir)))))))

(ert-deftest gnosis-test-node-selection-same-file-creation-uses-new-id ()
  "An unindexed file in use must keep its own root ID and child untouched."
  (gnosis-test-node-selection--created-link t))

(provide 'gnosis-test-node-selection)
;;; gnosis-test-node-selection.el ends here
