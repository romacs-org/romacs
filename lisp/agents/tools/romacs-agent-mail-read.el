;;; romacs-agent-mail-read.el --- Read and attachment handlers for agent mail -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; `mail_read' (messages and reply-tree modes with snippets, in-thread word
;; filtering, and unread filtering) and `mail_attachment' (MIME part
;; extraction with optional inline text) for `romacs-agent-mail'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-mcp)
(require 'romacs-display)
(require 'romacs-agent-mail-core)
(require 'romacs-agent-mail-query)
(require 'romacs-agent-mail-compose)
(require 'romacs-agent-mail-ops)

(declare-function romacs-agent-rpc-object "romacs-agent-rpc" (&rest pairs))
(declare-function romacs-layer-workspace-window "romacs-layer" (&optional frame))
(declare-function romacs-mail-name-rows "romacs-mail" (result))
(declare-function romacs-mail-find-view-buffer "romacs-mail-bridge" (thread &optional message))
(declare-function romacs-mail-decode-body "romacs-mail-bridge" (msg &optional no-decrypt))
(declare-function romacs-mail-open-message-buffer "romacs-mail-bridge" (msg data wanted-p))
(declare-function romacs-mail-open-thread-buffer "romacs-mail-bridge" (thread &optional query keep-unread))

(declare-function romacs-mail-attachment-file "romacs-mail-commands" (name dest))
(defvar romacs-mail-snippets-functions)

(defconst romacs-agent-mail--total-body-budget 60000
  "Maximum total body characters across all messages in one `mail_read' reply.")

(defconst romacs-agent-mail--snippet-wait 0.4
  "Maximum seconds `mail_read' tree mode waits for the daemon's `snippets' event.")

(defun romacs-agent-mail--resolve-read-target (arguments)
  "Return (:thread NAME :message NAME) from ARGUMENTS or the visible mail buffer."
  (pcase (or (romacs-agent-mail--target arguments)
             (when-let* ((ctx (romacs-agent-mail--live-context)) (active (gethash "active" ctx)))
               (cl-loop for field in '("thread" "message")
                        for name = (romacs-agent-mail--one-name active field)
                        when name return (list field name))))
    (`("thread" ,name) (list :thread name))
    (`("message" ,name) (list :message name))
    (_ (user-error "Specify thread or message (or open a mail view first)"))))

