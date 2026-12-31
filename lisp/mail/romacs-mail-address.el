;;; romacs-mail-address.el --- Complete recipients in a draft -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; `completion-at-point' in To, Cc and the like asks for a person of the mail
;; index, by name or address, and writes them in place of the entry at point.
;; While the daemon answers, typing continues in the draft.
;; The addresses of a mail also say which account answers it.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'mail-parse)
(require 'mailabbrev)
(require 'romacs-mail-find)

(defvar message-dont-reply-to-names)
(defvar romacs-mail-accounts)
(declare-function message-narrow-to-headers "message" ())

(defconst romacs-mail-address--headers
  "^\\(?:Resent-\\)?\\(?:To\\|B?Cc\\|Reply-To\\|Mail-Followup-To\\|Mail-Copies-To\\):"
  "Headers whose entries are people one writes to.")

(defun romacs-mail-address-format (name address)
  "ADDRESS as a header entry, after NAME when it has one."
  (cond ((string-empty-p (or name "")) address)
        ((string-match-p "[][()<>@,;:\\\".]" name) (format "%S <%s>" name address))
        (t (format "%s <%s>" name address))))

(defun romacs-mail-address-reply (alter recipient)
  "Apply ALTER to RECIPIENT and quote a display phrase containing @.
Leave a bare address before angle brackets for the daemon to check:
it might be a separate recipient missing a comma."
  (let* ((pair (if alter (funcall alter recipient) recipient))
         (entry (cdr pair)))
    (if (and (stringp entry)
             (string-match "\\`[ \t]*\\([^<>\"@]+@[^<>\"@]+?\\)[ \t]+<\\([^<>]+\\)>[ \t]*\\'" entry)
             (string-match-p "[ \t]" (match-string 1 entry)))
        (cons (car pair) (romacs-mail-address-format (match-string 1 entry) (match-string 2 entry)))
      pair)))

(defun romacs-mail-address-normalize ()
  "Collapse double spaces after commas in `To' and `Cc' headers in place."
  (save-excursion
    (save-restriction
      (message-narrow-to-headers)
      (goto-char (point-min))
      (while (re-search-forward "^\\(?:To\\|Cc\\):" nil t)
        (let ((end (save-excursion
                     (forward-line 1)
                     (while (looking-at-p "[ \t]") (forward-line 1))
                     (point))))
          (while (re-search-forward ",[ \t]\\{2,\\}" end t)
            (replace-match ", " t t)))))))

;;; The account a mail was sent to

(defun romacs-mail-address--of (header-values)
  "Extract lowercase bare addresses from HEADER-VALUES."
  (let ((addrs nil))
    (dolist (val header-values)
      (when (and (stringp val) (not (string-empty-p (string-trim val))))
        (dolist (pair (mail-header-parse-addresses val))
          (when (and (stringp (car pair)) (not (string-empty-p (car pair))))
            (push (downcase (car pair)) addrs)))))
    (nreverse addrs)))

(defun romacs-mail-address--account (addrs accounts)
  "Return the first entry in ACCOUNTS whose `:address' appears in ADDRS."
  (cl-find-if (lambda (entry)
                (let ((addr (plist-get (cdr entry) :address)))
                  (and (stringp addr) (member (downcase addr) addrs))))
              accounts))

(defun romacs-mail-address-account (header-values accounts &optional fallback-values)
  "Match an account in ACCOUNTS from HEADER-VALUES, FALLBACK-VALUES, or first."
  (or (romacs-mail-address--account
       (romacs-mail-address--of header-values) accounts)
      (and fallback-values
           (romacs-mail-address--account
            (romacs-mail-address--of fallback-values) accounts))
      (car accounts)))

(defun romacs-mail-address-from (buffer)
  "The address in the From header of BUFFER, a mail being written, or nil."
  (with-current-buffer buffer
    (save-excursion
      (save-restriction
        (message-narrow-to-headers)
        (when-let* ((from (mail-fetch-field "from"))
                    (address (car-safe (car (ignore-errors (mail-header-parse-addresses from))))))
          (unless (string-blank-p address) address))))))

(defun romacs-mail-address-sender (buffer)
  "The address that BUFFER, a mail as it goes out, says it is from.
Refuse one that says none, or one of no account when there are any: a hook can
have changed that, and another account is not to send it."
  (let ((from (romacs-mail-address-from buffer)))
    (unless from (user-error "Message has no From address: not sent"))
    (unless (or (null romacs-mail-accounts)
                (romacs-mail-address--account (list (downcase from)) romacs-mail-accounts))
      (user-error "Sender %s does not match any configured account in romacs-mail-accounts" from))
    from))

(defun romacs-mail-address-dont-reply-regexp (accounts)
  "Return a `message-dont-reply-to-names' regexp covering all ACCOUNTS."
  (let* ((addrs (delq nil (mapcar (lambda (e) (plist-get (cdr e) :address)) accounts)))
         (own (and addrs (regexp-opt addrs)))
         (others (bound-and-true-p message-dont-reply-to-names)))
    (cond
     ((and own (stringp others)) (concat "\\(?:" others "\\)\\|\\(?:" own "\\)"))
     (own own)
     (t others))))

;;; The recipient at point

