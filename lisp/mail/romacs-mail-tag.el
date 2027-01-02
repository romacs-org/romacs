;;; romacs-mail-tag.el --- Tag changes for the mail that was shown -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; A change is for the mail a view showed, never for what comes later: a row
;; and a thread name their messages, a list of any length says which it had
;; (`seen', doc/mail-protocol.org).  When that is not the mail any more, the
;; daemon changes nothing.

;;; Code:

(require 'romacs-mail)

(defvar-local romacs-mail-tag-visit nil
  "Identity of a viewer visit, a fresh list kept across refreshes.
Its car is t while fetching, a callback while hidden, then nil.
Its tail holds queries naming mail marked unread since that opening.")

(defun romacs-mail-tag--shown (window)
  "Finish a deferred read when WINDOW first shows the current visit."
  (when (eq (window-buffer window) (current-buffer))
    (remove-hook 'window-buffer-change-functions #'romacs-mail-tag--shown t)
    (let* ((visit romacs-mail-tag-visit) (read (car visit)))
      (when (functionp read)
        (setcar visit nil)
        (unwind-protect (funcall read) (romacs-mail-tag-end-visit visit))))))

(defun romacs-mail-tag-on-display (visit visible read)
  "Run READ once for VISIT if VISIBLE, otherwise on first display."
  (when (and (car visit) (eq visit romacs-mail-tag-visit))
    (if visible
        (progn (setcar visit nil) (funcall read))
      (setcar visit read)
      (add-hook 'window-buffer-change-functions #'romacs-mail-tag--shown nil t))))

(defun romacs-mail-tag-end-visit (visit &optional failed)
  "Release VISIT's exceptions unless waiting for display.  FAILED cancels it."
  (when (and visit (or failed (not (functionp (car visit)))))
    (setcar visit nil)
    (setcdr visit nil)))

(defun romacs-mail-tag-read-terms (names except)
  "The query of NAMES less the named queries EXCEPT, all by message identity."
  (let ((terms (romacs-mail-names-terms names)))
    (if except (format "(%s) and not (%s)" terms (string-join except " or ")) terms)))

(defun romacs-mail-names-terms (names)
  "The query of exactly the mails NAMES, or nil without any."
  (and names (mapconcat (lambda (name) (romacs-mail-term 'id name)) names " or ")))

(defun romacs-mail-tag-message (name add remove)
  "Apply ADD and REMOVE tag lists to the mail NAME."
  (romacs-mail-tag-named (romacs-mail-term 'id name) add remove))

(defun romacs-mail-tag-named (terms add remove &optional told)
  "Apply ADD and REMOVE tag lists to the mail of TERMS, a query by names.
When one names no mail, nothing changes and that is said.  TOLD, for a
command, says also that all of it was so already."
  ;; A newer explicit unread wins even while the viewer is still opening.
  (when (member "unread" add)
    (dolist (buf (buffer-list))
      (let ((visit (buffer-local-value 'romacs-mail-tag-visit buf)))
        (when (car visit) (push terms (cdr visit))))))
  (romacs-mail--tag (list "change" terms) add remove
                    (and told (lambda (count) (when (eql count 0) (romacs-mail--notify "No tag changed"))))))

(defun romacs-mail-tag-query (query add remove &optional seen failed)
  "Apply ADD and REMOVE tag lists to the messages QUERY matches, if any.
With SEEN, which messages a search for it said it showed, to those: when
others match by now, nothing changes and that is said.
Call FAILED with no arguments on error."
  (romacs-mail--tag (append (list "query" query) (and seen (list "shown" t "seen" seen))) add remove nil failed))

(defun romacs-mail--look-again ()
  "What to say when the mail this view shows has changed."
  (let ((refresh (intern (concat (string-remove-suffix "-mode" (symbol-name major-mode)) "-refresh"))))
    (if (commandp refresh) (substitute-command-keys (format "The list has changed; press \\[%s] and look again" refresh))
      "This mail has changed: look at it again")))

(defun romacs-mail--tag (which add remove &optional done failed)
  "Apply ADD and REMOVE tag lists to the mail WHICH says, `tag' parameters.
Call DONE with how many messages changed, or FAILED with no arguments on error."
  (let ((again (romacs-mail--look-again)))
    (romacs-mail-request
     "tag" (apply #'romacs-rpc-object
                  "utc_offset" (romacs-mail-utc-offset) "add" (vconcat add) "remove" (vconcat remove) which)
     (lambda (result err)
       (when (and err failed) (funcall failed))
       (cond ((member (romacs-mail-error-kind err) '("changed" "not_found")) (romacs-mail--notify again 'error))
             (err (romacs-mail--notify (format "Tag failed: %s" (romacs-mail-error-text err)) 'error))
             (done (funcall done (gethash "messages" result))))))))

(provide 'romacs-mail-tag)
;;; romacs-mail-tag.el ends here