(defun romacs-agent-mail--show-thread (thread query waiting-p)
  "Open THREAD beside the user with QUERY, leaving unread mail unread.
It is shown while WAITING-P holds."
  (require 'romacs-mail-bridge)
  (romacs-agent-mail--show-beside
   (lambda () (or (romacs-mail-find-view-buffer thread) (romacs-mail-open-thread-buffer thread query t)))
   waiting-p))

(defun romacs-agent-mail--by-name (matches)
  "A hash table of a daemon `filter' reply's MATCHES by their mails."
  (let ((map (make-hash-table :test #'equal)))
    (seq-doseq (match (or matches [])) (puthash (gethash "mail" match) match map))
    map))

(defun romacs-agent-mail--read-slice (slice max-body decrypt show-p)
  "Decode SLICE according to DECRYPT, capping each reply at MAX-BODY.
For a single message SHOW-P requests a view of the same full body."
  (require 'romacs-mail-bridge)
  (let ((budget romacs-agent-mail--total-body-budget)
        (out nil))
    (dolist (m slice)
      (let* ((cap (romacs-agent-mail-core-body-cap max-body budget))
             (data (romacs-mail-decode-body m (not decrypt)))
             (formatted (romacs-agent-mail--format-message m cap data)))
        (when-let* (show-p (buf (romacs-mail-open-message-buffer m data show-p)))
          (romacs-display-buffer-beside buf))
        (setq budget (max 0 (- budget (length (gethash "body" formatted)))))
        (push formatted out)))
    (vconcat (nreverse out))))

(defun romacs-agent-mail--apply-snippets (rows snippets)
  "Populate empty `snippet' fields in ROWS from daemon SNIPPETS hash table."
  (when (hash-table-p snippets)
    (dolist (row rows)
      (when-let* ((text (gethash (gethash "mail" row) snippets)))
        (puthash "snippet" text row)))))

(defun romacs-agent-mail--tree-reply (tid rows res match-map only-matches unread-only offset limit)
  "Format a `mail_read' tree response for TID from ROWS, RES, and MATCH-MAP."
  (pcase-let ((`(,page ,total ,next) (romacs-agent-mail-core-page
                                      rows (and only-matches match-map) unread-only offset limit)))
    (romacs-mcp--object
     "mode" "tree" "thread" tid "total" total "offset" offset "limit" limit
     "next_offset" next
     "truncated" (if (eq (gethash "truncated" res) t) t :false)
     "rows" (vconcat (mapcar (lambda (r) (romacs-agent-mail--format-tree-row r match-map)) page)))))

(defun romacs-agent-mail--await-snippets (thread rows on-ready)
  "Wait briefly for the daemon's `snippets' event of THREAD, merge into its
ROWS, and call ON-READY."
  (if (or (null rows)
          (cl-some (lambda (r) (let ((s (gethash "snippet" r))) (and (stringp s) (not (string-empty-p s)))))
                   rows))
      (funcall on-ready)
    (let ((done nil) (timer nil) (hook-fn nil))
      (cl-flet ((finish ()
                  (unless done
                    (setq done t)
                    (when timer (cancel-timer timer) (setq timer nil))
                    (remove-hook 'romacs-mail-snippets-functions hook-fn)
                    (funcall on-ready))))
        (setq hook-fn (lambda (params)
                        (when (and (hash-table-p params) (eql (gethash "thread" params) thread))
                          (romacs-agent-mail--apply-snippets rows (gethash "snippets" params))
                          (finish))))
        (add-hook 'romacs-mail-snippets-functions hook-fn)
        (setq timer (run-at-time romacs-agent-mail--snippet-wait nil #'finish))))))

(defun romacs-agent-mail--read-tree (tid arguments opts resolve reject)
  "Handle `mail_read' in `tree' mode for thread TID with OPTS."
  (let* ((query (romacs-agent-mail--nonempty-arg arguments "query"))
         (words (plist-get opts :words))
         (unread-only (plist-get opts :unread-only))
         (limit (plist-get opts :limit))
         (offset (plist-get opts :offset))
         (params (if query
                     (romacs-agent-rpc-object "thread" tid "query" query
                                              "utc_offset" (romacs-agent-mail--utc-offset))
                   (romacs-agent-rpc-object "thread" tid))))
    (romacs-agent-mail--rpc
     "tree" params
     (lambda (res)
       (romacs-mail-name-rows res)
       (let ((rows (append (or (gethash "rows" res) []) nil))
             (qmatches (gethash "matches" res)))
         (romacs-agent-mail--await-snippets
          (gethash "thread" res) rows
          (lambda ()
            (if words
                (romacs-agent-mail--rpc
                 "filter" (romacs-agent-rpc-object "thread" tid "words" (vconcat words))
                 (lambda (fres)
                   (funcall resolve (romacs-agent-mail--tree-reply
                                     tid rows res (romacs-agent-mail--by-name (gethash "matches" fres))
                                     t unread-only offset limit)))
                 reject)
              (let ((map (when (vectorp qmatches)
                           (let ((tbl (make-hash-table :test #'equal)))
                             (seq-doseq (name qmatches) (puthash name t tbl))
                             tbl))))
                (funcall resolve (romacs-agent-mail--tree-reply
                                  tid rows res map nil unread-only offset limit))))))))
     reject)))

(defun romacs-agent-mail--message-reply (tid msgs matches opts show-p)
  "Format MSGS for TID with MATCHES and OPTS.
SHOW-P requests one reply beside the user."
  (pcase-let* ((offset (plist-get opts :offset))
               (limit (plist-get opts :limit))
               (`(,page ,total ,next) (romacs-agent-mail-core-page
                                       msgs matches (plist-get opts :unread-only) offset limit))
               (cap (or (plist-get opts :max-body) (if (length= page 1) 32000 8000)))
               (decrypt (plist-get opts :decrypt))
               (messages (romacs-agent-mail--read-slice page cap decrypt (and (null (cdr msgs)) show-p))))
    (romacs-mcp--object
     "mode" "messages" "thread" (or tid :null)
     "total" total "offset" offset "limit" limit
     "next_offset" next
     "messages" messages)))

(defun romacs-agent-mail--workspace ()
  "The window `romacs-display-buffer-beside' uses and the buffers on its frame."
  (require 'romacs-layer)
  (let ((anchor (romacs-layer-workspace-window)))
    (cons anchor (mapcar #'window-buffer (window-list (window-frame anchor) 'nomini anchor)))))

(defun romacs-agent-mail--read-messages (tid mid opts resolve reject waiting-p)
  "Read TID or MID with OPTS, showing MID only while WAITING-P holds."
  (let ((params (if mid
                    (romacs-agent-rpc-object "message" mid)
                  (romacs-agent-rpc-object "thread" tid)))
        (workspace (and mid (plist-get opts :show) (romacs-agent-mail--workspace)))
        (words (plist-get opts :words)))
    (romacs-agent-mail--rpc
     "show" params
     (lambda (res)
       (let ((msgs (append (or (gethash "messages" res) []) nil)))
         (cl-labels ((show-p ()
                       ;; A late reply must not replace a newer view.
                       (and (funcall waiting-p) (equal workspace (romacs-agent-mail--workspace))))
                     (answer (matches)
                       (when (funcall waiting-p)
                         (funcall resolve (romacs-agent-mail--message-reply
                                           tid msgs matches opts (and workspace #'show-p))))))
           (if (and words (or tid msgs))
               (romacs-agent-mail--rpc
                "filter" (romacs-agent-rpc-object "thread" (or tid (gethash "mail" (car msgs)))
                                                  "words" (vconcat words))
                (lambda (fres)
                  (answer (romacs-agent-mail--by-name (gethash "matches" fres))))
                reject waiting-p)
             (answer nil)))))
     reject waiting-p)))

(defun romacs-agent-mail--read-limit (mode limit)
  "How many rows one reply in MODE holds for a caller's LIMIT, nil for none given.
A tree's rows are short, so it gives more of them than of whole messages."
  (pcase-let ((`(,default . ,cap) (if (equal mode "tree") '(50 . 200) '(20 . 100))))
    (max 1 (min cap (or limit default)))))

(defun romacs-agent-mail--read (arguments)
  "Read messages or reply tree of a mail thread or single message."
  (require 'romacs-mail)
  (let* ((mode (or (romacs-mcp-arg arguments "mode") "messages"))
         (filter (romacs-mcp-arg arguments "filter"))
         (show (eq (romacs-agent-mail--bool-arg arguments "show") t))
         (opts (list :show show :words (and (stringp filter) (split-string filter nil t))
                     :unread-only (eq (romacs-agent-mail--bool-arg arguments "unread_only") t)
                     :decrypt (not (eq (romacs-agent-mail--bool-arg arguments "decrypt") :false))
                     :limit (romacs-agent-mail--read-limit mode (romacs-mcp-arg arguments "limit"))
                     :offset (max 0 (or (romacs-mcp-arg arguments "offset") 0))
                     :max-body (romacs-mcp-arg arguments "max_body_chars"))))
    (unless (member mode '("messages" "tree"))
      (user-error "mode must be \"messages\" or \"tree\""))
    (when (< (or (plist-get opts :max-body) 0) 0)
      (user-error "max_body_chars must not be negative"))
    (romacs-agent-mail--defer
     romacs-agent-mail--rpc-timeout
     (lambda (resolve reject waiting-p)
       (let* ((target (romacs-agent-mail--resolve-read-target arguments))
              (tid (plist-get target :thread))
              (mid (plist-get target :message)))
         (when (and show tid) (romacs-agent-mail--show-thread tid (romacs-mcp-arg arguments "query") waiting-p))
         (if (equal mode "tree")
             (if tid
                 (romacs-agent-mail--read-tree tid arguments opts resolve reject)
               (funcall reject "tree mode requires a thread"))
           (romacs-agent-mail--read-messages tid mid opts resolve reject waiting-p))))
     nil #'identity)))

;;;; mail_attachment

(defun romacs-agent-mail--pick-attachment (atts part name)
  "Select attachment hash table from vector ATTS by PART number or NAME."
  (let ((items (and (vectorp atts) (append atts nil))))
    (unless items (user-error "Message has no attachments"))
    (cond
     ((integerp part)
      (or (cl-find part items :key (lambda (a) (gethash "part" a)))
          (user-error "No attachment part %d; available: %s"
                      part (mapconcat (lambda (a) (format "%s (%s)" (gethash "part" a) (gethash "name" a)))
                                      items ", "))))
     ((and (stringp name) (not (string-empty-p name)))
      (or (cl-find name items :key (lambda (a) (gethash "name" a)) :test #'equal)
          (cl-find (downcase name) items :key (lambda (a) (downcase (or (gethash "name" a) ""))) :test #'equal)
          (user-error "No attachment named %S; available: %s"
                      name (mapconcat (lambda (a) (or (gethash "name" a) "")) items ", "))))
     ((null (cdr items)) (car items))
     (t (user-error "Message has %d attachments; specify part or name (%s)"
                    (length items) (mapconcat (lambda (a) (format "%s: %s" (gethash "part" a) (gethash "name" a)))
                                              items ", "))))))

(defun romacs-agent-mail--text-mime-p (ctype)
  "Return non-nil when MIME content type CTYPE is safely readable as UTF-8 text."
  (let ((low (downcase (or ctype ""))))
    (or (string-prefix-p "text/" low)
        (member low '("application/json" "application/xml" "application/javascript"
                      "application/x-sh" "message/rfc822")))))

(defun romacs-agent-mail--read-file-text (path max-chars)
  "Read UTF-8 text from PATH up to MAX-CHARS; return (TEXT . TRUNCATED)."
  (with-temp-buffer
    (insert-file-contents path)
    (let* ((full (replace-regexp-in-string "\r\n?" "\n" (buffer-string) t t))
           (trunc (> (length full) max-chars)))
      (cons (if trunc (substring full 0 max-chars) full) trunc))))

(defun romacs-agent-mail--save-attachment (name path save-to waiting-p)
  "Copy PATH, the attachment NAME, to SAVE-TO and return the file it is now.
Any file call here can wait and the call end in it, so WAITING-P is asked
before each that writes.  Return nil once it says no."
  (require 'romacs-mail-commands)
  (let ((target (romacs-mail-attachment-file name save-to)))
    (when (funcall waiting-p)
      (make-directory (file-name-directory target) t)
      (when (funcall waiting-p)
        (condition-case nil
            (copy-file path target)
          (file-already-exists
           (user-error "%s exists already: save to another file" target)))
        target))))

(defun romacs-agent-mail--attachment-result (message att path save-to inc-text max-chars &optional waiting-p)
  "Build `mail_attachment' JSON reply for ATT at PATH, copying to SAVE-TO if set.
Return nil, with nothing copied, once WAITING-P, if given, says no one waits."
  (let* ((att-part (gethash "part" att))
         (att-name (or (gethash "name" att) (format "part-%s" att-part)))
         (ctype (or (gethash "type" att) "application/octet-stream"))
         (saved (and save-to (romacs-agent-mail--save-attachment att-name path save-to (or waiting-p #'always))))
         (obj (romacs-mcp--object
               "message" message "part" att-part "name" att-name "type" ctype
               "size" (or (gethash "size" att) :null)
               "path" (or saved path) "temp_path" path)))
    (when (or saved (null save-to))
      (when (or (eq inc-text t) (and (null inc-text) (romacs-agent-mail--text-mime-p ctype)))
        (pcase-let ((`(,txt . ,trunc) (romacs-agent-mail--read-file-text path max-chars)))
          (puthash "text" txt obj)
          (puthash "text_truncated" (if trunc t :false) obj)))
      (romacs-agent-mail--linked obj))))

(defun romacs-agent-mail--attachment (arguments)
  "Extract an attachment from a message, optionally copying and returning text."
  (require 'romacs-mail)
  (let ((message (or (romacs-agent-mail--one-name arguments "message" "message_id")
                     (user-error "Specify message, as mail_search or mail_read gave it")))
        (part (romacs-mcp-arg arguments "part"))
        (name (romacs-mcp-arg arguments "name"))
        (save-to (romacs-agent-mail--nonempty-arg arguments "save_to"))
        (inc-text (romacs-agent-mail--bool-arg arguments "include_text"))
        (max-chars (max 1 (min 65536 (or (romacs-mcp-arg arguments "max_chars") 16000)))))
    (romacs-agent-mail--defer
     romacs-agent-mail--rpc-timeout
     (lambda (resolve reject waiting-p)
       (romacs-agent-mail--rpc
        "show" (romacs-agent-rpc-object "message" message)
        (lambda (res)
          (let* ((msgs (gethash "messages" res))
                 (msg (and (vectorp msgs) (> (length msgs) 0) (aref msgs 0)))
                 (att (romacs-agent-mail--pick-attachment (and msg (gethash "attachments" msg)) part name)))
            (romacs-agent-mail--rpc
             "part" (romacs-agent-rpc-object "message" message "part" (gethash "part" att)
                                             "digest" (gethash "digest" msg))
             (lambda (pres)
               (let ((path (or (gethash "path" pres) (error "Daemon returned no part path"))))
                 ;; Nobody is told of a file saved for a call that is over.
                 (when-let* (((funcall waiting-p))
                             (answer (romacs-agent-mail--attachment-result
                                      (gethash "mail" msg) att path save-to inc-text max-chars waiting-p)))
                   (funcall resolve answer))))
             reject waiting-p)))
        reject))
     nil #'identity)))

(provide 'romacs-agent-mail-read)
;;; romacs-agent-mail-read.el ends here