;; A comma in double quotes is part of a name.
(defun romacs-mail-address--skip-entry ()
  "Move to the comma or line end that ends the entry at point."
  (while (progn (skip-chars-forward "^\",\n") (eq (char-after) ?\"))
    (forward-char)
    (skip-chars-forward "^\"\n")
    (unless (eolp) (forward-char))))

(defun romacs-mail-address--bounds ()
  "The entry at point in a recipient header, as (START . END), or nil."
  (let ((mail-abbrev-mode-regexp romacs-mail-address--headers)
        (case-fold-search t)
        (origin (point)))
    (save-excursion
      (when (and (mail-abbrev-in-expansion-header-p)
                 (progn (end-of-line)
                        (re-search-backward romacs-mail-address--headers nil t))
                 (<= (goto-char (match-end 0)) origin))
        (skip-chars-forward " \t\n" origin)
        (let ((start (point)))
          (romacs-mail-address--skip-entry)
          (while (< (point) origin)
            (forward-char)
            (skip-chars-forward " \t\n" origin)
            (setq start (point))
            (romacs-mail-address--skip-entry))
          (skip-chars-backward " \t" origin)
          (cons start (point)))))))

(defun romacs-mail-address--candidate (person names entries)
  (let ((address (gethash "address" person)) (name (gethash "name" person)))
    (puthash address name names)
    (if (not entries) address
      (let ((entry (romacs-mail-address-format name address)))
        (puthash entry address entries)
        entry))))

(defun romacs-mail-address--table (names &optional entries)
  "Record each address's name in NAMES.  With ENTRIES, offer whole
header entries for insertion, mapped back to addresses for display."
  (let ((typed ""))
    (lambda (string pred action)
      (pcase action
        ('metadata
         `(metadata (category . romacs-mail-address)
                    (completion-styles romacs-mail-address--style)
                    (display-sort-function . identity)
                    (affixation-function
                     . ,(lambda (cands)
                         (when entries (setq cands (mapcar (lambda (c) (gethash c entries)) cands)))
                         (romacs-mail-find--people-rows cands names typed)))))
        (`(boundaries . ,_) nil)
        (_
         (when entries (add-hook 'completion-in-region-mode-hook #'romacs-mail-address--release nil t))
         (setq typed (string-trim string))
         (let ((all (mapcar (lambda (p) (romacs-mail-address--candidate p names entries))
                            (romacs-mail-find--people nil typed))))
           (pcase action
             ('nil (if (member string all) t string))
             ('t (if pred (seq-filter pred all) all))
             ('lambda (and (member string all) t)))))))))

(defun romacs-mail-address--style-all (string table pred _point)
  "Offer TABLE's matches for the whole recipient STRING, subject to PRED."
  (all-completions string table pred))

(add-to-list 'completion-styles-alist
             '(romacs-mail-address--style romacs-mail-find--style-try romacs-mail-address--style-all
                                          "Recipients as matched by the address book."))
(add-to-list 'completion-category-defaults '(romacs-mail-address (styles romacs-mail-address--style)))

(defun romacs-mail-address-read (prompt &optional initial)
  "Read a person of the mail index with PROMPT, INITIAL the text to start.
Return them as a header entry, or the text typed when it names nobody."
  (let* ((names (make-hash-table :test #'equal))
         (chosen (minibuffer-with-setup-hook
                     (lambda () (setq-local completion-styles nil))
                   (string-trim (completing-read prompt (romacs-mail-address--table names)
                                                 nil nil initial t)))))
    (romacs-mail-address-format (gethash chosen names) chosen)))

(declare-function romacs-complete-at-point "completion-region" (start end table &optional pred))

(defun romacs-mail-address--release ()
  (unless completion-in-region-mode
    (remove-hook 'completion-in-region-mode-hook #'romacs-mail-address--release t)
    (romacs-mail-find-forget-people)))

(defun romacs-mail-address--region (bounds)
  "Keep lookup and replacement inside the current recipient."
  (let ((table (romacs-mail-address--table (make-hash-table :test #'equal)
                                           (make-hash-table :test #'equal)))
        (completion-extra-properties nil)
        (completion-in-region-mode-predicate
         (lambda ()
           (when-let* ((entry (romacs-mail-address--bounds)))
             (and (= (car entry) (car completion-in-region--data))
                  (= (cdr entry) (cadr completion-in-region--data)))))))
    (completion-in-region (car bounds) (cdr bounds) table)))

(defun romacs-mail-address--complete (bounds)
  "Replace the recipient at BOUNDS if the draft stays unchanged while reading.
A mail alias before point expands instead.  Return t when done."
  (cond
   ((expand-abbrev))
   ((and (not noninteractive) (display-graphic-p) (eq (current-buffer) (window-buffer))
         (eq completion-in-region-function #'romacs-complete-at-point))
    (romacs-mail-address--region bounds))
   (t
    (let* ((source (current-buffer))
           (tick (buffer-chars-modified-tick))
           (start (car bounds)) (end (cdr bounds))
           (entry (romacs-mail-address-read "Recipient: " (buffer-substring-no-properties start end))))
      (unless (string-empty-p entry)
        (unless (and (eq source (current-buffer))
                     (= tick (buffer-chars-modified-tick))
                     (equal bounds (romacs-mail-address--bounds)))
          (user-error "Draft or recipient changed during completion"))
        (goto-char start)
        (delete-region start end)
        (insert entry)))))
  t)

(defun romacs-mail-address-at-point ()
  "Complete a recipient, for `completion-at-point-functions'.
Return a function so only an explicit request starts the lookup."
  (when-let* ((bounds (romacs-mail-address--bounds)))
    (lambda () (romacs-mail-address--complete bounds))))

(provide 'romacs-mail-address)
;;; romacs-mail-address.el ends here
