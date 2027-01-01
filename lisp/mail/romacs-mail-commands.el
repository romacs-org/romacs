;;; romacs-mail-commands.el --- Mail commands every mail view shares -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; The commands notmuch binds in all its views, written once: tag changes
;; (`+', `-', `*', the `k' menu), copying (`c'), searching with completion
;; of each term (`s', `t', `j'; romacs-mail-find.el), sync and compose.
;; Each view says what is at point through `romacs-mail-target-function';
;; the views' keymaps bind these commands as notmuch does (lisp/mail/AGENTS.md).

;;; Code:

(autoload 'romacs-link-copy "romacs-link-commands" nil t)
(autoload 'romacs-link-backlinks "romacs-link-commands" nil t)
(require 'cl-lib)
(require 'subr-x)
(require 'crm)
(require 'romacs-mail-link)
(require 'romacs-menu-registry)
(require 'romacs-key-hint)
(require 'romacs-mail)
(require 'romacs-mail-find)
(require 'romacs-mail-tag)

(declare-function romacs-mail-search "romacs-mail-search" (query))

(defvar-local romacs-mail-target-function nil
  "Function of no argument returning what mail commands act on, the mail
`romacs-mail-point' gives.  A plist:
:query         the messages a tag change applies to (those of a row's
               thread, a message), by `romacs-mail-term'
:tags          their tags now
:all           the messages `*' tags: every one the view shows, so too,
               or (QUERY . SEEN), a search and which mail that said it
               found; or a function that returns that, nil when the view
               shows none, or refuses
:with-message  a function calling its argument with the message, as `show'
               gives it (now, or once the daemon sent it)
:stash         a plist of what `c' copies: :name :id :from :to :subject :path
               :tags :query.")

(defvar-local romacs-mail-next-function #'ignore
  "Function going to the next mail when a command rids the view of the one at
point, if there is one.  A view that still shows such mail has none.")

(defun romacs-mail--target ()
  "Return what the mail commands act on at point, or signal `user-error'."
  (or (and romacs-mail-target-function (funcall romacs-mail-target-function))
      (user-error "No message or thread here")))

;;; Reading queries and tags

(defvar romacs-mail-query-history nil "Mail queries read.")
(defvar romacs-mail-tag-history nil "Mail tags read.")

(defun romacs-mail-read-query (prompt &optional initial on-change allow-empty field)
  "Read a mail query with PROMPT, completing each term; INITIAL is its start.
ON-CHANGE hears the query as it is typed (`romacs-mail-find-read-query'),
including empty input when ALLOW-EMPTY is non-nil.  FIELD has it typed in
the field at the top of the selected window."
  (romacs-mail-find-read-query prompt initial on-change allow-empty field))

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
  "All that shows, as `:all' of TARGET says it, or a `user-error'."
  (let ((all (plist-get target :all)))
    (or (if (functionp all) (funcall all) all) (user-error "Nothing shown to tag"))))

(defun romacs-mail-tag-all (changes &optional target shown)
  "Apply CHANGES, (ADD . REMOVE), to every message the view shows.
TARGET and SHOWN, its `:all', are of what it showed as they were read."
  (interactive (let* ((target (romacs-mail--target)) (shown (romacs-mail--all-shown target)))
                 (list (romacs-mail-read-tag-changes "Tag all shown (+add -remove): ") target shown)))
  (unless (or (car changes) (cdr changes)) (user-error "No tag change given"))
  (let* ((target (or target (romacs-mail--target))) (all (romacs-mail--all-shown target)))
    (unless (equal all (or shown all)) (user-error "Other mail shows now than as the tags were read: tag it again"))
    (if (consp all) (romacs-mail-tag-query (car all) (car changes) (cdr changes) (cdr all))
      (romacs-mail-tag-named all (car changes) (cdr changes) t))))

(defun romacs-mail-refuse-all (&optional asked)
  "Refuse to tag all a view shows: it shows only some of what it is of, as
when its drawing was interrupted, or not yet the filter ASKED."
  (user-error (if asked "The filter has no answer: wait, filter again or clear it to tag all shown"
                "Not all of this shows yet: read it again first")))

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
(put 'romacs-mail-delete 'romacs-danger t)

(romacs-mode-menu-define-default romacs-mail-tag-jump-map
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

(defvar romacs-mail-point-observe-only)
(declare-function romacs-mail-buffer-restored-name "romacs-mail-buffer" ())

(defun romacs-mail-link-here ()
  "Cite the message at point.  A search row names its first message.
A restored view not read yet cites the one it was left on."
  (if-let* ((name (and (featurep 'romacs-mail-buffer) (romacs-mail-buffer-restored-name))) (link (romacs-mail-link name)))
      (cons link (buffer-name))
    (romacs-mail--link-at-point)))

(defun romacs-mail--link-at-point ()
  "The link and subject of the message at point, or nil."
  (when-let* ((target romacs-mail-target-function)
              (stash (let ((romacs-mail-point-observe-only (bound-and-true-p romacs-link-observing)))
                       (plist-get (funcall target) :stash)))
              (link (romacs-mail-link (plist-get stash :name))))
    (cons link (plist-get stash :subject))))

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

(romacs-mode-menu-define-default romacs-mail-stash-map
  "Copy"
  :exit-key "C-g"
  :group "Links"
  "C-x M-l" ("Copy link" romacs-link-copy)
  "C-x M-b" ("Backlinks" romacs-link-backlinks)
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

(defvar-local romacs-mail-raw-view nil
  "Non-nil in a buffer opened by `romacs-mail-view-raw' for a message file.")
(put 'romacs-mail-raw-view 'permanent-local t)

(defun romacs-mail-view-raw ()
  "Show the message's file as it is, read-only."
  (interactive)
  (romacs-mail--with-message
   (lambda (msg)
     (let ((buf (find-file-noselect (romacs-mail--message-file msg) nil t)))
       (with-current-buffer buf
         (setq-local romacs-mail-raw-view t)
         (view-mode 1))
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

(defun romacs-mail-with-attachments (msg ready &optional on-error)
  "Call READY with MSG and its attachment paths in order, or report failure.
Fetch the parts of the exact file shown before opening an editable draft."
  (let ((attachments (gethash "attachments" msg)) paths)
    (cl-labels
        ((fetch (index)
           (if (= index (length attachments))
               (funcall ready msg (nreverse paths))
             (let* ((part (aref attachments index))
                    (name (or (gethash "name" part) (format "part-%s" (gethash "part" part)))))
               (romacs-mail-request-part
                msg (gethash "part" part)
                (lambda (result err)
                  (if-let* ((path (and (not err) (hash-table-p result) (gethash "path" result))))
                      (progn (push path paths) (fetch (1+ index)))
                    (let ((why (format "Cannot forward without attachment %s" name)))
                      (if on-error (funcall on-error why)
                        (romacs-mail--notify why 'error))))))))))
      (fetch 0))))

(defun romacs-mail-attachment-name (name)
  "The last part of NAME, which a sender chose, as a name in any directory.
What a file prompt, the display or a remote file name reads as more is a _."
  (let* ((file-name-handler-alist nil)
         (leaf (if (stringp name) (file-name-nondirectory name) "")))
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
                       (t (let ((label (completing-read "Save attachment: " choices nil t)))
                            ;; The prompt takes nothing for an answer, and some another case.
                            (cdr (or (assoc label choices) (assoc-string label choices t)
                                     (user-error "No attachment chosen")))))))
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
  (romacs-mail-search (romacs-mail-find-term "tag:" tag)))

(defun romacs-mail-saved-search-key (entry)
  "Saved search ENTRY's jump key, when it is one a keyboard can type, else nil."
  (when-let* ((key (plist-get entry :key))
              ((stringp key)) ((key-valid-p key))
              (events (key-parse key)))
    ;; In a keymap t catches even quit, and nil names no physical key.
    (and (not (seq-some #'booleanp events)) (romacs-key-hint-typed-p events) key)))

(defun romacs-mail--jump-control-p (key controls)
  "Whether KEY starts with a popup control or would take its prefix."
  (let ((events (keymap-popup--key-events key)))
    (seq-some (lambda (control)
                (let ((n (min (length events) (length control))))
                  (equal (seq-take events n) (seq-take control n))))
              controls)))

(defun romacs-mail--saved-search-keys (searches open &optional new)
  "Return (MAP . BINDINGS) for SEARCHES, each binding (ENTRY KEY COMMAND).
Only keep keys that dispatch to their own command, calling OPEN on the
query.  A NEW entry may not take an existing command or prefix."
  (let ((map (make-sparse-keymap))
        (controls (mapcar (lambda (pair) (keymap-popup--key-events (car pair)))
                          (keymap-popup--core-overrides "C-g")))
        bindings)
    (dolist (entry searches)
      (when-let* ((key (romacs-mail-saved-search-key entry))
                  (query (plist-get entry :query))
                  ((not (romacs-mail--jump-control-p key controls)))
                  ((or (not (eq entry new))
                       ;; A number can mean a missing prefix.  Let keymap-set try it.
                       (let ((old (keymap-lookup map key))) (or (null old) (integerp old)))))
                  (command (lambda () (interactive) (funcall open query)))
                  ((ignore-errors (keymap-set map key command) t)))
        (push (list entry key command) bindings)))
    (cons map (seq-filter (pcase-lambda (`(,_ ,key ,command))
                            (eq (keymap-lookup map key) command))
                          (nreverse bindings)))))

(defun romacs-mail--saved-search-menu (open)
  "A popup keymap of saved searches calling OPEN on the selected query."
  (pcase-let* ((`(,map . ,bindings) (romacs-mail--saved-search-keys romacs-mail-saved-searches open))
               (rows (cl-loop for (entry key command) in bindings
                              for icon = (romacs-mail-icon (or (plist-get entry :icon) 'mail)
                                                          (or (plist-get entry :face) 'romacs-icons-blue))
                              for name = (plist-get entry :name)
                              append (list key (list (if (string-empty-p icon) name (concat icon " " name))
                                                     command)))))
    (keymap-popup-attach map (cl-list* :group "Saved searches" rows)
                         :exit-key (when (seq-some (lambda (key) (keymap-lookup map key))
                                                   (keymap-popup--exit-keys keymap-popup-default-exit-key))
                                     "C-g"))))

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
        (format "Sync failed: %s" (romacs-mail-error-text err)) 'error)))))

(provide 'romacs-mail-commands)
;;; romacs-mail-commands.el ends here
