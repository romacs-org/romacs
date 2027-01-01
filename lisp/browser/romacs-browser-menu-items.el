;;; romacs-browser-menu-items.el --- Targets of a page click  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Purity: core

;;; Commentary:
;; A site may decline any click.  Only a matching reply from Chromium
;; and the end of the same click together make a menu.

;;; Code:

(defun romacs-browser--menu-step (click page input)
  "Next CLICK for PAGE given INPUT, a release or Chromium's targets.
A busy page can answer earlier presses first.  Keep the latest matching
record and leave unrelated replies alone."
  (cond
   ((not (eq page (plist-get click :page))) click)
   ((eq input 'release)
    (unless (plist-get click :released) (cons :released (cons t click))))
   ((consp input)
    ;; Chromium can round a point in any frame a pixel away.
    (let ((xy (plist-get click :xy)) (old (plist-get click :targets)))
      (if (and (equal (plist-get click :document) (plist-get input :document))
               (<= (abs (- (car xy) (plist-get input :x))) 1)
               (<= (abs (- (cdr xy) (plist-get input :y))) 1)
               (or (not old) (> (plist-get input :serial) (plist-get old :serial))))
          (plist-put (copy-sequence click) :targets input)
        click)))))

(defun romacs-browser--menu-word-p (word)
  "Whether WORD is short, printable and safe as a literal menu label."
  (and (stringp word) (< 0 (length word) 49)
       (not (string-prefix-p "--" word))
       (not (string-match-p "[[:cntrl:]\u061c\u200e\u200f\u2028-\u202e\u2066-\u2069]" word))))

(defun romacs-browser--menu-permit (target action)
  "Whether TARGET permits ACTION, returning its allowed value or nil.
Chromium reports even a password's masked selection.  Its edit flags
are authoritative for Cut (4), Copy (8) and Paste (16).  An omitted
target counts as absent."
  (let* ((flags (or (plist-get target :edit-flags) 0))
         (editable (plist-get target :editable))
         (omitted (plist-get target :omitted))
         (text (lambda (key name)
                 (let ((value (plist-get target key)))
                   (and (not (member name omitted)) (stringp value)
                        (not (string-empty-p value)) value))))
         (web (lambda (url) (or (string-prefix-p "https://" url) (string-prefix-p "http://" url)))))
    (pcase action
      ('cut (and editable (/= 0 (logand flags 4)) (funcall text :selection "selection")))
      ('copy (and (/= 0 (logand flags 8)) (funcall text :selection "selection")))
      ('paste (and editable (/= 0 (logand flags 16)) t))
      ('replace (and editable (funcall text :misspelling "misspelling")))
      ('open-link (let ((url (funcall text :link "link")))
                    (and url (or (funcall web url) (string-prefix-p "file://" url)) url)))
      ('copy-link (funcall text :raw-link "raw-link"))
      ('save-image (let ((url (funcall text :image "image")))
                     (and url (or (funcall web url) (string-prefix-p "data:" url) (string-prefix-p "blob:" url)) url)))
      ('copy-image (funcall text :image "image")))))

(defun romacs-browser--menu-edits (target)
  "Spelling and editing groups for TARGET."
  (let ((copy (and (romacs-browser--menu-permit target 'copy) t)))
    (list
     (when (romacs-browser--menu-permit target 'replace)
       (delq nil (mapcar (lambda (word)
                           (when (romacs-browser--menu-word-p word)
                             (list 'romacs-browser-menu-replace word t)))
                         (plist-get target :suggestions))))
     (cond
      ((plist-get target :editable)
       (list (list 'romacs-browser-kill-region "Cut" (and (romacs-browser--menu-permit target 'cut) t))
             (list 'romacs-browser-kill-ring-save "Copy" copy)
             (list 'romacs-browser-yank "Paste" (romacs-browser--menu-permit target 'paste))))
      (copy '((romacs-browser-kill-ring-save "Copy" t)))))))

(defun romacs-browser--menu-items (target state)
  "Groups of (COMMAND LABEL ENABLED) for TARGET and page STATE."
  (let ((links (delq nil
                     (list (when (romacs-browser--menu-permit target 'open-link)
                             '(romacs-browser-menu-open-link "Open Link in New Buffer" t))
                           (when (romacs-browser--menu-permit target 'copy-link)
                             '(romacs-browser-menu-copy-link "Copy Link URL" t)))))
        (images (cond
                 ((member "image" (plist-get target :omitted)) '((nil "Image URL Unavailable" nil)))
                 ((romacs-browser--menu-permit target 'copy-image)
                  (list (list 'romacs-browser-menu-save-image "Save Image…"
                              (and (romacs-browser--menu-permit target 'save-image) t))
                        '(romacs-browser-menu-copy-image "Copy Image URL" t))))))
    (or (delq nil (append (romacs-browser--menu-edits target) (list links images)))
        (list (list (list 'romacs-browser-back "Back" (plist-get state :can-go-back))
                    (list 'romacs-browser-forward "Forward" (plist-get state :can-go-forward))
                    '(romacs-browser-reload "Reload" t))
              '((romacs-browser-copy-url "Copy Page URL" t))))))

(provide 'romacs-browser-menu-items)
;;; romacs-browser-menu-items.el ends here
