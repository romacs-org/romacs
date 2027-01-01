;;; romacs-mail-message.el --- Mail message content and quoted text -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Choose and decode MIME parts for a displayed message.  This is also
;; where quoted passages get their display treatment, and a mail's subject
;; and a draft's keys their header line.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-key-hint)
(require 'romacs-mail)
(require 'romacs-mail-find)

(declare-function mm-dissect-buffer "mm-decode" (&optional no-strict-mime loose-mime from))
(declare-function mm-destroy-parts "mm-decode" (handles))
(declare-function mm-get-part "mm-decode" (handle &optional no-cache))
(declare-function message-remove-header "message" (header &optional is-regexp first reverse))
(declare-function rfc2047-decode-region "rfc2047" (start end &optional address-mime))
(declare-function shr-render-region "shr" (begin end &optional buffer))

(defvar mm-verify-option) (defvar mm-decrypt-option)
(defvar shr-width) (defvar shr-max-width) (defvar shr-use-fonts) (defvar shr-inhibit-images)

(defun romacs-mail-message-tags (msg)
  "Return the tags of a `show' message or `tree' row MSG as a list."
  (let ((tags (gethash "tags" msg)))
    (and (vectorp tags) (append tags nil))))

(defun romacs-mail-message-subject-heading (subject)
  "SUBJECT for a header line: its text plain, a `Re:' or `Fwd:' before it muted."
  (let ((case-fold-search t))
    (if (string-match "\\`\\(?:\\(?:re\\|fwd?\\|aw\\)\\(?:\\[[0-9]+\\]\\)?:\\s-*\\)+" subject)
        (concat (propertize (substring subject 0 (match-end 0)) 'face 'romacs-mail-muted)
                (propertize (substring subject (match-end 0)) 'face 'romacs-mail-header-subject))
      (propertize subject 'face 'romacs-mail-header-subject))))

(defun romacs-mail-message-send-error (reason)
  "Format a concise send-failure toast string from daemon error REASON."
  (let ((clean (string-trim (replace-regexp-in-string "[\r\n]+" " " (or reason "unknown error")))))
    (if (string-match "recipients? refused by ROMACS_MAIL_ALLOW_RCPT:?\\s-*\\(.*\\)" clean)
        (let ((rcpts (string-trim (match-string 1 clean))))
          (if (string-empty-p rcpts)
              "Send failed: recipient refused (allowlist)"
            (format "Send failed: %s refused (allowlist)"
                    (romacs-mail-truncate-width rcpts 48))))
      (format "Send failed: %s" (romacs-mail-truncate-width clean 72)))))

(defun romacs-mail-message-draft-titles (subject failure)
  "What a draft's header line says between its kind and its keys, widest first.
That is SUBJECT, or nil; or, for one that was not sent, FAILURE, (SHORT . FULL):
SHORT says what happened and then, after a colon or a dot, more of it, which
goes when narrow.  FULL, unless nil, is said where the mouse is."
  (delete-dups
   (pcase failure
     (`(,short . ,full)
      (mapcar (lambda (text) (propertize text 'face 'error 'help-echo (or full short)))
              (list short (romacs-mail-truncate-width short 56) (romacs-mail-truncate-width short 30)
                    (car (split-string short ": \\| · ")))))
     ((guard subject)
      (mapcar (lambda (columns) (romacs-mail-message-subject-heading (romacs-mail-truncate-width subject columns))) '(56 30)))
     (_ (list (propertize "(no subject)" 'face 'romacs-mail-muted))))))

(defun romacs-mail-message--draft-forms (icon label titles hints ends)
  "The forms of a draft's header line, (LEAD . KEYS), widest first.
What goes, in this order: the last of HINTS, the others but ENDS, the title by
the forms TITLES has, LABEL and ICON, the words for the glyphs of ENDS, the
dot between the keys, and the glyphs.  Without a LABEL the title says what
happened: its last form and ICON stay, and in the end the keys go."
  (cl-flet ((keys (hints &optional separator) (romacs-key-hints hints 'romacs-mail-muted nil separator)))
    (let* ((commands (mapcar #'car ends))
           (lead (string-join (remove "" (list icon label)) " "))
           (happened (string-empty-p label))
           (titled (mapcar (lambda (title) (concat lead (if happened " " (propertize " · " 'face 'romacs-mail-muted)) title))
                           titles)))
      `((,(car titled) . ,(keys hints)) (,(car titled) . ,(keys (butlast hints)))
        ,@(mapcar (lambda (lead) (cons lead (keys commands))) titled)
        ,@(if happened
              (let ((said (car (last titled)))) `((,said . ,(keys ends)) (,said . ,(keys ends " ")) (,said . "")))
            `((,lead . ,(keys commands)) ("" . ,(keys commands)) ("" . ,(keys ends)) ("" . ,(keys ends " "))
              ("" . ,(string-join (remove "" (mapcar (lambda (command) (string-trim-right (keys (list (cons command ""))))) commands))
                                  (propertize "·" 'face 'romacs-mail-muted)))))))))

(defun romacs-mail-message-draft-header (icon label titles hints ends)
  "The header line of a draft: ICON and LABEL, \"\" for none, name its kind.
Then come one of TITLES (`romacs-mail-message-draft-titles') and the keys of
HINTS.  Those of ENDS, which end the draft, ((COMMAND . GLYPH) ...), go last,
and only where LABEL is none.  Its first character names the line for a
narrower window (`romacs-header-narrower'), and so does that one's."
  (let (line)
    (pcase-dolist (`(,lead . ,keys)
                   ;; Without a label or a title two are one.
                   (nreverse (delete-dups (romacs-mail-message--draft-forms icon label titles hints ends))) line)
      ;; On one character: printed, each run of faces that had it would have all the narrower lines.
      (setq line (concat (propertize " " 'romacs-header-narrower line)
                         (romacs-key-hint-escape-percent
                          (concat lead (if (or (string-empty-p lead) (string-empty-p keys)) "" "  ") keys)))))))

;;; MIME and decoded bodies

(defvar-local romacs-mail-show--body-cache nil
  "Decoded bodies (:text :html :sig-status :sig-info) by (NAME . DIGEST).
The digest is its file's: copies of a mail can differ.")

(defun romacs-mail-show--html-to-text (html)
  "HTML, a string, as the plain text `shr' renders it to."
  (require 'shr)
  (with-temp-buffer
    (insert html)
    (let ((shr-width 78) (shr-max-width 78) (shr-use-fonts nil) (shr-inhibit-images t))
      (shr-render-region (point-min) (point-max)))
    (let ((text (string-trim (buffer-string))))
      (if (romacs-secret-in 0 (length html) html) (propertize text 'romacs-secret t) text))))

(defun romacs-mail-show--find-part-by-prefix (handle prefix)
  "Find the first MIME leaf handle in HANDLE whose media type starts with PREFIX."
  (cond
   ((null handle) nil)
   ((stringp (car handle))
    (cl-some (lambda (sub) (romacs-mail-show--find-part-by-prefix sub prefix))
             (cdr handle)))
   ((bufferp (car handle))
    (let ((type (car-safe (nth 1 handle))))
      (and (stringp type) (string-prefix-p prefix type t) handle)))
   ((listp handle)
    (cl-some (lambda (sub) (romacs-mail-show--find-part-by-prefix sub prefix))
             handle))))

(defun romacs-mail-show--decode-part (part)
  "Return decoded UTF-8 text of MIME leaf handle PART, or nil."
  (when-let* ((raw (and part (mm-get-part part))) ((stringp raw)))
    ;; Transfer and character decoding both replace the original bytes.
    (let ((text (if (multibyte-string-p raw) raw (decode-coding-string raw 'utf-8))))
      (if (with-current-buffer (car part) (romacs-secret-in (point-min) (point-max)))
          (propertize text 'romacs-secret t)
        text))))

(defun romacs-mail-show--extract-parts (handles)
  "Extract (:text TEXT :html HTML) from MIME HANDLES."
  (let* ((plain (romacs-mail-show--decode-part (romacs-mail-show--find-part-by-prefix handles "text/plain")))
         (html (romacs-mail-show--decode-part (romacs-mail-show--find-part-by-prefix handles "text/html"))))
    (list :text (or plain (and html (romacs-mail-show--html-to-text html))) :html html)))

(defun romacs-mail-show--classify-sig (sec-error info)
  "Classify EPG verification SEC-ERROR and INFO as `good', `bad' or `unknown'."
  (cond
   (sec-error 'bad)
   ((not (stringp info)) 'unknown)
   ((string-match-p "\\b\\(Bad\\|Failed\\|Corrupted\\|Expired\\|Revoked\\)\\b" info) 'bad)
   ((string-match-p "\\b\\(Good\\|OK\\)\\b" info) 'good)
   (t 'unknown)))

(defun romacs-mail-show--sig-face (sig-status)
  "Return the semantic face for EPG verification SIG-STATUS."
  (pcase sig-status
    ('good 'success)
    ('bad 'error)
    (_ 'romacs-mail-muted)))

(defun romacs-mail-show--verify-status (handles)
  "Inspect MIME HANDLES for EPG verification status: (STATUS . INFO)."
  (cond
   ((null handles) (cons 'unknown nil))
   ((stringp (car handles))
    (let* ((ctl (car handles))
           (sec-err (get-text-property 0 'sec-error ctl))
           (info (get-text-property 0 'gnus-info ctl))
           (own (romacs-mail-show--classify-sig sec-err info)))
      (if (not (eq own 'unknown))
          (cons own info)
        (or (cl-some (lambda (sub)
                       (let ((res (romacs-mail-show--verify-status sub)))
                         (and (not (eq (car res) 'unknown)) res)))
                     (cdr handles))
            (cons 'unknown info)))))
   ((listp handles)
    (or (cl-some (lambda (sub)
                   (let ((res (romacs-mail-show--verify-status sub)))
                     (and (not (eq (car res) 'unknown)) res)))
                 handles)
        (cons 'unknown nil)))
   (t (cons 'unknown nil))))

(defun romacs-mail-show--decode-crypto (path)
  "Decode an encrypted or signed RFC 5322 message at PATH via mm-decode/EPG.
Normalizes CRLF to LF and returns (:text :html :sig-status :sig-info)."
  (when (and (stringp path) (not (string-empty-p path)) (file-regular-p path) (file-readable-p path))
    (require 'mm-decode)
    (condition-case nil
        (with-temp-buffer
          (let ((coding-system-for-read 'raw-text-dos) (inhibit-eol-conversion nil))
            (insert-file-contents path))
          ;; The verifier decodes its own output using the read coding system.
          (setq buffer-file-coding-system 'no-conversion)
          (let ((coding-system-for-read 'no-conversion) (mm-verify-option 'always)
                (mm-decrypt-option 'always) (handles nil))
            (unwind-protect
                (progn
                  (setq handles (mm-dissect-buffer t))
                  (let ((sig (romacs-mail-show--verify-status handles))
                        (parts (romacs-mail-show--extract-parts handles)))
                    (list :text (plist-get parts :text) :html (plist-get parts :html)
                          :sig-status (car sig) :sig-info (cdr sig))))
              (when handles (mm-destroy-parts handles)))))
      (error nil))))

(defun romacs-mail-show--compute-body-data (msg &optional no-decrypt)
  "Decode MSG, or with NO-DECRYPT leave protected bodies sealed."
  (let* ((body (gethash "body" msg))
         (body-file (gethash "body_file" msg))
         (path (gethash "path" msg))
         (crypto-p (or (eq (gethash "encrypted" msg) t) (eq (gethash "signed" msg) t)))
         (crypto (and crypto-p (not no-decrypt) (romacs-mail-show--decode-crypto path)))
         (text (or (plist-get crypto :text)
                   (and (stringp body) body)
                   (and (stringp body-file) (file-readable-p body-file)
                        (with-temp-buffer (insert-file-contents body-file) (buffer-string)))
                   "")))
    (if (and crypto-p no-decrypt)
        (list :text text :sealed t)
      (list :text text :html (plist-get crypto :html)
            :sig-status (or (plist-get crypto :sig-status) 'unknown)
            :sig-info (plist-get crypto :sig-info)))))

(defun romacs-mail-show--body-key (msg)
  "The decode cache key for MSG and its particular file."
  (cons (romacs-mail-name msg) (gethash "digest" msg)))

(defun romacs-mail-show--message-data (msg &optional decode-if-needed)
  "Return cached body plist for MSG, decoding once when DECODE-IF-NEEDED."
  (let ((id (romacs-mail-show--body-key msg)))
    (or (and romacs-mail-show--body-cache (gethash id romacs-mail-show--body-cache))
        (when decode-if-needed
          (let ((data (romacs-mail-show--compute-body-data msg)))
            (when romacs-mail-show--body-cache
              (puthash id data romacs-mail-show--body-cache))
            data)))))

(defun romacs-mail-show-resolve-body (msg)
  "Return decoded plain-text body for message hash table MSG, using cache if live."
  (plist-get (romacs-mail-show--message-data msg t) :text))

;;; Original message preparation for a reply or forward

(defun romacs-mail-message--insert-headers (path)
  "Insert the decoded headers of the message file PATH and a blank line.
Signal `user-error' when it is not there: a view has not all headers."
  (condition-case nil
      (insert-file-contents path)
    (error (user-error "The message's file is not there: look again")))
  (goto-char (point-min))
  (while (search-forward "\r\n" nil t)
    (replace-match "\n" t t))
  (goto-char (point-min))
  (delete-region (if (search-forward "\n\n" nil t) (point) (point-max)) (point-max))
  (rfc2047-decode-region (point-min) (point-max))
  (dolist (hdr '("Content-Type" "Content-Transfer-Encoding" "MIME-Version"))
    (message-remove-header hdr))
  (goto-char (point-max))
  (unless (string-suffix-p "\n\n" (buffer-string))
    (insert "\n\n")))

(defun romacs-mail-message-original (msg)
  "Create a temporary buffer holding MSG with decoded headers and body."
  (require 'message)
  (require 'rfc2047)
  ;; Headers first: marking the mail read renames its file at any time.
  (let* ((headers (with-temp-buffer
                    (romacs-mail-message--insert-headers (gethash "path" msg))
                    (buffer-string)))
         (body (replace-regexp-in-string "\r\n?" "\n" (or (romacs-mail-show-resolve-body msg) "") t t)))
    (with-current-buffer (generate-new-buffer " *romacs-mail-orig*")
      (insert headers body)
      (goto-char (point-min))
      (current-buffer))))

;;; Quoted text

(defvar-local romacs-mail-show--open-folds nil
  "Hash table of (MESSAGE-ID . QUOTE-INDEX) keys for quotes shown unfolded.")
(defcustom romacs-mail-show-fold-depth 3
  "Minimum quote nesting depth that auto-folds when long.
Contiguous runs at this depth or deeper longer than
`romacs-mail-show-fold-lines' fold; shallower quotes stay inline for
reply context.  Nil disables automatic quote folding."
  :type '(choice (const :tag "Never auto-fold" nil) natnum)
  :group 'romacs-mail)

(defcustom romacs-mail-show-fold-lines 4
  "Contiguous deep quoted blocks longer than this many lines fold to one line."
  :type 'natnum
  :group 'romacs-mail)

(defun romacs-mail-show--body-blocks (text)
  "Split TEXT into text, shallow quote, and foldable deep-quote blocks."
  (romacs-mail-body-blocks text romacs-mail-show-fold-depth))

(defun romacs-mail-show--fold-line (key count open)
  "Return the line leading a fold KEY of COUNT deep quoted lines, OPEN or not."
  (propertize (concat (romacs-mail-glyph (if open 'open 'closed) 'romacs-mail-quote-rail-3)
                      (propertize (format " %d quoted lines" count) 'face 'romacs-mail-quoted-3)
                      "\n")
              'romacs-mail-fold key
              'romacs-mail-fold-line t
              'mouse-face 'highlight
              'help-echo (romacs-key-hint
                          (if open "\\[romacs-mail-show-open-or-toggle]: fold the quote"
                            "\\[romacs-mail-show-open-or-toggle]: show the quote"))))

(defun romacs-mail-show--insert-body (text &optional msg-id)
  "Insert message body TEXT of MSG-ID with depth-coded quotes and muted signature."
  (let ((index 0) (in-sig nil))
    (dolist (block (romacs-mail-show--body-blocks text))
      (pcase block
        (`(text . ,line)
         (when (member line '("-- " "--")) (setq in-sig t))
         (insert (cond (in-sig (propertize line 'face 'romacs-mail-context))
                       ((romacs-mail-attribution-p line) (propertize line 'face 'romacs-mail-muted))
                       (t line))
                 "\n"))
        (`(quote . ,lines)
         (dolist (line lines) (insert (romacs-mail-propertize-quote line))))
        (`(deep-quote . ,lines)
         (let ((key (cons msg-id index)))
           (setq index (1+ index))
           (if (<= (length lines) romacs-mail-show-fold-lines)
               (dolist (line lines) (insert (romacs-mail-propertize-quote line)))
             (let ((open (and romacs-mail-show--open-folds (gethash key romacs-mail-show--open-folds))))
               (insert (romacs-mail-show--fold-line key (length lines) open))
               (when open
                 (dolist (line lines) (insert (romacs-mail-propertize-quote line key))))))))))))

;;; Words a search or filter found

(defvar-local romacs-mail-show-terms nil
  "Words this buffer's messages were found by (a search's, a filter's),
marked where they show; a trailing `*' marks a prefix.")

(defconst romacs-mail-show--most-marks 500
  "Most places one word is marked: a one-letter filter is not worth more.")

(defun romacs-mail-show-mark-terms (terms)
  "Mark TERMS, words, where this buffer shows them, as `romacs-mail-show-terms'."
  (setq romacs-mail-show-terms terms)
  (remove-overlays (point-min) (point-max) 'romacs-mail-term t)
  (when terms
    (let ((text (buffer-substring-no-properties (point-min) (point-max))))
      (dolist (term terms)
        (pcase-dolist (`(,beg . ,end) (romacs-mail-places (string-trim-right term "\\*") text romacs-mail-show--most-marks))
          (let ((ov (make-overlay (+ (point-min) beg) (+ (point-min) end))))
            (overlay-put ov 'romacs-mail-term t)
            (overlay-put ov 'evaporate t)
            (overlay-put ov 'face 'romacs-mail-match)))))))

(provide 'romacs-mail-message)
;;; romacs-mail-message.el ends here
