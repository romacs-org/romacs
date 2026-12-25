;;; romacs-mail-commands.el --- Mail commands every mail view shares -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; The commands notmuch binds in all its views, written once: tag changes
;; (`+', `-', `*', the `k' menu), copying (`c'), searching with completion
;; of each term (`s', `t', `j'; romacs-mail-find.el), sync and compose.
;; Each view says what is at point through `romacs-mail-target-function';
;; the views' keymaps bind these commands as notmuch does (lisp/mail/AGENTS.md).

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'crm)
(require 'keymap-popup)
(require 'romacs-mail)
(require 'romacs-mail-find)

(declare-function romacs-mail-search "romacs-mail-search" (query))

(defvar-local romacs-mail-target-function nil
  "Function of no argument returning what mail commands act on, the mail
`romacs-mail-point' gives.  A plist:
:query         the messages a tag change applies to (a row's thread, a
               message), by `romacs-mail-term'
:tags          their tags now
:all           the messages `*' tags: every one the view shows, as a
               query, or a function that returns it, nil when the view
               shows none, or refuses
:search        non-nil when `:all' is a search, which leaves out spam,
               deleted and muted mail that it does not name
:with-message  a function calling its argument with the message, as `show'
               gives it (now, or once the daemon sent it)
:stash         a plist of what `c' copies: :id :from :to :subject :path
               :tags :query.")

(defvar-local romacs-mail-next-function #'ignore
  "Function going to the next mail when a command rids the view of the one at
point, if there is one.  A view that still shows such mail has none.")

(defun romacs-mail--target ()
  "Return what the mail commands act on at point, or signal `user-error'."
  (or (and romacs-mail-target-function (funcall romacs-mail-target-function))
      (user-error "No message or thread here")))

;;; Tags and folders the index has

(defvar romacs-mail--tag-counts nil
  "Alist of (TAG . THREADS) for every tag, as the daemon's `tags' last said.")

(defvar romacs-mail--folders nil
  "Every folder `folder:' takes, as the daemon's `tags' last said.")

(defvar romacs-mail--tags-stale t
  "Non-nil when mail changed since the tags were last read.")

(defvar romacs-mail-tags-functions nil
  "Functions called with no argument once the tags were read anew.")

(defun romacs-mail-tags-refresh (&optional done)
  "Read every tag and folder from the daemon.
Then run `romacs-mail-tags-functions', and call DONE, if given, with the
error or nil."
  (setq romacs-mail--tags-stale nil)
  (romacs-mail-request
   "tags" (romacs-agent-rpc-object "utc_offset" (or (car (current-time-zone)) 0))
   (lambda (result err)
     (if (or err (not (hash-table-p result)))
         (setq romacs-mail--tags-stale t)
       (setq romacs-mail--tag-counts
             (mapcar (lambda (h) (cons (gethash "tag" h) (gethash "threads" h)))
                     (gethash "tags" result))
             romacs-mail--folders (append (gethash "folders" result) nil))
       (run-hooks 'romacs-mail-tags-functions))
     (when done (funcall done err)))))

(defun romacs-mail-known-tags ()
  "Every tag of the index as last read, reading them anew when mail changed."
  (when romacs-mail--tags-stale (romacs-mail-tags-refresh))
  (mapcar #'car romacs-mail--tag-counts))

(defun romacs-mail--tags-changed (_params)
  "Mark the tag list stale: mail changed."
  (setq romacs-mail--tags-stale t))

(add-hook 'romacs-mail-changed-functions #'romacs-mail--tags-changed)

;;; Reading queries and tags

(defvar romacs-mail-query-history nil "Mail queries read.")
(defvar romacs-mail-tag-history nil "Mail tags read.")

(defun romacs-mail-read-query (prompt &optional initial on-change allow-empty)
  "Read a mail query with PROMPT, completing each term; INITIAL is its start.
ON-CHANGE hears the query as it is typed (`romacs-mail-find-read-query'),
including empty input when ALLOW-EMPTY is non-nil."
  (romacs-mail-find-read-query prompt initial on-change allow-empty))

