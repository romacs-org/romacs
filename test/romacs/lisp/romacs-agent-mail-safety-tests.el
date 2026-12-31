;;; romacs-agent-mail-safety-tests.el --- What mail hooks and late calls must leave alone -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A hook of the user's can go to another draft, fail, or outlast the call that
;; ran it.  No daemon runs and no mail is sent.  The tests refuse a session in
;; use (`romacs-mail-test-buffers--excursion').

;;; Code:

(require 'ert)
(require 'ert-x)
(require 'cl-lib)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-agent-test-state)
  (require 'romacs-mail-buffer-test-support "mail/romacs-mail-buffer-test-support"))
(require 'romacs-agent)
(require 'romacs-mail-bridge)
(require 'romacs-mail-search)
(require 'romacs-mail-send)
(require 'romacs-mail-show)

(defvar romacs-mcp--deferred)

(defvar romacs-agent-mail-safety-tests--asked nil
  "What the daemon was asked, newest first, each (METHOD PARAMS REPLY).")

(defvar romacs-agent-mail-safety-tests--made nil
  "The buffers a test made, newest first.")

(defvar romacs-agent-mail-safety-tests--seen nil
  "The buffers in which functions of a hook ran, newest first.")

(defun romacs-agent-mail-safety-tests--note ()
  "Note that the test made the current buffer."
  (cl-pushnew (current-buffer) romacs-agent-mail-safety-tests--made))

(defun romacs-agent-mail-safety-tests--ask (method params &optional reply admit)
  "Note that METHOD was asked with PARAMS for REPLY, unless ADMIT withdraws it."
  (if (and admit (not (funcall admit)))
      (funcall reply nil (romacs-mail--error "withdrawn" "Withdrawn"))
    (push (list method params reply) romacs-agent-mail-safety-tests--asked)))

(defmacro romacs-agent-mail-safety-tests--with (&rest body)
  "Run BODY with an account and nothing of the session that runs it.
Its files go to `dir', a directory of its own.  The buffer is a neutral one,
so that a hook bound in BODY is bound for all."
  (declare (indent 0) (debug t))
  `(romacs-mail-test-buffers--excursion
     (ert-with-temp-directory dir
       :suffix "-rmail"
       (with-temp-buffer
         (let* ((process-environment (cons (concat "XDG_RUNTIME_DIR=" dir) process-environment))
                (romacs-mail-accounts '(("Work" :address "me@example.org" :name "Me" :smtp "smtp.example.org:587")))
                (romacs-mail--conn nil) (romacs-agent-mail--free-slots nil)
                (romacs-mail--folders nil) (romacs-mail--tag-counts nil) (romacs-mail-tags-functions nil)
                (romacs-mail--tags-asked 0) (romacs-mail--tags-read 0) (romacs-mail--tags-old 0)
                (romacs-mail-changed-functions '(romacs-mail--tags-changed))
                (romacs-mcp--active nil) (romacs-mcp--deferred nil)
                (romacs-agent-mail-safety-tests--asked nil) (romacs-agent-mail-safety-tests--made nil)
                (romacs-agent-mail-safety-tests--seen nil)
                (message-auto-save-directory nil) (inhibit-message t) (message-generate-new-buffers 'unsent)
                (message-mode-hook (cons #'romacs-agent-mail-safety-tests--note message-mode-hook)))
           (cl-letf (((symbol-function 'romacs-mail-request) #'romacs-agent-mail-safety-tests--ask))
             ,@body))))))

(defun romacs-agent-mail-safety-tests--call (name &rest arguments)
  "MCP's answer of the tool NAME to ARGUMENTS: JSON, (error TEXT), or deferred."
  (let ((answer (romacs-mcp--call (romacs-mcp--object "name" name "arguments" (apply #'romacs-mcp--object arguments)) t)))
    (if (consp answer) answer
      (let ((text (gethash "text" (aref (gethash "content" answer) 0))))
        (if (eq t (gethash "isError" answer)) (list 'error text) (json-parse-string text))))))

(defun romacs-agent-mail-safety-tests--reply (method result)
  "Answer the last request, of METHOD, with RESULT."
  (let ((last (pop romacs-agent-mail-safety-tests--asked)))
    (should (equal method (car last)))
    (funcall (nth 2 last) result nil)))

(defun romacs-agent-mail-safety-tests--mine ()
  "A saved draft of the user's, with a copy to keep."
  (with-current-buffer (generate-new-buffer "*mine*")
    (insert "To: b@example.org\nFcc: ~/sent\nSubject: Mine\n" mail-header-separator "\nAs agreed.\n\n> > Nested.\n")
    (message-mode)
    (push-mark (point-min) t)
    (set-buffer-modified-p nil)
    (current-buffer)))

(defun romacs-agent-mail-safety-tests--state (draft)
  "All of DRAFT that what is done in another must leave as it was."
  (with-current-buffer draft
    (list (buffer-string) (buffer-modified-p) (point) (mark t) mode-name romacs-mail-send--kind header-line-format
          (bound-and-true-p romacs-mail-send--transport-mode) (bound-and-true-p romacs-mail-compose-minor-mode)
          (length (overlays-in (point-min) (point-max))))))

(defun romacs-agent-mail-safety-tests--strays (mine)
  "Two functions for a hook, each of which notes its buffer and goes to MINE."
  (let ((stray (lambda () (push (current-buffer) romacs-agent-mail-safety-tests--seen) (set-buffer mine))))
    (list (lambda () (funcall stray)) (lambda () (ignore 'second) (funcall stray)))))

(defun romacs-agent-mail-safety-tests--both-in (draft)
  "Check that both functions of a hook that strays ran in DRAFT, once each."
  (should (equal (list draft draft) romacs-agent-mail-safety-tests--seen)))

(defconst romacs-agent-mail-safety-tests--text (concat "To: a@example.org\nSubject: Plans\n" mail-header-separator "\nText.\n")
  "The text of a draft.")

(defun romacs-agent-mail-safety-tests--sent (how &rest arguments)
  "The headers and text of a mail as it is sent, with ARGUMENTS for `mail_send'.
HOW is `tool', or `hand' for one that cites an original too."
  (if (eq how 'tool)
      (progn (apply #'romacs-agent-mail-safety-tests--call "mail_send" arguments)
             (pcase-let ((`(,method ,params) (pop romacs-agent-mail-safety-tests--asked)))
               (should (equal "send" method))
               (with-temp-buffer (insert-file-contents (gethash "path" params)) (buffer-string))))
    (let ((sent nil))
      (romacs-mail-compose "a@example.org" "Plans")
      (message-goto-body)
      (save-excursion (insert "From: a@example.org\n\nText.\n") (push-mark (point) t))
      (message-cite-original)
      (setq-local message-send-mail-function (lambda () (push (buffer-string) sent)))
      (should (message-send))
      (should (length= sent 1))
      (car sent))))

(ert-deftest romacs-agent-mail-safety-message-s-own-hooks-start-in-the-draft ()
  "Each function of a hook that Message runs itself does, also after one that
went to another draft."
  (pcase-dolist (`(,hook . ,ways) '((message-signature-setup-hook tool hand) (message-header-setup-hook tool hand)
                                    (message-setup-hook tool hand) (message-send-hook tool hand) (message-header-hook tool hand)
                                    (message-sent-hook hand) (mail-citation-hook hand)))
    (dolist (how ways)
      (ert-info ((format "%s, by %s" hook how) :prefix "Hook: ")
        (romacs-agent-mail-safety-tests--with
          (let* ((mine (romacs-agent-mail-safety-tests--mine)) (before (romacs-agent-mail-safety-tests--state mine)) (after nil)
                 (next (lambda ()
                         (push (current-buffer) romacs-agent-mail-safety-tests--seen)
                         (goto-char (point-min))
                         (insert "X-Next: 1\n")
                         (setq after (buffer-string)))))
            (cl-progv (list hook) (list (list (car (romacs-agent-mail-safety-tests--strays mine)) next))
              (let ((sent (romacs-agent-mail-safety-tests--sent how "to" "a@example.org" "subject" "Plans" "body" "Text.")))
                (should (string-match-p "^To: a@example\\.org$" sent))
                (should (string-match-p "^\\(?:> \\)?Text\\.$" sent))
                ;; What is done once it went is not in it.
                (should (string-match-p "^X-Next: 1$" (if (eq hook 'message-sent-hook) after sent)))))
            (pcase-let ((`(,second ,first . ,more) romacs-agent-mail-safety-tests--seen))
              (should-not more)
              (should (eq first second))
              (should-not (eq mine first)))
            (should (equal before (romacs-agent-mail-safety-tests--state mine)))))))))

(defun romacs-agent-mail-safety-tests--new-draft (how)
  "A new draft, by HOW: `drafted' by a tool, `failed' to be sent, or `restored'."
  (pcase how
    ('drafted (get-buffer (gethash "draft" (romacs-agent-mail-safety-tests--call
                                            "mail_draft" "to" "a@example.org" "subject" "Plans" "body" "Text." "show" :false))))
    ('failed (romacs-mail-send--reopen-draft romacs-agent-mail-safety-tests--text nil "Refused"))
    ('restored
     (let ((draft (generate-new-buffer "*restored*")))
       (with-current-buffer draft
         (insert romacs-agent-mail-safety-tests--text)
         (message-mode)
         (dolist (restore '((romacs-mail-send--restore-transport (message-send-mail-function . romacs-mail-send-it))
                            (romacs-mail-send--restore-compose)
                            (romacs-mail-send--restore-compose (romacs-mail-send--kind . compose))))
           (funcall (car restore) (cdr restore))
           (should (eq draft (current-buffer)))))
       draft))))

(ert-deftest romacs-agent-mail-safety-a-new-draft-is-whole-wherever-one-function-goes ()
  "One that goes to another draft from a hook of the modes of a new one, or as
it makes a header, changes nothing there and leaves nothing undone here."
  (let ((flyspell (bound-and-true-p global-flyspell-mode)))
    (pcase-dolist (`(,from . ,ways) '((X-Note drafted) (text-mode-hook drafted failed) (message-mode-hook drafted failed)
                                      (auto-fill-mode-hook drafted failed) (abbrev-mode-hook drafted failed)
                                      (auto-save-mode-hook drafted failed) (mml-mode-hook drafted failed)
                                      (flyspell-mode-hook drafted failed) (change-major-mode-hook drafted failed)
                                      (change-major-mode-after-body-hook drafted failed) (hack-local-variables-hook drafted failed)
                                      (after-change-major-mode-hook drafted failed)
                                      (romacs-mail-send--transport-mode-hook drafted failed restored)
                                      (romacs-mail-compose-minor-mode-hook drafted failed restored)))
      (dolist (how ways)
        (ert-info ((format "%s, %s" from how) :prefix "Goes from: ")
          (romacs-agent-mail-safety-tests--with
            (unwind-protect
                (let* ((message-auto-save-directory (file-name-as-directory dir)) (message-fill-column 72)
                       (message-generate-headers-first t) (header (eq from 'X-Note))
                       (message-required-mail-headers `(,@(and header '((optional . X-Note))) ,@message-required-mail-headers))
                       (mine (progn (global-flyspell-mode 1) (romacs-agent-mail-safety-tests--mine)))
                       (state (lambda () (cons (buffer-file-name mine) (romacs-agent-mail-safety-tests--state mine))))
                       (before (funcall state)) (stray (car (romacs-agent-mail-safety-tests--strays mine)))
                       (draft (cl-letf (((symbol-function 'X-Note) (lambda () (funcall stray) "1")))
                                (cl-progv (and (not header) (list from))
                                    (list (cons stray (and (boundp from) (ensure-list (symbol-value from)))))
                                  (romacs-agent-mail-safety-tests--new-draft how)))))
                  (should (equal (list draft) (delete-dups romacs-agent-mail-safety-tests--seen)))
                  (should (equal before (funcall state)))
                  (with-current-buffer draft
                    (should (derived-mode-p 'message-mode))
                    (should (equal '("a@example.org" "Plans") (mapcar #'message-fetch-field '("To" "Subject"))))
                    (should (equal (and header "1") (message-fetch-field "X-Note")))
                    (should (string-search (concat mail-header-separator "\nText.") (buffer-string)))
                    (should (eq #'message--syntax-propertize syntax-propertize-function))
                    (should parse-sexp-ignore-comments)
                    (should (file-in-directory-p buffer-file-name dir))
                    (should-not (equal buffer-file-name (buffer-file-name mine)))
                    (should (equal '(t t compose) (list romacs-mail-send--transport-mode romacs-mail-compose-minor-mode
                                                        romacs-mail-send--kind)))))
              (global-flyspell-mode (if flyspell 1 -1)))))))))

(ert-deftest romacs-agent-mail-safety-a-draft-without-its-mode-is-none ()
  "One that a hook gave another mode is refused, and not left."
  (romacs-agent-mail-safety-tests--with
    (let ((message-setup-hook (list #'fundamental-mode)))
      (dolist (tool '(("mail_draft" "show" :false) ("mail_send") ("mail_send" "dry_run" t)))
        (ert-info ((format "%S" tool) :prefix "Call: ")
          (let ((answer (apply #'romacs-agent-mail-safety-tests--call (car tool) "to" "a@example.org" "body" "Text." (cdr tool))))
            (should (eq 'error (car-safe answer)))
            (should (string-search "fundamental-mode" (cadr answer))))
          (should romacs-agent-mail-safety-tests--made)
          (should-not (cl-some #'buffer-live-p romacs-agent-mail-safety-tests--made))
          (should-not romacs-agent-mail-safety-tests--asked)
          (setq romacs-agent-mail-safety-tests--made nil))))))

(ert-deftest romacs-agent-mail-safety-a-mode-ends-with-its-draft ()
  "Where a hook kills a new draft and goes to another, that one gets no mode."
  (dolist (how '(mode tool))
    (ert-info ((symbol-name how) :prefix "Made by: ")
      (romacs-agent-mail-safety-tests--with
        (let* ((mine (progn (romacs-mail-compose "b@example.org" "Mine") (set-buffer-modified-p nil) (current-buffer)))
               (state (lambda () (list (buffer-local-value 'major-mode mine)
                                       ;; A window that showed the one killed shows this.
                                       (cl-remove-if (lambda (local) (memq (car-safe local) '(buffer-display-count buffer-display-time)))
                                                     (buffer-local-variables mine))
                                       (romacs-agent-mail-safety-tests--state mine))))
               (before (funcall state)) (killed nil)
               (answer (with-temp-buffer
                         (let ((change-major-mode-hook (list (lambda ()
                                                               (push (current-buffer) killed)
                                                               (set-buffer mine)
                                                               (kill-buffer (car killed))))))
                           (if (eq how 'tool) (romacs-agent-mail-safety-tests--call "mail_draft" "to" "a@example.org" "show" :false)
                             (with-current-buffer (generate-new-buffer "*new*")
                               (condition-case failure (message-mode) (error (list 'error (cadr failure))))))))))
          (should (equal '(error "Selecting deleted buffer") answer))
          (should (length= killed 1))
          (should-not (buffer-live-p (car killed)))
          (should (equal before (funcall state)))
          (should (buffer-local-value 'romacs-mail-send--transport-mode mine)))))))

(ert-deftest romacs-agent-mail-safety-a-form-letter-is-asked-for-by-its-own-recipient ()
  "Also where a hook of its mode goes to another draft."
  (romacs-agent-mail-safety-tests--with
    (let* ((mine (romacs-agent-mail-safety-tests--mine)) (before (romacs-agent-mail-safety-tests--state mine)) (asked nil)
           (message-mode-hook (list (car (romacs-agent-mail-safety-tests--strays mine)))))
      (insert (string-replace "a@" "one@" romacs-agent-mail-safety-tests--text) message-form-letter-separator
              (string-replace "a@" "two@" romacs-agent-mail-safety-tests--text))
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (prompt) (push prompt asked) nil)))
        (save-window-excursion (message-send-form-letter)))
      (should (length= asked 2))
      (should (string-search "one@example.org" (cadr asked)))
      (should (string-search "two@example.org" (car asked)))
      (should-not (memq mine romacs-agent-mail-safety-tests--seen))
      (should (equal before (romacs-agent-mail-safety-tests--state mine))))))

(ert-deftest romacs-agent-mail-safety-a-mail-sent-again-ends-its-own-buffer ()
  "Not the draft to which a function of `message-sent-hook' went."
  (romacs-agent-mail-safety-tests--with
    (let* ((mine (romacs-agent-mail-safety-tests--mine)) (before (romacs-agent-mail-safety-tests--state mine)) (sent nil) (names nil)
           (message-send-mail-function (lambda () (push (buffer-string) sent)))
           (message-sent-hook (list (lambda ()
                                      (push (buffer-name) names)
                                      (set-buffer mine))
                                    (lambda () (push (buffer-name) names)))))
      (insert "From: b@example.org\nTo: me@example.org\nSubject: Plans\n\nText.\n")
      (message-resend "a@example.org")
      (should (length= sent 1))
      (should (string-match-p "^Resent-To: a@example\\.org$" (car sent)))
      (should (equal '(" *message resend*" " *message resend*") names))
      (should (buffer-live-p mine))
      (should (equal before (romacs-agent-mail-safety-tests--state mine)))
      (should-not (get-buffer " *message resend*")))))

(defun romacs-agent-mail-safety-tests--killer (mine &optional name)
  "A function that once kills the current buffer, and goes to MINE.
With the regexp NAME it kills the one of that name, when there is one."
  (let ((done nil))
    (lambda (&rest _)
      (when-let* ((buffer (and (not done)
                               (if name (cl-find name (buffer-list) :key #'buffer-name :test #'string-match-p) (current-buffer))))
                  (kill-buffer-query-functions '(always)))
        (setq done t)
        (with-current-buffer buffer (set-buffer-modified-p nil))
        (kill-buffer buffer)
        (set-buffer mine)
        nil))))

(defun romacs-agent-mail-safety-tests--saved-mail ()
  "A saved mail of the user's that could be sent, and a function for all of it."
  (let ((mine (save-window-excursion (save-current-buffer (romacs-mail-compose "b@example.org" "Mine") (current-buffer)))))
    (with-current-buffer mine
      (message-replace-header "Fcc" "~/sent")
      (setq message-encoded-mail-cache "Mine")
      (set-buffer-modified-p nil))
    (cons mine (lambda ()
                 (list (romacs-agent-mail-safety-tests--state mine) (with-current-buffer mine (without-restriction (buffer-string)))
                       (mapcar (lambda (local) (buffer-local-value local mine))
                               '(major-mode message-encoded-mail-cache message-sent-message-via message-send-mail-real-function
                                 enable-multibyte-characters)))))))

(ert-deftest romacs-agent-mail-safety-a-mail-ends-with-its-buffer ()
  "Where a hook kills what is sent and goes to a saved mail, nothing goes, and
that one is as it was."
  (pcase-dolist (`(,from ,name . ,ways)
                 '((message-mode-hook "\\` \\*romacs-agent-mail-encode" live dry) (message-send-hook nil live dry hand)
                   (message-header-hook nil live dry hand) (sign "\\` message temp" live dry hand)
                   (sign "\\` \\*romacs-agent-mail-encode" live dry)))
    (dolist (how ways)
      (ert-info ((format "%s, %s" from how) :prefix "Killed by: ")
        (romacs-agent-mail-safety-tests--with
          (pcase-let* ((`(,mine . ,state) (romacs-agent-mail-safety-tests--saved-mail)) (before (funcall state)) (next nil)
                       (killer (romacs-agent-mail-safety-tests--killer mine name)) (signs (eq from 'sign))
                       ;; That one writes where it is called.
                       (mml-sign-alist `(("pgpmime" ,(lambda (&rest _) (save-current-buffer (funcall killer))) list)))
                       (draft (and (eq how 'hand) (progn (romacs-mail-compose "a@example.org" "Plans") (current-buffer)))))
            (when (and draft signs) (mml-secure-message-sign-pgpmime))
            ;; Any mode runs the rest of its own hook wherever one function of it goes.
            (cl-progv (and (not signs) (list from))
                (list (cons killer (and (not (eq from 'message-mode-hook)) (list (lambda () (push (current-buffer) next))))))
              (let ((answer (if draft (condition-case failure (message-send) (error (list 'error (cadr failure))))
                              (romacs-agent-mail-safety-tests--call "mail_send" "to" "a@example.org" "body" "Text." "sign" (if signs t :false)
                                                                    "dry_run" (if (eq how 'dry) t :false)))))
                (should (equal '(error "Selecting deleted buffer") answer))))
            (should-not next)
            (should-not romacs-agent-mail-safety-tests--asked)
            (should-not (directory-files-recursively dir "\\.eml\\'"))
            (should (equal before (funcall state)))))))))

(ert-deftest romacs-agent-mail-safety-a-new-draft-that-is-killed-is-none ()
  "What a function of the user's kills as it is made is not made of another."
  (pcase-dolist (`(,from . ,ways) '((message-mode-hook drafted failed) (mml-mode-hook drafted failed) (auto-fill-mode-hook drafted)
                                    (abbrev-mode-hook drafted) (auto-save-mode-hook drafted) (message-default-headers drafted)
                                    (romacs-mail-send--transport-mode-hook drafted failed restored)
                                    (romacs-mail-compose-minor-mode-hook drafted failed restored)
                                    (message-header-setup-hook drafted) (message-setup-hook drafted) (message-signature drafted)
                                    (X-Note drafted) (message-citation-line-function cited)))
    (dolist (how ways)
      (ert-info ((format "%s, %s" from how) :prefix "Killed by: ")
        (romacs-agent-mail-safety-tests--with
          (pcase-let* ((`(,mine . ,state) (romacs-agent-mail-safety-tests--saved-mail))
                       (before (progn (with-current-buffer mine (set-buffer-modified-p t)) (funcall state)))
                       (killer (romacs-agent-mail-safety-tests--killer mine)) (message-generate-headers-first t)
                       (message-fill-column 72) (message-auto-save-directory (file-name-as-directory dir))
                       (message-required-mail-headers `(,@(and (eq from 'X-Note) '((optional . X-Note))) ,@message-required-mail-headers)))
            (when (eq how 'cited)
              (romacs-mail-compose "a@example.org" "Plans")
              (message-goto-body)
              (save-excursion (insert "From: a@example.org\n\nText.\n") (push-mark (point) t)))
            (cl-progv (and (not (eq from 'X-Note)) (list from)) (list (if (string-suffix-p "-hook" (symbol-name from)) (list killer) killer))
              (cl-letf (((symbol-function 'X-Note) killer))
                (should (equal "Selecting deleted buffer"
                               (condition-case failure
                                   (pcase how
                                     ('drafted (cadr (romacs-agent-mail-safety-tests--call
                                                      "mail_draft" "to" "a@example.org" "body" "Text." "show" :false)))
                                     ((or 'failed 'restored) (romacs-agent-mail-safety-tests--new-draft how))
                                     ('cited (message-cite-original)))
                                 (error (cadr failure)))))))
            (should (equal before (funcall state)))
            (should-not (cl-some #'buffer-live-p (remq mine romacs-agent-mail-safety-tests--made)))))))))

(ert-deftest romacs-agent-mail-safety-a-mail-sent-again-ends-no-other-buffer ()
  "Also where `message-sent-hook' killed its buffer first, or fails."
  (dolist (how '(kills fails))
    (ert-info ((symbol-name how) :prefix "The hook: ")
      (romacs-agent-mail-safety-tests--with
        (pcase-let* ((`(,mine . ,state) (romacs-agent-mail-safety-tests--saved-mail)) (before (funcall state)) (next nil)
                     (message-send-mail-function #'ignore)
                     (message-sent-hook (list (if (eq how 'kills) (romacs-agent-mail-safety-tests--killer mine)
                                                (lambda () (set-buffer mine) (error "Mine")))
                                              (lambda () (push (current-buffer) next)))))
          (with-temp-buffer
            (insert "From: b@example.org\nTo: me@example.org\nSubject: Plans\n\nText.\n")
            (should (equal (if (eq how 'kills) "Selecting deleted buffer" "Mine")
                           (cadr (should-error (message-resend "a@example.org"))))))
          (should-not next)
          (should (buffer-live-p mine))
          (should (equal before (funcall state)))
          (should-not (get-buffer " *message resend*")))))))

(ert-deftest romacs-agent-mail-safety-a-mail-that-says-no-sender-is-not-sent ()
  "Where `message-header-hook' takes or spoils its From, no other account sends it."
  (dolist (from '(nil "Home" "<>" "other@example.org"))
    (dolist (how '(live dry hand))
      (ert-info ((format "%S, %s" from how) :prefix "From: ")
        (romacs-agent-mail-safety-tests--with
          (let* ((romacs-mail-accounts (append romacs-mail-accounts '(("Home" :address "home@example.org" :smtp "smtp.example.org:587"))))
                 (message-header-hook (list (lambda () (romacs-agent-mail-safety-tests--put "From" from))))
                 (answer (if (eq how 'hand)
                             (progn (romacs-mail-compose "a@example.org" "Plans" '(("From" . "home@example.org")))
                                    (condition-case failure (message-send) (user-error (list 'error (cadr failure)))))
                           (romacs-agent-mail-safety-tests--call "mail_send" "from" "Home" "to" "a@example.org" "body" "Text."
                                                                 "dry_run" (if (eq how 'dry) t :false)))))
            (should (eq 'error (car-safe answer)))
            (should (string-match-p "From address\\|Sender" (cadr answer)))
            (when (eq how 'hand) (should-not message-sent-message-via))
            (should-not romacs-agent-mail-safety-tests--asked)
            (should-not (directory-files-recursively dir "\\.eml\\'"))))))))

(ert-deftest romacs-agent-mail-safety-a-hook-does-not-change-how-a-mail-goes ()
  "Where `message-header-hook' resets the draft's variables, or says how to send
it, it goes by the outbox all the same, once and whole."
  (dolist (hook '(fundamental-mode kill-all-local-variables send split))
    (dolist (how '(live dry hand))
      (ert-info ((format "%s, %s" hook how) :prefix "The hook, sent: ")
        (romacs-agent-mail-safety-tests--with
          (cl-letf* ((others 0) (other (lambda () (cl-incf others)))
                     ((symbol-function 'message-y-or-n-p) #'always)
                     ;; SMELL(test-stub): the toast it shows needs a frame, and batch has none.
                     ((symbol-function 'romacs-mail--notify) #'ignore)
                     (message-send-mail-function (if (eq how 'hand) other #'romacs-mail-send-it))
                     (message-header-hook (list (pcase hook
                                                  ('send (lambda () (setq-local message-send-mail-real-function other)))
                                                  ('split (lambda () (setq-local message-send-mail-partially-limit 1)))
                                                  (_ hook)))))
            (if (eq how 'hand)
                (with-current-buffer (save-window-excursion (romacs-mail-compose "a@example.org" "Plans") (current-buffer))
                  (setq-local message-romacs-mail-replied-id "b@example.org")
                  (should (message-send)))
              (let ((answer (romacs-agent-mail-safety-tests--call "mail_send" "to" "a@example.org" "subject" "Plans" "body" "Text."
                                                                  "dry_run" (if (eq how 'dry) t :false))))
                (if (eq how 'dry) (should (equal "dry_run" (gethash "status" answer)))
                  (should-not (eq 'error (car-safe answer))))))
            (should (= 0 others))
            (should (equal (if (eq how 'dry) nil '("send")) (mapcar #'car romacs-agent-mail-safety-tests--asked)))
            (unless (eq how 'dry)
              (let ((sent (nth 1 (car romacs-agent-mail-safety-tests--asked))))
                (should (equal "me@example.org" (gethash "from" sent)))
                (with-temp-buffer
                  (insert-file-contents (gethash "path" sent))
                  (should (equal "Plans" (mail-fetch-field "subject")))
                  (should-not (string-search "message/partial" (buffer-string))))))
            (when (eq how 'hand)
              ;; What it answers is known still, and is tagged.
              (romacs-agent-mail-safety-tests--reply "send" (romacs-mcp--object))
              (should (equal '("tag") (mapcar #'car romacs-agent-mail-safety-tests--asked))))))))))

(ert-deftest romacs-agent-mail-safety-an-empty-sender-is-none ()
  "Also where no account is there to check it against."
  (dolist (how '(live dry hand))
    (ert-info ((symbol-name how) :prefix "Sent: ")
      (romacs-agent-mail-safety-tests--with
        (let* ((romacs-mail-accounts nil) (user-mail-address "me@example.org")
               (message-header-hook (list (lambda () (romacs-agent-mail-safety-tests--put "From" "<>"))))
               (answer (if (eq how 'hand)
                           (progn (romacs-mail-compose "a@example.org" "Plans")
                                  (condition-case failure (message-send) (error (list 'error (cadr failure)))))
                         (romacs-agent-mail-safety-tests--call "mail_send" "to" "a@example.org" "body" "Text."
                                                               "dry_run" (if (eq how 'dry) t :false)))))
          (should (eq 'error (car-safe answer)))
          (should (string-search "From address" (cadr answer)))
          (should-not romacs-agent-mail-safety-tests--asked))))))

(ert-deftest romacs-agent-mail-safety-a-draft-is-not-encoded-in-its-own-buffer ()
  "Even where `message-header-hook' kills what Message encodes mail in."
  (dolist (how '(tool hand))
    (ert-info ((symbol-name how) :prefix "Sent by: ")
      (romacs-agent-mail-safety-tests--with
        (let* ((sent nil) (draft nil)
               (message-header-hook (list (lambda ()
                                            (setq draft (current-buffer))
                                            (dolist (buffer (buffer-list))
                                              (when (string-prefix-p " message temp" (buffer-name buffer)) (kill-buffer buffer)))))))
          (romacs-mail-compose "a@example.org" "Plans")
          (message-goto-body)
          (insert "Καλημέρα.\n")
          (if (eq how 'tool)
              (progn (romacs-agent-mail-safety-tests--call "mail_send" "draft" (buffer-name))
                     (should (equal '("send") (mapcar #'car romacs-agent-mail-safety-tests--asked)))
                     (with-temp-buffer
                       (insert-file-contents (gethash "path" (nth 1 (car romacs-agent-mail-safety-tests--asked))))
                       (push (buffer-string) sent)))
            (setq-local message-send-mail-function (lambda () (should-not (eq draft (current-buffer))) (push (buffer-string) sent)))
            (should (message-send)))
          (should (length= sent 1))
          (should (string-match-p "^Content-Type: text/plain; charset=utf-8" (car sent)))
          (should enable-multibyte-characters)
          (should (string-search "Καλημέρα." (buffer-string)))
          (should-not (string-search "MIME-Version" (buffer-string))))))))

(ert-deftest romacs-agent-mail-safety-a-mail-is-encrypted-to-whom-it-goes ()
  "The keys are of the sender and recipients that `message-header-hook' leaves.
A Bcc that would show is asked about, once, whether the hook adds it or has
the mail encrypted that had it, and by hand as by a tool."
  (dolist (how '(tool hand))
    (pcase-dolist (`(,bcc ,encrypts) '((nil draft) (nil hook) (draft draft) (draft hook) (hook draft) (hook hook)))
      (ert-info ((format "%s, Bcc of the %s, encrypted by the %s" how bcc encrypts) :prefix "Sent by: ")
        (romacs-agent-mail-safety-tests--with
          (let* ((keyed nil) (asked nil) (sent nil) (secure (lambda () (mml-secure-message-encrypt-pgpmime 'dontsign)))
                 (romacs-mail-accounts (cons '("Home" :address "home@example.org" :smtp "smtp.example.org:587") romacs-mail-accounts))
                 (mml-encrypt-alist `(("pgpmime" ,(lambda (&rest _)
                                                    (push (list (message-options-get 'message-sender) (message-options-get 'message-recipients)) keyed)
                                                    (goto-char (point-min)) (insert "Content-Type: text/x-keyed\n\n"))
                                       list)))
                 (message-header-hook (list (lambda ()
                                              (romacs-agent-mail-safety-tests--put "From" "home@example.org")
                                              (romacs-agent-mail-safety-tests--put "To" "c@example.org")
                                              (when (eq bcc 'hook) (romacs-agent-mail-safety-tests--put "Bcc" "d@example.org"))
                                              (when (eq encrypts 'hook) (save-restriction (widen) (funcall secure)))))))
            (if (eq how 'tool)
                (let ((answer (romacs-agent-mail-safety-tests--call
                               "mail_send" "to" "a@example.org" "bcc" (if (eq bcc 'draft) "d@example.org" :null)
                               "body" "Text." "encrypt" (if (eq encrypts 'draft) t :false))))
                  (when (eq 'error (car-safe answer)) (setq asked (cdr answer)))
                  (setq sent romacs-agent-mail-safety-tests--asked))
              (romacs-mail-compose "a@example.org" "Plans" (and (eq bcc 'draft) '(("Bcc" . "d@example.org"))))
              (when (eq encrypts 'draft) (funcall secure))
              (setq-local message-send-mail-function (lambda () (push (buffer-string) sent)))
              (cl-letf (((symbol-function 'yes-or-no-p) (lambda (prompt) (push prompt asked) t)))
                (message-send)))
            (should (length= asked (if bcc 1 0)))
            (when bcc (should (string-search "Bcc" (car asked))))
            (if (and bcc (eq how 'tool)) (progn (should-not sent) (should-not keyed))
              (should (length= sent 1))
              (should (equal `(("home@example.org" ,(if bcc "c@example.org, d@example.org" "c@example.org"))) keyed)))))))))

(ert-deftest romacs-agent-mail-safety-a-bcc-is-asked-about-before-another-way-sends ()
  "A way to send of the user's gets no encrypted mail whose Bcc would show, unless told to."
  (dolist (yes '(nil t))
    (ert-info ((format "%s" yes) :prefix "Send it: ")
      (romacs-agent-mail-safety-tests--with
        (let* ((asked nil) (sent nil) (message-send-method-alist `((other always ,(lambda (_) (push (buffer-string) sent) t)))))
          (romacs-mail-compose "a@example.org" "Plans" '(("Bcc" . "d@example.org")))
          (mml-secure-message-encrypt-pgpmime 'dontsign)
          (cl-letf (((symbol-function 'yes-or-no-p) (lambda (prompt) (push prompt asked) yes)))
            (if yes (should (message-send)) (should-error (message-send))))
          (should (length= asked 1))
          (should (string-search "Bcc" (car asked)))
          (should (length= sent (if yes 1 0))))))))

(ert-deftest romacs-agent-mail-safety-a-bcc-is-asked-about-once-for-each-way-that-sends ()
  "Not for one that does not take the mail, and each is asked once if it does."
  (dolist (takes '(nil t))
    (ert-info ((format "%s" takes) :prefix "The other takes it: ")
      (romacs-agent-mail-safety-tests--with
        (let* ((asked 0) (wondered 0) (others 0) (sent 0)
               (message-send-method-alist `((other ,(lambda () (cl-incf wondered) takes) ,(lambda (_) (cl-incf others)))
                                            ,@message-send-method-alist)))
          (romacs-mail-compose "a@example.org" "Plans" '(("Bcc" . "d@example.org")))
          (mml-secure-message-encrypt-pgpmime 'dontsign)
          (setq-local message-send-mail-function (lambda () (cl-incf sent)))
          (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_) (cl-incf asked) t))
                    (mml-encrypt-alist `(("pgpmime" ,(lambda (&rest _) (goto-char (point-min)) (insert "Content-Type: text/x-keyed\n\n")) list))))
            (should (message-send)))
          (should (equal (if takes '(1 1 1 2) '(1 0 1 1)) (list wondered others sent asked))))))))

(ert-deftest romacs-agent-mail-safety-a-citation-stays-in-its-draft ()
  "What cites an original writes in the draft alone, wherever the user's
functions for it go."
  (dolist (how '(hook line))
    (ert-info ((symbol-name how) :prefix "Cites: ")
      (romacs-agent-mail-safety-tests--with
        (let* ((mine (romacs-agent-mail-safety-tests--mine)) (before (romacs-agent-mail-safety-tests--state mine))
               (draft (progn (romacs-mail-compose "a@example.org" "Plans") (current-buffer))))
          (message-goto-body)
          (delete-region (point) (point-max))
          (let ((start (point)))
            (insert "From: a@example.org\nX-No-Archive: yes\n\nThe plan.\n")
            (push-mark (point) t)
            (goto-char start))
          (pcase-let ((`(,one ,two) (romacs-agent-mail-safety-tests--strays mine)))
            (let ((mail-citation-hook (and (eq how 'hook) (list one two)))
                  (message-cite-articles-with-x-no-archive nil)
                  (message-citation-line-function (lambda () (insert "They wrote:\n") (funcall one) (set-buffer draft) (funcall two))))
              (message-cite-original)))
          (should (eq draft (current-buffer)))
          (romacs-agent-mail-safety-tests--both-in draft)
          (should (equal before (romacs-agent-mail-safety-tests--state mine)))
          (when (eq how 'line)
            (should (string-search "[Quoted text removed" (buffer-string)))
            (should-not (string-search "The plan." (buffer-string)))))))))

(ert-deftest romacs-agent-mail-safety-a-view-of-a-call-given-up-is-not-shown ()
  "A hook that runs as a view opens can outlast the call: then nothing of it is left."
  (pcase-dolist (`(,tool ,hook ,method ,result)
                 `((("mail_search" "query" "plans" "show" t "hits" :false) romacs-mail-search-mode-hook
                    "search" ,(romacs-mcp--object "from" "(SELECT 1 AS id, 1 AS newest, 's' AS subject, 'a' AS authors, 1 AS total, 0 AS unread, \
'' AS tags, 0 AS attach, 'a@example.org' AS mail, '[\"a@example.org\"]' AS mails)"
                                                  "mail" "mail" "mails" "mails" "total" 1 "terms" []))
                   (("mail_read" "thread" "a@example.org" "show" t) romacs-mail-show-mode-hook)
                   (("mail_draft" "mode" "reply" "message" "a@example.org") message-setup-hook
                    "show" ,(romacs-mcp--object "messages" (vector (romacs-mcp--object "mail" "a@example.org" "path" "mail" "body" "Text."
                                                                                       "tags" [] "attachments" []))))))
    ;; Opened as its call starts, one is over only when that took too long.
    (dolist (end (list 'wanted (if method 'withdrawn 'late)))
      (ert-info ((format "%s %s" (car tool) end) :prefix "Call: ")
        (romacs-agent-mail-safety-tests--with
          (let ((shown nil) (call nil) (buffers (buffer-list)) (romacs-agent-mail--rpc-timeout (if (eq end 'late) 0 30)))
            (setq romacs-mail--conn (romacs-mail--conn-make :index-path dir :db (sqlite-open)))
            (when-let* ((mails (and method (gethash "messages" result))))
              (puthash "path" (expand-file-name "mail" dir) (aref mails 0))
              (write-region "From: a@example.org\nTo: me@example.org\nSubject: Plans\n\nText.\n" nil (expand-file-name "mail" dir) nil 'silent))
            (cl-letf (((symbol-function 'romacs-display-buffer-beside) (lambda (buffer &rest _) (push buffer shown))))
              (cl-progv (list hook)
                  (list (list (lambda ()
                                (romacs-agent-mail-safety-tests--note)
                                (when (eq end 'withdrawn) (funcall (nth 4 call))))))
                (setq call (apply #'romacs-agent-mail-safety-tests--call tool))
                (when method (romacs-agent-mail-safety-tests--reply method result))))
            (sqlite-close (romacs-mail--conn-db romacs-mail--conn))
            (should romacs-agent-mail-safety-tests--made)
            (should (= (if (eq end 'wanted) 1 0) (length shown)))
            (should (cl-every #'buffer-live-p shown))
            (should (eq (eq end 'wanted) (and (cl-some #'buffer-live-p romacs-agent-mail-safety-tests--made) t)))
            (unless (eq end 'wanted)
              (should-not (cl-set-difference (cl-remove-if (lambda (buffer) (string-prefix-p " " (buffer-name buffer))) (buffer-list))
                                             buffers)))))))))

(ert-deftest romacs-agent-mail-safety-an-account-has-the-folders-of-the-answer ()
  "Folders that mail changed under while they were read are read again, a few
times at most and only while the call waits."
  (dolist (tool '(("mail_search") ("mail_tag" "action" "flag" "dry_run" t)))
    (dolist (how '(changed-once always withdrawn none failed told))
      (ert-info ((format "%s %s" (car tool) how) :prefix "Call: ")
        (romacs-agent-mail-safety-tests--with
          (let* ((call (apply #'romacs-agent-mail-safety-tests--call (car tool) "account" "Work" (cdr tool)))
                 (changed (lambda () (romacs-mail--handle-event "changed" (romacs-mcp--object))))
                 (read-as (lambda (&rest folders)
                            (romacs-agent-mail-safety-tests--reply "tags" (romacs-mcp--object "tags" [] "folders" (vconcat folders)))))
                 (query (lambda () (pcase-let ((`(,method ,params) (pop romacs-agent-mail-safety-tests--asked)))
                                     (should (equal "search" method))
                                     (or (gethash "query" params) (gethash "change" params))))))
            (pcase how
              ('changed-once
               (funcall changed)
               (funcall read-as "Work/Inbox")
               (funcall read-as "Work/Inbox" "Work/New")
               (should (string-search "folder:Work/New" (funcall query)))
               ;; The session has them too.
               (should (equal '("Work/Inbox" "Work/New") (romacs-mail-known-folders))))
              ('always
               (let ((readings 0))
                 (while (and romacs-agent-mail-safety-tests--asked (< readings 9))
                   (cl-incf readings)
                   (funcall changed)
                   (funcall read-as "Work/Inbox"))
                 (should (< 1 readings 9))
                 (should (string-search "try again" (cadr (should-error (funcall (nth 1 call)) :type 'user-error))))))
              ('withdrawn
               (funcall changed)
               (funcall (nth 4 call))
               (funcall read-as "Work/Inbox"))
              ('none
               (funcall read-as)
               (should (string-search "No indexed folders" (cadr (should-error (funcall (nth 1 call)) :type 'user-error)))))
              ('told
               ;; A function of the user's that is told of them, and fails, holds up no call.
               (let ((romacs-mail-tags-functions (list (lambda () (error "Mine")))))
                 (ignore-errors (funcall read-as "Work/Inbox")))
               (should (string-search "folder:Work/Inbox" (funcall query))))
              ('failed
               (funcall (nth 2 (pop romacs-agent-mail-safety-tests--asked)) nil (romacs-mail--error "closed" "Closed"))
               (should (string-search "Closed" (cadr (should-error (funcall (nth 1 call)) :type 'user-error))))))
            (should-not romacs-agent-mail-safety-tests--asked)))))))

(ert-deftest romacs-agent-mail-safety-the-folders-are-those-of-the-daemon-there-is ()
  "Mail can come to a new folder while the daemon is gone, and nothing tells of
it: what was read from it before is not known any more."
  (dolist (tool '(("mail_search" "account" "Work") ("mail_tag" "account" "Work" "action" "flag" "dry_run" t) ("mail_status")))
    (ert-info ((car tool) :prefix "Tool: ")
      (let ((pipes nil))
        (unwind-protect
            (romacs-agent-mail-safety-tests--with
              (let* ((connect (lambda ()
                                (push (make-pipe-process :name "mail-daemon" :buffer nil :noquery t :sentinel #'ignore) pipes)
                                (setq romacs-mail--conn (romacs-mail--conn-make :rpc (romacs-agent-rpc-make (car pipes)) :ready t))))
                     (read-as (lambda (&rest folders)
                                (romacs-agent-mail-safety-tests--reply
                                 "tags" (romacs-mcp--object "tags" (vector (romacs-mcp--object "tag" "work" "threads" (length folders)))
                                                            "folders" (vconcat folders)))))
                     (romacs-mail--tags-conn nil))
                (funcall connect)
                (romacs-mail-known-tags)
                (funcall read-as "Work/Inbox")
                (should (equal '(("work") ("Work/Inbox")) (list (romacs-mail-known-tags) (romacs-mail-known-folders))))
                (should-not romacs-agent-mail-safety-tests--asked)
                (delete-process (car pipes))
                (should-not (romacs-mail-folders-current-p))
                (should-not (romacs-mail-known-folders))
                (funcall connect)
                (should-not (romacs-mail-known-folders))
                (let ((call (apply #'romacs-agent-mail-safety-tests--call tool)))
                  (funcall read-as "Work/Inbox" "Work/New")
                  (should (equal '("Work/Inbox" "Work/New") (romacs-mail-known-folders)))
                  (pcase-let ((`(,method ,params ,reply) (pop romacs-agent-mail-safety-tests--asked)))
                    (if (equal method "search")
                        (should (string-search "folder:Work/New" (or (gethash "query" params) (gethash "change" params))))
                      (should (equal "status" method))
                      (funcall reply (romacs-mcp--object) nil)
                      (let ((status (car (funcall (nth 1 call)))))
                        (should (equal ["Work/Inbox" "Work/New"] (gethash "folders" status)))
                        (should (equal "[{\"tag\":\"work\",\"threads\":2}]" (json-serialize (gethash "tags" status))))))))
                (should-not romacs-agent-mail-safety-tests--asked)
                ;; Others that look for the tags find them read, until the next daemon.
                (romacs-mail-known-tags)
                (should-not romacs-agent-mail-safety-tests--asked)
                (funcall connect)
                (romacs-mail-known-tags)
                (romacs-mail-known-tags)
                (should (equal '("tags") (mapcar #'car romacs-agent-mail-safety-tests--asked)))))
          (mapc #'delete-process pipes))))))

(ert-deftest romacs-agent-mail-safety-a-body-is-as-long-as-was-asked ()
  "None of it is also a length, and one below that is refused."
  (romacs-agent-mail-safety-tests--with
    (let ((read (lambda (body most)
                  (let ((call (romacs-agent-mail-safety-tests--call "mail_read" "message" "a@example.org" "max_body_chars" most)))
                    (romacs-agent-mail-safety-tests--reply
                     "show" (romacs-mcp--object "messages" (vector (romacs-mcp--object "mail" "a@example.org" "body" body))))
                    (let ((message (aref (gethash "messages" (car (funcall (nth 1 call)))) 0)))
                      (mapcar (lambda (key) (gethash key message)) '("body" "body_length" "body_truncated")))))))
      (should (equal '("" 5 t) (funcall read "Hello" 0)))
      (should (equal '("" 0 :false) (funcall read "" 0)))
      (should (equal '("H" 5 t) (funcall read "Hello" 1)))
      (should (equal '("Hello" 5 :false) (funcall read "Hello" 5)))
      (should (string-search "max_body_chars" (cadr (romacs-agent-mail-safety-tests--call "mail_read" "message" "a@example.org" "max_body_chars" -1))))
      (should-not romacs-agent-mail-safety-tests--asked))))

(defun romacs-agent-mail-safety-tests--put (header value)
  "Have HEADER be VALUE, or gone when nil, as `message-header-hook' finds it."
  (message-remove-header header)
  (when value
    (goto-char (point-max))
    (insert header ": " value "\n")))

(ert-deftest romacs-agent-mail-safety-a-dry-run-says-who-would-get-the-mail ()
  "The recipients, and those not allowed, are those of the mail as it goes out."
  (romacs-agent-mail-safety-tests--with
    (let ((process-environment (cons "ROMACS_MAIL_ALLOW_RCPT=a@example.org" process-environment))
          (message-header-hook (list (lambda ()
                                       (romacs-agent-mail-safety-tests--put "Cc" "Ελένη <c@example.org>")
                                       (romacs-agent-mail-safety-tests--put "Subject" "Σχέδια")
                                       (romacs-agent-mail-safety-tests--put "Bcc" nil)))))
      (let ((answer (romacs-agent-mail-safety-tests--call "mail_send" "to" "a@example.org" "bcc" "d@example.org"
                                                          "subject" "Plans" "body" "As agreed." "dry_run" t)))
        (should (equal '("dry_run" "a@example.org" "Ελένη <c@example.org>" :null "Σχέδια" "As agreed.")
                       (mapcar (lambda (key) (let ((value (gethash key answer))) (if (stringp value) (string-trim value) value)))
                               '("status" "to" "cc" "bcc" "subject" "body"))))
        (should (equal '(:false ["c@example.org"])
                       (mapcar (lambda (key) (gethash key (gethash "recipient_policy" answer))) '("allowed" "refused"))))))))

(ert-deftest romacs-agent-mail-safety-a-sender-changed-last-must-be-one-that-sends ()
  "The account is that of the mail as it goes out."
  (romacs-agent-mail-safety-tests--with
    (let* ((from "me@example.org") (message-header-hook (list (lambda () (romacs-agent-mail-safety-tests--put "From" from))))
           (romacs-mail-accounts (cons '("Home" :address "home@example.org" :smtp "smtp.example.org:587") romacs-mail-accounts))
           (send (lambda (&rest more) (apply #'romacs-agent-mail-safety-tests--call "mail_send" "to" "a@example.org" "body" "Text." more))))
      (funcall send)
      (should (equal from (gethash "from" (nth 1 (pop romacs-agent-mail-safety-tests--asked)))))
      (setq from "other@example.org")
      (should (string-search "other@example.org" (cadr (funcall send "dry_run" t)))))))

(ert-deftest romacs-agent-mail-safety-a-mail-that-is-not-encoded-leaves-no-buffer ()
  "Whatever ends the encoding of a mail, what it was encoded in goes."
  (dolist (how '(error quit encoding))
    (ert-info ((symbol-name how) :prefix "Ends by: ")
      (romacs-agent-mail-safety-tests--with
        (let* ((buffers (buffer-list)) (fail (lambda (&rest _) (signal (if (eq how 'quit) 'quit 'error) '("Mine"))))
               (message-header-hook (and (not (eq how 'encoding)) (list fail)))
               ;; What signs it runs as it is encoded.
               (mml-sign-alist `(("pgpmime" ,fail list))))
          (should (string-search (if (eq how 'quit) "Quit" "Mine")
                                 (cadr (romacs-agent-mail-safety-tests--call "mail_send" "to" "a@example.org" "body" "Text." "dry_run" t
                                                                             "sign" (if (eq how 'encoding) t :false)))))
          (should-not (cl-remove-if-not (lambda (buffer) (string-prefix-p " message temp" (buffer-name buffer)))
                                        (cl-set-difference (buffer-list) buffers)))
          (should-not (directory-files-recursively dir "\\.eml\\'")))))))

(ert-deftest romacs-agent-mail-safety-a-mail-marks-no-other-buffer ()
  "Where a hook resets the draft's variables, its mark and its text stay its own."
  (dolist (hook '(message-header-hook message-send-hook))
    (dolist (reset '(fundamental-mode kill-all-local-variables))
      (dolist (how '(live dry hand))
        (ert-info ((format "%s in %s, %s" reset hook how) :prefix "Reset by: ")
          (romacs-agent-mail-safety-tests--with
            (cl-progv (list hook) (list (list reset))
              (if (eq how 'hand)
                  (let ((message-send-mail-function #'ignore)) (message-mail "a@example.org" "Plans") (should (message-send)))
                (should-not (eq 'error (car-safe (romacs-agent-mail-safety-tests--call
                                                  "mail_send" "to" "a@example.org" "body" "Text." "dry_run" (if (eq how 'dry) t :false)))))))
            (should-not (default-value 'message-sent-message-via))
            (should-not (default-value 'message-encoded-mail-cache))))))))

(provide 'romacs-agent-mail-safety-tests)
;;; romacs-agent-mail-safety-tests.el ends here
