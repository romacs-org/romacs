;;; gnosis-test-org.el --- Tests for gnosis-org.el  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Free Software Foundation, Inc.

;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Tests for the pure org-mode parsing functions in gnosis-org.el.
;; All tests use `with-temp-buffer' + `org-mode' -- no database needed.

;;; Code:

(require 'ert)
(require 'org)

(require 'gnosis-org)

;;; ---- Group 3: gnosis-org--create-name ----

(ert-deftest gnosis-test-org-create-name-gpg ()
  "GPG suffix is appended when requested."
  (let ((name (gnosis-org--create-name "Test" "%Y" t)))
    (should (string-match-p "\\.org\\.gpg$" name))))

(ert-deftest gnosis-test-org-create-name-hash-stripped ()
  "Hash characters are removed from filename."
  (let ((name (gnosis-org--create-name "My #Title" "%Y")))
    (should-not (string-match-p "#" name))
    (should (string-match-p "My_Title" name))))

;;; ---- Group 6: gnosis-org--parse-headlines-recursive ----

(ert-deftest gnosis-test-org-parse-headlines-preserve-tree ()
  "Preserve exact node preorder, ownership, tags, links and the input tree."
  (dolist (root '(nil t))
    (with-temp-buffer
      (org-mode)
      (when root
        (insert ":PROPERTIES:\n:ID: root\n:END:\n"))
      (insert "#+TITLE: Root [[id:title][Ω]]\n#+FILETAGS: :file:shared:\n"
              "#+begin_example\n#+FILETAGS: :literal:\n#+end_example\n"
              "#+FILETAGS: shared later\n"
              "* No ID :bridge:shared:\n[[id:bridge-link]]\n"
              "** [[id:branch-title][Branch]] :own:shared:after:\n"
              ":PROPERTIES:\n:ID: branch\n:END:\n"
              "*** No ID either :between:own:\n[[id:nested-link]]\n"
              "**** [[id:deep-title][Deep α]] :leaf:own:last:\n"
              ":PROPERTIES:\n:ID: deep\n:END:\n"
              "*** Cousin :cousin:\n:PROPERTIES:\n:ID: cousin\n:END:\n"
              "* Other :other:\n:PROPERTIES:\n:ID: other\n:END:\n"
              "** Empty branch :unused:\n")
      (let* ((parsed (org-element-parse-buffer))
             (print-circle t)
             (print-level nil)
             (print-length nil)
             (before (prin1-to-string parsed))
             (prefix (if root "Root Ω:" ""))
             (parent (if root "root" 0))
             (expected
              (append
               (when root
                 '((:title "Root Ω" :id "root" :tags ("file" "shared" "later")
                    :master 0 :level 0)))
               `((:id "branch" :title ,(concat prefix "Branch")
                  :tags ("file" "shared" "later" "bridge" "own" "after")
                  :master ,parent :level 2)
                 (:id "deep" :title ,(concat prefix "Branch:Deep α")
                  :tags ("file" "shared" "later" "bridge" "own" "after"
                         "between" "leaf" "last")
                  :master "branch" :level 4)
                 (:id "cousin" :title ,(concat prefix "Branch:Cousin")
                  :tags ("file" "shared" "later" "bridge" "own" "after" "cousin")
                  :master "branch" :level 3)
                 (:id "other" :title ,(concat prefix "Other")
                  :tags ("file" "shared" "later" "other")
                  :master ,parent :level 1)))))
        (should (equal (gnosis-org-buffer-data parsed) expected))
        (should (equal (prin1-to-string parsed) before))
        (should (equal (gnosis-org-collect-id-links parsed)
                       (append (when root '(("bridge-link" . "root")))
                               '(("branch-title" . "branch")
                                 ("nested-link" . "branch")
                                 ("deep-title" . "deep")))))
        ;; Reusing the same AST must give the same complete result.
        (should (equal (gnosis-org-buffer-data parsed) expected))
        (should (equal (prin1-to-string parsed) before))))))

;;; ---- Group 7: gnosis-org-buffer-data ----

(ert-deftest gnosis-test-org-buffer-data-journal-migration ()
  "Single file with file-level ID and multiple dated entries."
  (with-temp-buffer
    (org-mode)
    (insert ":PROPERTIES:\n:ID: journal-root\n:END:\n")
    (insert "#+TITLE: Journal\n\n")
    (insert "* 2026-03-01\n:PROPERTIES:\n:ID: day-01\n:END:\nEntry one.\n\n")
    (insert "* 2026-03-02\n:PROPERTIES:\n:ID: day-02\n:END:\nEntry two.\n\n")
    (insert "* 2026-03-03\n:PROPERTIES:\n:ID: day-03\n:END:\nEntry three.\n\n")
    (let ((data (gnosis-org-buffer-data)))
      ;; topic + 3 headlines = 4 entries
      (should (= 4 (length data)))
      ;; First is the topic
      (should (string= "journal-root" (plist-get (car data) :id)))
      (should (string= "Journal" (plist-get (car data) :title)))
      ;; Each headline has correct master
      (dolist (entry (cdr data))
        (should (string= "journal-root" (plist-get entry :master)))))))

;;; ---- Group 8: gnosis-org-collect-id-links ----

(ert-deftest gnosis-test-org-collect-id-links-native-syntax ()
  "Only native ID links contribute edges, not descriptions or literals."
  (with-temp-buffer
    (org-mode)
    (insert ":PROPERTIES:\n:ID: root\n:END:\n#+title: Links\n\n"
            "[[https://example.org][id:not-a-target]]\n"
            "[[file:guide.org][id:not-a-file-target]]\n"
            "#+begin_src org\n[[id:source-only]]\n#+end_src\n"
            "#+begin_example\n[[id:example-only]]\n#+end_example\n"
            "~[[id:verbatim-only]]~ and =[[id:code-only]]=\n"
            "[[id:described][Real description]] [[id:bracketed]]\n"
            "id:plain\n<id:angle>\n")
    (should (equal (gnosis-org-collect-id-links)
                   '(("described" . "root") ("bracketed" . "root")
                     ("plain" . "root") ("angle" . "root"))))))

(ert-deftest gnosis-test-org-collect-id-links-nearest-owner ()
  "Links belong to their beginning's nearest ID, including heading links."
  (with-temp-buffer
    (org-mode)
    (insert "#+title: Rootless\n\n[[id:unowned]]\n"
            "* Parent\n:PROPERTIES:\n:ID: parent\n:END:\n"
            "** No ID\n[[id:inherited]]\n"
            "*** [[id:heading][Child]]\n:PROPERTIES:\n:ID: child\n:END:\n"
            "[[id:multiline][Description\n* not a new link owner]]\n"
            "* Sibling without ID\n[[id:also-unowned]]\n")
    (goto-char (point-min))
    (should (equal (gnosis-org-collect-id-links)
                   '(("inherited" . "parent") ("heading" . "child")
                     ("multiline" . "child"))))
    (should (= (point) (point-min)))))

(ert-deftest gnosis-test-org-parse-buffer-refreshes-and-resets-todo-options ()
  "Reusable parse buffer honours per-file `#+TODO:' without leaking across files."
  (let* ((dir (make-temp-file "gnosis-org-todo-" t))
         (custom-file (expand-file-name "custom.org" dir))
         (normal-file (expand-file-name "normal.org" dir)))
    (unwind-protect
        (progn
          (with-temp-file custom-file
            (insert "#+TITLE: Cardiology\n"
                    "#+todo: LEARN | MASTERED\n\n"
                    "* LEARN Murmurs\n"
                    ":PROPERTIES:\n:ID: murmur-1\n:END:\n"))
          (with-temp-file normal-file
            (insert "#+TITLE: General\n\n"
                    "* LEARN Something\n"
                    ":PROPERTIES:\n:ID: normal-1\n:END:\n"))
          (gnosis-org-with-parse-buffer
            (let* ((custom-info (gnosis-org-get-file-info custom-file))
                   (custom-entry (car custom-info))
                   (normal-info (gnosis-org-get-file-info normal-file))
                   (normal-entry (car normal-info)))
              (should (equal (plist-get custom-entry :id) "murmur-1"))
              (should (equal (plist-get custom-entry :title) "Murmurs"))
              (should (equal (plist-get normal-entry :id) "normal-1"))
              (should (equal (plist-get normal-entry :title) "LEARN Something")))))
      (delete-directory dir t))))

(provide 'gnosis-test-org)

;;; gnosis-test-org.el ends here
