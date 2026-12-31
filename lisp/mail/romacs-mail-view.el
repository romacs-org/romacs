;;; romacs-mail-view.el --- What a mail view shows and asks -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; A view of mail, such as a list or a thread, says here what it shows, and
;; asks the daemon through `romacs-mail-view-request': only the answer to what
;; it asked last is for it, and a search it asked before is given up.

;;; Code:

(require 'romacs-key-hint)
(require 'romacs-view-keys)
(require 'romacs-mail)
(require 'romacs-mail-find)
(require 'romacs-mail-point)

;;; What they show

(defvar-local romacs-mail-context-function nil
  "Function of no argument returning what this mail view shows, for agents: a
plist of its `:kind', a string, and what that kind has.")

(defun romacs-mail-view-hints (commands room &optional filter)
  "Fit COMMANDS in ROOM columns, keeping the menu key.
With FILTER, the first command clears it and may stand alone."
  (let ((hints (romacs-view-keys-hints commands room 'romacs-mail-muted)))
    (when (and filter (not (string-empty-p hints)) (get-text-property 0 'romacs-pane-reserve hints))
      (let ((clear (romacs-key-hints (take 1 commands) 'romacs-mail-muted room)))
        (unless (string-empty-p clear) (setq hints clear))))
    (if (and room (> (string-width hints) room)) "" hints)))

(defun romacs-mail-view-header (line)
  "LINE as a header line that starts at the page's edge, as the rows under it."
  (romacs-key-hint-escape-percent (concat (propertize " " 'display '(space :align-to 0)) line)))

;;; What they ask

(defvar-local romacs-mail-view--asked nil
  "The newest request of each key whose reply this view takes, an alist.
It is there until answered, and a change of mode forgets it.  A key is the
request's method, or says too which of several of one method it is.")

(defun romacs-mail-view-forget (key)
  "Take no reply to what this view last asked by KEY."
  (setf (alist-get key romacs-mail-view--asked nil t #'equal) nil))

(defun romacs-mail-view-asked-p (method &optional purpose)
  "Whether this view awaits METHOD, for PURPOSE if given."
  (when-let* ((request (alist-get method romacs-mail-view--asked nil nil #'equal)))
    (or (null purpose) (eq purpose (car request)))))

(defun romacs-mail--cancel (conn id)
  "Have the daemon at CONN stop work on the search ID, nil when none was sent."
  (when (and (integerp id) (romacs-mail-connected-p) (eq conn romacs-mail--conn)
             (romacs-mail-find-capable-p "cancel"))
    (romacs-mail-request "cancel" (romacs-agent-rpc-object "id" id))))

(defun romacs-mail-view-end-search ()
  "Have the daemon give up the search this view waits for: nobody wants it."
  (when-let* ((asked (cdr (alist-get "search" romacs-mail-view--asked nil nil #'equal))))
    ;; First: the connection can drop in the cancel, and nobody waits by then.
    (romacs-mail-view-forget "search")
    (romacs-mail--cancel (car asked) (cdr asked))))

(defun romacs-mail-view-request (method params callback &optional key dropped purpose)
  "Send METHOD with PARAMS for this view, then CALLBACK in it with (RESULT ERROR).
A reply to a request before the last by KEY, METHOD unless given, or to a
mode before this, is not for it: DROPPED, unless nil, gets that RESULT.
A `search' before by KEY is cancelled.  PURPOSE is a symbol identifying
what this request is for until it is answered or forgotten."
  (let* ((view (current-buffer)) (key (or key method)) (request (list purpose))
         (before (cdr (alist-get key romacs-mail-view--asked nil nil #'equal))))
    (setf (alist-get key romacs-mail-view--asked nil nil #'equal) request)
    (when (equal method "search") (romacs-mail--cancel (car before) (cdr before)))
    (let ((id (romacs-mail-request
               method params
               (lambda (result err)
                 (if (not (and (buffer-live-p view)
                               (eq request (alist-get key (buffer-local-value 'romacs-mail-view--asked view) nil nil #'equal))))
                     (when dropped (funcall dropped result))
                   (with-current-buffer view
                     (romacs-mail-view-forget key)
                     (funcall callback result err)
                     (romacs-mail-point-drawn (and (not err) request))))))))
      (setcdr request (cons romacs-mail--conn id)))))

(defun romacs-mail-view-await (method)
  "Let the answer to what this view last asked by METHOD put another mail at
point: the user's command asked, and acts next on what that shows."
  (when-let* ((request (alist-get method romacs-mail-view--asked nil nil #'equal)))
    (romacs-mail-point-await request)))

(provide 'romacs-mail-view)
;;; romacs-mail-view.el ends here
