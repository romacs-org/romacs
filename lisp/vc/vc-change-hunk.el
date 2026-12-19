;;; vc-change-hunk.el --- Hunk coordinates and patch selection  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A selection names the hunk header, body text and inclusive line
;; indices.  Without a selection the view can copy the hunk directly.

;;; Code:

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

(defun vc-change--hunk-patch (entry &optional selection reverse)
  "Return (FILE-HEADER . CONTENT) for ENTRY, or (user-error MESSAGE).
CONTENT is `whole' for a direct copy, or the cut hunk text for
SELECTION (HEADER BODY FROM TO), applied backward if REVERSE."
  (save-match-data
    (if (null selection)
        (cons (vc-change--patch-header entry) 'whole)
      (pcase-let ((`(,header ,body ,from ,to) selection))
        (condition-case err
            (if-let* ((cut (vc-change-hunk-subset header (split-string body "\n" t)
                                                  from to reverse)))
                (cons (vc-change--patch-header entry t) cut)
              '(user-error "No change in the region"))
          (user-error err))))))

(provide 'vc-change-hunk)
;;; vc-change-hunk.el ends here
