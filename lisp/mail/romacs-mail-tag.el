;;; romacs-mail-tag.el --- Tag changes for the mail that was shown -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; A change is for the mail a view showed, never for what comes later: a row
;; and a thread name their messages, a list of any length says which it had
;; (`seen', doc/mail-protocol.org).  When that is not the mail any more, the
;; daemon changes nothing.

;;; Code:

(require 'romacs-mail)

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
  (romacs-mail--tag (list "change" terms) add remove
                    (and told (lambda (count) (when (eql count 0) (romacs-mail--notify "No tag changed"))))))

(defun romacs-mail-tag-query (query add remove &optional seen)
  "Apply ADD and REMOVE tag lists to the messages QUERY matches, if any.
With SEEN, which messages a search for it said it showed, to those: when
others match by now, nothing changes and that is said."
  (romacs-mail--tag (append (list "query" query) (and seen (list "shown" t "seen" seen))) add remove))

(defun romacs-mail--look-again ()
  "What to say when the mail this view shows has changed."
  (let ((refresh (intern (concat (string-remove-suffix "-mode" (symbol-name major-mode)) "-refresh"))))
    (if (commandp refresh) (substitute-command-keys (format "The list has changed; press \\[%s] and look again" refresh))
      "This mail has changed: look at it again")))

(defun romacs-mail--tag (which add remove &optional done)
  "Apply ADD and REMOVE tag lists to the mail WHICH says, `tag' parameters.
DONE is called with how many messages changed."
  (let ((again (romacs-mail--look-again)))
    (romacs-mail-request
     "tag" (apply #'romacs-agent-rpc-object
                  "utc_offset" (romacs-mail-utc-offset) "add" (vconcat add) "remove" (vconcat remove) which)
     (lambda (result err)
       (cond ((member (romacs-mail-error-kind err) '("changed" "not_found")) (romacs-mail--notify again 'error))
             (err (romacs-mail--notify (format "Tag failed: %s" (romacs-mail-error-text err)) 'error))
             (done (funcall done (gethash "messages" result))))))))

(provide 'romacs-mail-tag)
;;; romacs-mail-tag.el ends here