(defun romacs-mail-read-tags (prompt candidates)
  "Read tags with PROMPT, completing over CANDIDATES; a leading +/- is dropped."
  (let ((crm-separator "[ \t]+"))
    (delete "" (mapcar (lambda (tag) (string-trim tag "[+-]+" ""))
                       (completing-read-multiple prompt candidates nil nil nil 'romacs-mail-tag-history)))))

(defun romacs-mail-tag-changes (tokens)
  "The changes TOKENS name, (ADD . REMOVE): `+tag' adds, `-tag' removes, a
bare tag adds."
  (let ((add nil) (remove nil))
    (dolist (token tokens)
      (if (string-prefix-p "-" token) (push (substring token 1) remove)
        (push (string-remove-prefix "+" token) add)))
    (cons (delete "" (nreverse add)) (delete "" (nreverse remove)))))

(defun romacs-mail-read-tag-changes (prompt)
  "Read changes with PROMPT, as `romacs-mail-tag-changes' gives them."
  (let ((crm-separator "[ \t]+") (tags (romacs-mail-known-tags)))
    (romacs-mail-tag-changes
     (completing-read-multiple
      prompt (append (mapcar (lambda (tag) (concat "+" tag)) tags)
                     (mapcar (lambda (tag) (concat "-" tag)) tags))
      nil nil nil 'romacs-mail-tag-history))))

;;; Tagging

(defun romacs-mail--tag-target (add remove &optional target)
  "Apply ADD and REMOVE to TARGET, what was at point as tags were read, else is."
  (romacs-mail-tag-named (plist-get (or target (romacs-mail--target)) :query) add remove t))

(defun romacs-mail--dispose (add remove)
  "Apply ADD and REMOVE, which rid a view of the mail at point; go to the next."
  (romacs-mail--tag-target add remove)
  (funcall romacs-mail-next-function))

(defun romacs-mail--toggle-tag (tag)
  "Add TAG to what is at point, or remove it when there."
  (if (member tag (plist-get (romacs-mail--target) :tags))
      (romacs-mail--tag-target nil (list tag))
    (romacs-mail--tag-target (list tag) nil)))

(defun romacs-mail--prompt (what target)
  "A prompt for WHAT, naming the mail TARGET is: point can leave it meanwhile."
  (let ((subject (plist-get (plist-get target :stash) :subject)))
    (concat what (and (stringp subject) (format " (%s)" (truncate-string-to-width subject 40 nil nil t))) ": ")))

(defun romacs-mail-add-tag (tags &optional target)
  "Add TAGS, read with completion over every tag, to TARGET, what is at point."
  (interactive (let ((target (romacs-mail--target)))
                 (list (romacs-mail-read-tags (romacs-mail--prompt "Add tags" target) (romacs-mail-known-tags)) target)))
  (unless tags (user-error "No tag given"))
  (romacs-mail--tag-target tags nil target))

(defun romacs-mail-remove-tag (tags &optional target)
  "Remove TAGS, read with completion over its own, from TARGET, what is at point."
  (interactive (let ((target (romacs-mail--target)))
                 (list (romacs-mail-read-tags (romacs-mail--prompt "Remove tags" target) (plist-get target :tags)) target)))
  (unless tags (user-error "No tag given"))
  (romacs-mail--tag-target nil tags target))

(defun romacs-mail--all-shown (target)
  "The query of all that shows, as TARGET says, or a `user-error'."
  (let ((all (plist-get target :all)))
    (or (if (functionp all) (funcall all) all) (user-error "Nothing shown to tag"))))

(defun romacs-mail-tag-all (changes &optional target shown)
  "Apply CHANGES, (ADD . REMOVE), to every message the view shows.
TARGET and the query SHOWN are of what it showed as they were read."
  (interactive (let* ((target (romacs-mail--target)) (shown (romacs-mail--all-shown target)))
                 (list (romacs-mail-read-tag-changes "Tag all shown (+add -remove): ") target shown)))
  (unless (or (car changes) (cdr changes)) (user-error "No tag change given"))
  (let* ((target (or target (romacs-mail--target))) (all (romacs-mail--all-shown target)))
    (unless (equal all (or shown all)) (user-error "Other mail shows now than as the tags were read: tag it again"))
    (funcall (if (plist-get target :search) #'romacs-mail-tag-query #'romacs-mail-tag-named)
             all (car changes) (cdr changes) t)))

(defun romacs-mail-refuse-all (&optional asked)
  "Refuse to tag all a view shows: it shows only some of what it is of, as
when its drawing was interrupted, or not yet the filter ASKED."
  (user-error (if asked "The filter has no answer: wait, filter again or clear it to tag all shown"
                "Not all of this shows yet: read it again first")))

(defun romacs-mail-query-within (query terms)
  "QUERY narrowed to the messages any of TERMS (query strings) matches,
or nil when TERMS is empty."
  (and terms (format "(%s) and (%s)" query (string-join terms " or "))))

(defun romacs-mail-archive ()
  "Archive what is at point (`-inbox -unread +archived'), and go to the next."
  (interactive)
  (romacs-mail--dispose '("archived") '("inbox" "unread")))

(defun romacs-mail-toggle-unread ()
  "Toggle `unread' on what is at point."
  (interactive)
  (romacs-mail--toggle-tag "unread"))

(defun romacs-mail-toggle-flag ()
  "Toggle `flagged' on what is at point."
  (interactive)
  (romacs-mail--toggle-tag "flagged"))

(defun romacs-mail-spam ()
  "Mark what is at point spam (`+spam -inbox'), and go to the next."
  (interactive)
  (romacs-mail--dispose '("spam") '("inbox")))

(defun romacs-mail-not-spam ()
  "Take `spam' off what is at point."
  (interactive)
  (romacs-mail--tag-target nil '("spam")))

(defun romacs-mail-delete ()
  "Mark what is at point deleted (`+deleted -inbox'), and go to the next."
  (interactive)
  (romacs-mail--dispose '("deleted") '("inbox")))

(keymap-popup-define romacs-mail-tag-jump-map
  "Tag"
  :group "Tag what is at point"
  "a" ("Archive" romacs-mail-archive)
  "u" ("Toggle unread" romacs-mail-toggle-unread)
  "f" ("Toggle flag" romacs-mail-toggle-flag)
  "s" ("Spam" romacs-mail-spam)
  "S" ("Not spam" romacs-mail-not-spam)
  "d" ("Delete" romacs-mail-delete))

(defun romacs-mail-tag-jump ()
  "Pick a tag change for what is at point from a menu (notmuch's `k')."
  (interactive)
  (keymap-popup romacs-mail-tag-jump-map))

;;; Copying (stash)

(defun romacs-mail--stash (key)
  "Copy the target's stash KEY to the kill ring."
  (let* ((value (plist-get (plist-get (romacs-mail--target) :stash) key))
         (text (if (listp value) (string-join value " ") (and value (format "%s" value)))))
    (when (or (null text) (string-empty-p text)) (user-error "Nothing of that kind here"))
    (kill-new text)
    (message "Copied %s" text)))

(defun romacs-mail-stash-id ()
  "Copy the Message-ID (a thread's `thread:' term in a list)."
  (interactive)
  (romacs-mail--stash :id))

(defun romacs-mail-stash-from ()
  "Copy the sender."
  (interactive)
  (romacs-mail--stash :from))

(defun romacs-mail-stash-to ()
  "Copy the recipients."
  (interactive)
  (romacs-mail--stash :to))

(defun romacs-mail-stash-subject ()
  "Copy the subject."
  (interactive)
  (romacs-mail--stash :subject))

(defun romacs-mail-stash-path ()
  "Copy the message's file name."
  (interactive)
  (romacs-mail--stash :path))

(defun romacs-mail-stash-tags ()
  "Copy the tags."
  (interactive)
  (romacs-mail--stash :tags))

(defun romacs-mail-stash-query ()
  "Copy the view's query."
  (interactive)
  (romacs-mail--stash :query))

(keymap-popup-define romacs-mail-stash-map
  "Copy"
  :group "Copy to the kill ring"
  "i" ("Message-ID" romacs-mail-stash-id)
  "f" ("From" romacs-mail-stash-from)
  "t" ("To" romacs-mail-stash-to)
  "s" ("Subject" romacs-mail-stash-subject)
  "F" ("File name" romacs-mail-stash-path)
  "T" ("Tags" romacs-mail-stash-tags)
  "q" ("Query" romacs-mail-stash-query))

;;; The message itself

(defun romacs-mail--file-p (msg)
  "Whether the file message MSG was read from is there."
  (let ((path (gethash "path" msg)))
    (and (stringp path) (file-regular-p path) (file-readable-p path))))

(defun romacs-mail-with-file (msg fn)
  "Call FN with MSG, a message `show' gave, or as it is now if its file has moved.
Marking mail read renames the file, and what reads it has to have it: the
headers a view has are not all of them."
  (if (romacs-mail--file-p msg)
      (funcall fn msg)
    (romacs-mail-request
     "show" (romacs-agent-rpc-object "message" (romacs-mail-name msg))
     (lambda (result err)
       (let ((now (and (not err) (seq-first (gethash "messages" result)))))
         (if (and now (romacs-mail--file-p now))
             (funcall fn now)
           (romacs-mail--notify "The message's file is not there: look again" 'error)))))))

(defun romacs-mail--with-message (fn &optional target)
  "Call FN with the message of TARGET, else at point, as `show' gives it."
  (funcall (or (plist-get (or target (romacs-mail--target)) :with-message)
               (user-error "No message here"))
           fn))

(defun romacs-mail--message-file (msg)
  "The file MSG, as `show' gave it, was read from."
  (let ((path (gethash "path" msg)))
    (if (and (stringp path) (file-regular-p path)) path
      (user-error "The file of this message cannot be read"))))

(defun romacs-mail-view-raw ()
  "Show the message's file as it is, read-only."
  (interactive)
  (romacs-mail--with-message
   (lambda (msg)
     (let ((buf (find-file-noselect (romacs-mail--message-file msg) nil t)))
       (with-current-buffer buf (view-mode 1))
       (pop-to-buffer buf)))))

(defun romacs-mail-pipe-message (command &optional target)
  "Pipe the file of TARGET, the message at point, to shell COMMAND."
  (interactive (let ((target (romacs-mail--target)))
                 (list (read-shell-command (romacs-mail--prompt "Pipe message to" target)) target)))
  (romacs-mail--with-message
   (lambda (msg)
     (with-temp-buffer
       (insert-file-contents-literally (romacs-mail--message-file msg))
       (shell-command-on-region (point-min) (point-max) command "*romacs-mail-pipe*")))
   target))

(defun romacs-mail-request-part (msg part callback)
  "Ask for PART of the file of MSG that was shown.
CALLBACK is as in `romacs-mail-request'."
  (romacs-mail-request
   "part" (romacs-agent-rpc-object "message" (romacs-mail-name msg) "part" part
                                   "digest" (gethash "digest" msg :null))
   callback))

(defun romacs-mail-attachment-name (name)
  "The last part of NAME, which a sender chose, as a name in any directory.
What a file prompt, the display or a remote file name reads as more is a _."
  (let* ((file-name-handler-alist nil)
         (leaf (file-name-nondirectory name)))
    (if (member leaf '("" "." "..")) "attachment"
      (replace-regexp-in-string "\\`~\\|[$:\0-\x1f\x7f-\u009f\u061c\u200e\u200f\u2028-\u202e\u2066-\u2069]" "_" leaf t t))))

(defun romacs-mail-attachment-file (name dest)
  "The file to save the attachment NAME as: DEST, or one in it when a directory.
Refuse a directory of the attachment's own name, unless DEST ends in a slash."
  (let* ((name (romacs-mail-attachment-name name))
         (dest (expand-file-name dest))
         (file (if (and (file-directory-p dest) (not (equal (file-name-nondirectory dest) name)))
                   (concat (file-name-as-directory dest) name)
                 dest)))
    (when (file-directory-p file) (user-error "%s is a directory: save to another file" file))
    file))

(defun romacs-mail-attachment-choices (atts)
  "ATTS as ((LABEL . ATT) ...), no two labels alike: each one's name, which
has a number, `a.png (2)', when one before it is named so too."
  (let ((names (mapcar (lambda (att) (gethash "name" att)) atts)) (choices nil))
    (dolist (att atts (nreverse choices))
      (let* ((name (gethash "name" att)) (label name) (n 1))
        (while (or (assoc label choices) (and (> n 1) (member label names)))
          (setq n (1+ n) label (format "%s (%d)" name n)))
        (push (cons label att) choices)))))

(defun romacs-mail-save-attachment ()
  "Save one of the message's attachments, chosen by name, to a file."
  (interactive)
  (romacs-mail--with-message
   (lambda (msg)
     (let* ((choices (romacs-mail-attachment-choices (append (gethash "attachments" msg) nil)))
            (att (cond ((null choices) (user-error "No attachment"))
                       ((null (cdr choices)) (cdar choices))
                       (t (cdr (assoc (completing-read "Save attachment: " choices nil t) choices)))))
            (name (romacs-mail-attachment-name (gethash "name" att)))
            (file (romacs-mail-attachment-file
                   name (read-file-name "Save to: " nil nil nil name))))
       (romacs-mail-request-part
        msg (gethash "part" att)
        (lambda (result err)
          (if-let* ((path (and (not err) (hash-table-p result) (gethash "path" result))))
              (progn (copy-file path file 1)
                     (message "Saved %s" name))
            (romacs-mail--notify "Could not save the attachment" 'error))))))))

;;; Searching, syncing

(defun romacs-mail-search-by-tag (tag)
  "Search the threads tagged TAG, read with completion."
  (interactive (list (completing-read "Search tag: " (romacs-mail-known-tags) nil nil nil
                                      'romacs-mail-tag-history)))
  (romacs-mail-search (concat "tag:" tag)))

(defun romacs-mail-saved-search-key (entry)
  "Saved search ENTRY's jump key, when it is one a keyboard can type, else nil."
  (let ((key (plist-get entry :key)))
    (and (stringp key) (key-valid-p key) key)))

(defun romacs-mail--saved-search-menu (open)
  "A popup keymap of the saved searches: each one's `:key' calls OPEN on its query."
  (let ((map (make-sparse-keymap))
        (bindings (list :group "Saved searches")))
    (dolist (entry romacs-mail-saved-searches)
      (when-let* ((key (romacs-mail-saved-search-key entry))
                  (query (plist-get entry :query))
                  (command (lambda () (interactive) (funcall open query)))
                  (icon (romacs-mail-icon (or (plist-get entry :icon) 'mail)
                                          (or (plist-get entry :face) 'romacs-icons-blue)))
                  ((ignore-errors (keymap-set map key command) t)))
        (setq bindings (append bindings
                               (list key (list (concat (if (string-empty-p icon) "" (concat icon " "))
                                                       (plist-get entry :name))
                                               command))))))
    (keymap-popup-attach map bindings)))

(defun romacs-mail-jump-with (open)
  "Pick a saved search by its key from a menu and call OPEN on its query.
\\[keyboard-quit] leaves everything as it was."
  (keymap-popup (romacs-mail--saved-search-menu open)))

(defun romacs-mail-jump ()
  "Open a saved search, picked by its key from a menu."
  (interactive)
  (romacs-mail-jump-with #'romacs-mail-search))

(defun romacs-mail-sync ()
  "Ask the daemon to sync every account in the background."
  (interactive)
  (romacs-mail--notify "Syncing mail..." nil 'mail-inbox 'romacs-working-running)
  (romacs-mail-request
   "sync" (romacs-agent-rpc-object)
   (lambda (_res err)
     (when err
       (romacs-mail--notify
        (format "Sync failed: %s" (or (gethash "message" err) "error")) 'error)))))

(provide 'romacs-mail-commands)
;;; romacs-mail-commands.el ends here
