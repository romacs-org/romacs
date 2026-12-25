;;; vc-change-hunk.el --- Hunk coordinates and patch selection  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A hunk is a plist: its :header (the @@ line) and :body text, :old and
;; :new, the lines it starts at on each side, and :lines, nil or the
;; inclusive indices (FROM . TO) of the body lines selected.  A view reads
;; one from its buffer (`vc-change-read-hunk') before it asks anything, so
;; what is applied is what was asked about, however the buffer changed.

;;; Code:

(require 'cl-lib)
(require 'vc-change-patch)

(defun vc-change--hunk-data (header)
  "Return the starting lines in HEADER as (:hunk t :old LINE :new LINE)."
  (save-match-data
    (if (string-match "\\`@@ -\\([0-9]+\\)\\(?:,[0-9]+\\)? \\+\\([0-9]+\\)" header)
        (list :hunk t :old (string-to-number (match-string 1 header))
              :new (string-to-number (match-string 2 header)))
      (list :hunk t :old 1 :new 1))))

(defun vc-change--hunk-context-start (header)
  "Return the index of the context after HEADER's closing @@, or nil."
  (save-match-data
    (when (and (string-match "\\`@@ [^@]* @@ ?" header)
               (< (match-end 0) (length header)))
      (match-end 0))))

(defun vc-change--hunk-origin (data prefix)
  "Return (SIDE START SKIP) for a line with PREFIX in hunk DATA.
Count from START on SIDE, ignoring lines whose prefix is in SKIP."
  (if (eq prefix ?-)
      (list 'base (plist-get data :old) '(?+ ?\\))
    (list 'target (plist-get data :new) '(?- ?\\))))

(defun vc-change--hunk-bounds (body end beg limit)
  "Return inclusive positions shared by [BODY, END) and [BEG, LIMIT), or nil."
  (let ((first (max body beg))
        (after (min end limit)))
    (when (< first after) (cons first (1- after)))))

(defun vc-change--hunk-new-lines (hunk)
  "The lines HUNK's target side has: its context and added lines."
  (cl-loop for line in (split-string (plist-get hunk :body) "\n" t)
           when (memq (aref line 0) '(?\s ?+)) collect (substring line 1)))

(defun vc-change--hunk-patch (entry hunk &optional reverse)
  "ENTRY's patch with only HUNK, whole, or the changes of its selected
lines, to be applied backward if REVERSE."
  (let ((header (plist-get hunk :header)) (body (plist-get hunk :body)))
    (pcase (plist-get hunk :lines)
      ('nil (concat (vc-change--patch-header entry) header "\n" body))
      (`(,from . ,to)
       (concat (vc-change--patch-header entry t)
               (or (save-match-data
                     (vc-change-hunk-subset header (split-string body "\n" t) from to reverse))
                   (user-error "No change in the region")))))))

(provide 'vc-change-hunk)
;;; vc-change-hunk.el ends here
