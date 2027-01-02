;;; romacs-pass-tests.el --- The password manager on a throwaway store  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Each test makes a GnuPG home with a throwaway key that has no
;; passphrase, and a password store encrypted to it, both in a temporary
;; directory (`romacs-pass-tests--with-store'); nothing reads the user's
;; own store or keys.  gpg and pass are run for real.

(require 'ert)
(require 'romacs-auth-source-pass)
(require 'romacs-pass-menu)

(defun romacs-pass-tests--run (program &rest arguments)
  "Run PROGRAM with ARGUMENTS, and fail unless it succeeds."
  (with-temp-buffer
    (let ((status (apply #'call-process program nil t nil arguments)))
      (unless (eql status 0)
        (error "%s %S failed (%s): %s" program arguments status (buffer-string))))))

(defun romacs-pass-tests--insert (entry text)
  "Store TEXT as ENTRY with pass itself."
  (with-temp-buffer
    (insert text)
    (let ((status (call-process-region (point-min) (point-max) "pass" nil t nil
                                       "insert" "--multiline" "--force" entry)))
      (unless (eql status 0) (error "pass insert %s failed: %s" entry (buffer-string))))))

(defun romacs-pass-tests--call (entries body)
  "Call BODY with a throwaway key and a store holding ENTRIES, (NAME . TEXT)s."
  (unless (and (executable-find "gpg") (executable-find "gpgconf") (executable-find "pass"))
    (ert-skip "needs gpg, gpgconf and pass"))
  (let* ((root (make-temp-file "romacs-pass-" t))
         (gnupg (expand-file-name "gnupg" root))
         (store (expand-file-name "store" root))
         (process-environment (append (list (concat "GNUPGHOME=" gnupg)
                                            (concat "PASSWORD_STORE_DIR=" store))
                                      process-environment))
         (auth-source-pass-filename store)
         (auth-sources '(password-store))
         (auth-source-do-cache nil))
    (make-directory gnupg)
    (set-file-modes gnupg #o700)
    (unwind-protect
        (progn
          (romacs-pass-tests--run "gpg" "--batch" "--pinentry-mode" "loopback" "--passphrase" ""
                                  "--quick-generate-key" "Romacs Pass Test <pass-test@example.invalid>"
                                  "default" "default" "never")
          (romacs-pass-tests--run "pass" "init" "pass-test@example.invalid")
          (dolist (entry entries) (romacs-pass-tests--insert (car entry) (cdr entry)))
          (funcall body))
      (call-process "gpgconf" nil nil nil "--kill" "gpg-agent")
      (delete-directory root t))))

(defmacro romacs-pass-tests--with-store (entries &rest body)
  "Run BODY with a throwaway key and a store holding ENTRIES, (NAME . TEXT)s."
  (declare (indent 1))
  `(romacs-pass-tests--call ,entries (lambda () ,@body)))

(defun romacs-pass-tests--wait (predicate)
  "Run processes and timers until PREDICATE holds, for up to 30 seconds."
  (let ((deadline (+ (float-time) 30)))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output nil 0.05)))
  (should (funcall predicate)))

(defun romacs-pass-tests--wiped-p (string)
  "Whether STRING was wiped by `clear-string'."
  (string-match-p "\\`\0*\\'" string))

(defconst romacs-pass-tests--entries
  '(("email/work" . "hunter2\nuser: me@example.org\nurl: https://mail.example.org\n")
    ("xmpp/chat.example.org/thanos" . "jabber-secret\n")
    ("smtp/127.0.0.1/me@example.org" . "smtp-secret\n")
    ("web/otp" . "web-secret\notpauth://totp/Example:me?secret=JBSWY3DPEHPK3PXP&issuer=Example\n"))
  "A store's entries, as (NAME . TEXT).")

;;;; Authenticator

(require 'romacs-authenticator)
(require 'romacs-test-selection)

(defconst romacs-pass-tests--uri "otpauth://totp/demo?secret=JBSWY3DPEHPK3PXP")

(ert-deftest romacs-authenticator-pick-and-copy ()
  (let ((origin (current-buffer)) (window (selected-window))
        (view (get-buffer "*Authenticator*")) selected)
    (cl-letf (((symbol-function 'romacs-pass-entries)
               (lambda () '("mail" "otp/ChatGPT" "otp/GitHub" "web/otp/Other")))
              ((symbol-function 'completing-read)
               (lambda (_prompt candidates _predicate required &rest _)
                 (should required)
                 (should (equal candidates '("ChatGPT" "GitHub")))
                 "GitHub"))
              ((symbol-function 'romacs-pass-with-entry)
               (lambda (entry _done) (push entry selected))))
      (call-interactively #'romacs-otp)
      (should (equal selected '("otp/GitHub")))
      (should (eq origin (current-buffer)))
      (should (eq window (selected-window)))
      (should (eq view (get-buffer "*Authenticator*")))
      (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "")))
        (should-error (romacs-otp) :type 'user-error))
      (cl-letf (((symbol-function 'romacs-pass-entries) (lambda () '("mail"))))
        (should-error (romacs-otp) :type 'user-error))
      (should (equal selected '("otp/GitHub"))))))

(ert-deftest romacs-authenticator-rollover ()
  (dolist (sample '((59 "996554" . 1) (60 "602287" . 30)
                    (89 "602287" . 1) (90 "143627" . 30)))
    (should (equal (romacs-pass--otp romacs-pass-tests--uri (car sample)) (cdr sample))))
  (should (equal (romacs-pass--otp
                  "otpauth://totp/rfc?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&digits=8"
                  1111111109)
                 '("07081804" . 1))))

(ert-deftest romacs-authenticator-copy-after-unlock ()
  (let* ((time 59.9) callback delay
         (kill-ring nil) (kill-ring-yank-pointer nil)
         (romacs-pass--copies nil) (interprogram-cut-function nil))
    (cl-letf (((symbol-function 'romacs-pass-with-entry)
               (lambda (_entry done) (setq callback done)))
              ((symbol-function 'float-time) (lambda (&rest _) time))
              ((symbol-function 'run-at-time)
               (lambda (seconds _repeat fn &rest _)
                 (when (eq fn 'romacs-pass--forget) (setq delay seconds)))))
      (romacs-pass-otp "otp/slow")
      (let ((slow callback))
        (romacs-pass-otp "otp/demo")
        (setq time 60.25)
        (funcall callback romacs-pass-tests--uri)
        (funcall slow "otpauth://totp/slow?secret=JBSWY3DP")
        (should (= (length kill-ring) 1)))
      (should (equal (car kill-ring) "602287"))
      (should (= delay 29.75))
      (setq time 89.875)
      (funcall callback romacs-pass-tests--uri)
      (should (= delay 0.125))
      (romacs-pass--forget-all))))

(ert-deftest romacs-authenticator-fitted-draw-keeps-or-drops-the-selection ()
  "A split window has the list drawn again, which moves point off the heading."
  (cl-letf (((symbol-function 'romacs-pass-entries) (lambda () '("otp/Alpha" "otp/Beta"))))
    (pcase-dolist (`(,text . ,copied) '(("Accounts") ("Beta" . "Beta")))
      (save-window-excursion
        (delete-other-windows)
        (unwind-protect
            (let (columns)
              (romacs-authenticator)
              (setq columns romacs-list-drawn-width)
              (romacs-test-select text)
              (split-window-right)
              (romacs-list-fit)
              (should (< romacs-list-drawn-width columns))
              (should (eq (region-active-p) (and copied t)))
              (should (equal (romacs-test-copied) copied)))
          (kill-buffer "*Authenticator*"))))))

(ert-deftest romacs-authenticator-private-view ()
  (let (pending (now 59))
    (cl-letf (((symbol-function 'romacs-pass-entries)
               (lambda () '("private/mail" "otp/A" "otp/B")))
              ((symbol-function 'romacs-pass-with-entry) (lambda (_entry done &rest _) (push done pending)))
              ((symbol-function 'float-time) (lambda (&rest _) now)))
      (save-window-excursion
        (unwind-protect
            (progn
              (romacs-authenticator)
              (should-not pending)
              (should-not (string-match-p "mail" (buffer-string)))
              (should-error (insert "oops") :type 'buffer-read-only)
              (should (eq (key-binding (kbd "RET")) #'romacs-authenticator-copy))
              (romacs-authenticator-reveal)
              (forward-line 1)
              (romacs-authenticator-reveal)
              (funcall (cadr pending) romacs-pass-tests--uri)
              (should-not romacs-authenticator--timer)
              (funcall (car pending) romacs-pass-tests--uri)
              (let ((shown (overlay-get romacs-authenticator--overlay 'display)))
                (should (string-match-p "996 554 +1s" shown))
                (should (get-text-property 0 'romacs-secret shown))
                (should-not (string-match-p "996 554" (buffer-string))))
              (setq now 60)
              (romacs-authenticator--tick (current-buffer) romacs-authenticator--request 59)
              (should (= 2 (length pending)))
              (should (string-match-p "602 287 +30s" (overlay-get romacs-authenticator--overlay 'display)))
              (let ((codes romacs-authenticator--codes))
                (setq now 90)
                (romacs-authenticator--tick (current-buffer) romacs-authenticator--request 59)
                (dolist (pair codes) (should (romacs-pass-tests--wiped-p (car pair)))))
              (revert-buffer nil t)
              (should (equal (romacs-authenticator--entry) "otp/B"))
              (should-not romacs-authenticator--timer)
              (should-not romacs-authenticator--overlay))
          (kill-buffer "*Authenticator*"))))))

(ert-deftest romacs-authenticator-retries-failed-reveals ()
  (let (pending)
    (save-window-excursion
      (unwind-protect
          (cl-letf (((symbol-function 'romacs-pass-entries) (lambda () '("otp/A" "otp/B")))
                    ;; SMELL(test-stub): deliver gpg answers out of order through the real entry callbacks.
                    ((symbol-function 'romacs-pass--gpg) (lambda (_entry done) (push done pending))))
            (romacs-authenticator)
            (romacs-authenticator-reveal)
            (romacs-list-next)
            (romacs-authenticator-reveal)
            (let ((overlay romacs-authenticator--overlay))
              (funcall (cadr pending) nil "cancelled")
              (should (eq overlay romacs-authenticator--overlay))
              (should (equal (car romacs-authenticator--request) "otp/B")))
            (funcall (car pending) nil "cancelled")
            (should-not (or romacs-authenticator--request romacs-authenticator--overlay))
            (call-interactively (key-binding (kbd "v")))
            (should (length= pending 3))
            (should-error (funcall (car pending) (copy-sequence "no URI") nil) :type 'user-error)
            (should-not (or romacs-authenticator--request romacs-authenticator--overlay)))
        (kill-buffer "*Authenticator*")))))

;; A passphrase prompt that takes a tile resizes the window under the code
;; it unlocks.
(ert-deftest romacs-authenticator-code-outlives-a-resize-alone ()
  (let ((names '("otp/A" "otp/B")) (now 59) pending)
    (cl-letf (((symbol-function 'romacs-pass-entries) (lambda () names))
              ((symbol-function 'romacs-pass-with-entry) (lambda (_entry done &rest _) (setq pending done)))
              ((symbol-function 'float-time) (lambda (&rest _) now)))
      (save-window-excursion
        (unwind-protect
            (cl-flet ((over () (buffer-substring-no-properties
                                (pos-bol) (overlay-start romacs-authenticator--overlay))))
              (romacs-authenticator)
              (romacs-list-next)
              (romacs-authenticator-reveal)
              (push "otp/0-first" names)
              (romacs-authenticator--redraw)
              (funcall pending romacs-pass-tests--uri)
              (let ((until (cdr romacs-authenticator--request)))
                (romacs-authenticator--redraw)
                (should (string-match-p "\\` +B +\\'" (over)))
                (should-not (string-search "996" (format "%S" (buffer-string))))
                (should (= until (cdr romacs-authenticator--request) (+ 59 60))))
              ;; Shown again, the list hides it.
              (let ((codes romacs-authenticator--codes))
                (romacs-list--shown-in (selected-window))
                (should-not romacs-authenticator--overlay)
                (dolist (pair codes) (should (romacs-pass-tests--wiped-p (car pair)))))
              (romacs-authenticator-reveal)
              (funcall pending romacs-pass-tests--uri)
              (should romacs-authenticator--codes)
              ;; Its account gone, it goes too, wiped.
              (let ((codes romacs-authenticator--codes))
                (setq names '("otp/A"))
                (romacs-authenticator--redraw)
                (should-not romacs-authenticator--overlay)
                (should-not romacs-authenticator--timer)
                (dolist (pair codes) (should (romacs-pass-tests--wiped-p (car pair))))))
          (kill-buffer "*Authenticator*"))))))

(defvar hl-line-overlay)
(ert-deftest romacs-authenticator-gone-account-leaves-another ()
  "With the last account gone, every window is on one that is left."
  (let ((names '("otp/A" "otp/B" "otp/C")))
    (cl-letf (((symbol-function 'romacs-pass-entries) (lambda () names)))
      (save-window-excursion
        (delete-other-windows)
        (unwind-protect
            (progn
              (romacs-authenticator)
              (let ((other (split-window)))
                (set-window-buffer other (current-buffer))
                (romacs-list-goto "otp/C")
                (set-window-point other (point))
                (setq names '("otp/A" "otp/B"))
                (revert-buffer)
                (should (equal (romacs-authenticator--entry) "otp/B"))
                (should (= (overlay-start hl-line-overlay) (pos-bol)))
                (goto-char (window-point other))
                (should (equal (romacs-authenticator--entry) "otp/B"))))
          (kill-buffer "*Authenticator*"))))))

(ert-deftest romacs-authenticator-dots-only-where-a-code-fits ()
  "A line has all its dots, with room for a code over them, or none."
  (let ((romacs-authenticator--name-width 30))
    (dolist (width (number-sequence 1 60))
      (let* ((line (romacs-authenticator--line '(:id "otp/A" :entry "otp/A") width))
             (dots (text-property-any 0 (length line) 'romacs-authenticator-dots t line)))
        (should (<= (string-width line) width))
        (should (eq (>= width 27) (and dots t)))
        (when dots
          (should (string-prefix-p "••• •••" (substring line dots)))
          (should (<= (+ dots 12) width)))))))

(ert-deftest romacs-authenticator-last-seconds-read-on-the-row ()
  "The last seconds have 4.5:1 on the row at point in a list opened
before anything loaded `hl-line', whose colour the row's is."
  (let ((out (with-temp-buffer
               (call-process
                (expand-file-name invocation-name invocation-directory) nil t nil "-Q" "--batch" "--eval"
                (prin1-to-string
                 '(progn
                    (require 'romacs-ui-faces)
                    (load-theme 'catppuccin-latte t)
                    (romacs-ui-faces-refresh)
                    (let ((early (featurep 'hl-line)))
                      (require 'romacs-authenticator)
                      (with-temp-buffer (romacs-authenticator-mode))
                      (princ (format "early:%s contrast:%.2f" early
                                     (romacs-color-contrast
                                      (romacs-color-hex (face-foreground 'romacs-authenticator-ending nil t))
                                      (romacs-color-hex (face-background 'romacs-list-row nil t)))))))))
               (buffer-string))))
    (ert-info (out)
      (should (string-match "early:nil contrast:\\([0-9.]+\\)" out))
      (should (>= (string-to-number (match-string 1 out)) 4.5)))))

(ert-deftest romacs-authenticator-enrollment ()
  (romacs-pass-tests--with-store nil
    (should-error (romacs-authenticator--save "../bad" romacs-pass-tests--uri))
    (should-error (romacs-authenticator--save "bad" "otpauth://hotp/x?secret=AAAA"))
    (should-error (romacs-authenticator--save "bad" "otpauth://totp/x?secret=!!!"))
    (should-error (romacs-authenticator--save "bad" (concat romacs-pass-tests--uri "\nextra")))
    (let ((input (copy-sequence romacs-pass-tests--uri)))
      (cl-letf (((symbol-function 'read-passwd) (lambda (&rest _) input)))
        (romacs-authenticator-add "Demo"))
      (should (romacs-pass-tests--wiped-p input)))
    (romacs-pass-tests--wait (lambda () (not (process-live-p romacs-authenticator--writing))))
    (should-error (romacs-authenticator--save "Demo" romacs-pass-tests--uri))
    (should (equal (romacs-pass-read "otp/Demo") (concat "TOTP\n" romacs-pass-tests--uri "\n")))
    (cl-letf (((symbol-function 'read-passwd) (lambda (&rest _) (copy-sequence "JBSWY3DPEHPK3PXP"))))
      (romacs-authenticator-add "Raw"))
    (romacs-pass-tests--wait (lambda () (not (process-live-p romacs-authenticator--writing))))
    (should (equal (romacs-pass--otp (romacs-pass-read "otp/Raw") 59) '("996554" . 1)))))


;;;; The store

(ert-deftest romacs-pass-lists-and-reads-the-store ()
  "The store's entries are its .gpg files by name, and each decrypts
through gpg to the text pass stored."
  (romacs-pass-tests--with-store romacs-pass-tests--entries
    (should (equal (romacs-pass-entries) (sort (mapcar #'car romacs-pass-tests--entries) #'string<)))
    (should (equal (romacs-pass-read "email/work") (cdr (assoc "email/work" romacs-pass-tests--entries))))
    (should (equal (romacs-pass--parse (romacs-pass-read "email/work"))
                   '((secret . "hunter2") ("user" . "me@example.org") ("url" . "https://mail.example.org"))))
    (should-error (romacs-pass-read "no/such") :type 'user-error)))

(ert-deftest romacs-pass-without-a-store-has-no-entries ()
  "A store directory that does not exist holds nothing, and auth-source
finds nothing in it, without an error."
  (let ((auth-source-pass-filename (expand-file-name "romacs-pass-absent" temporary-file-directory))
        (auth-sources '(password-store))
        (auth-source-do-cache nil))
    (should-not (romacs-pass-entries))
    (should-not (auth-source-search :host "example.org" :max 1))))

;;;; Copies

(ert-deftest romacs-pass-copy-leaves-after-its-time ()
  "A copied password is a secret in the kill ring, the clipboard and the
Edit menu's yank list, which all lose it after
`romacs-pass-clear-seconds', and it is wiped; the command returns nil,
so its caller never sees the secret."
  (romacs-pass-tests--with-store romacs-pass-tests--entries
    (let* ((romacs-pass-clear-seconds 0.5)
           (kill-ring (list "older"))
           (kill-ring-yank-pointer kill-ring)
           (yank-menu (list "Select Yank"))
           (clipboard nil)
           (interprogram-cut-function (lambda (text) (setq clipboard (copy-sequence text))))
           (interprogram-paste-function #'ignore))
      (cl-letf (((symbol-function 'gui-get-selection) (lambda (&rest _) clipboard)))
        (should-not (romacs-pass-copy "email/work"))
        (romacs-pass-tests--wait (lambda () (equal (car kill-ring) "hunter2")))
        (let ((copy (car kill-ring)))
          (should (get-text-property 0 'romacs-secret copy))
          (should (equal clipboard "hunter2"))
          (when (fboundp 'menu-bar-update-yank-menu)
            (should (seq-some (lambda (item) (eq (car-safe item) copy)) (cdr yank-menu))))
          (romacs-pass-tests--wait (lambda () (equal kill-ring '("older"))))
          (should (equal clipboard ""))
          (should (eq kill-ring-yank-pointer kill-ring))
          (should (romacs-pass-tests--wiped-p copy))
          (should-not (memq copy romacs-pass--copies))
          (should-not (cdr yank-menu)))))))

(ert-deftest romacs-pass-a-newer-copy-keeps-the-clipboard ()
  "The time of one copy leaves the clipboard to a newer copy of the same
password, and the exit clears it all."
  (let* ((romacs-pass-clear-seconds 600) (romacs-pass--copies nil)
         (kill-emacs-hook nil) (kill-ring nil) (kill-ring-yank-pointer nil) (yank-menu (list "Select Yank"))
         (clipboard nil)
         (interprogram-cut-function (lambda (text) (setq clipboard (copy-sequence text))))
         (interprogram-paste-function nil))
    (cl-letf (((symbol-function 'gui-get-selection) (lambda (&rest _) clipboard)))
      (unwind-protect
          (progn
            (romacs-pass--copy "hunter2" "first")
            (romacs-pass--copy "hunter2" "second")
            (romacs-pass--forget (cadr romacs-pass--copies))
            (should (equal clipboard "hunter2"))
            (should (equal kill-ring '("hunter2")))
            (romacs-pass--forget-all)
            (should (equal clipboard ""))
            (should-not kill-ring))
        (cancel-function-timers #'romacs-pass--forget)))))

(ert-deftest romacs-pass-autotype-refuses-a-focused-romacs ()
  "Typing waits for another window to have the focus: with a Romacs frame
focused, nothing is typed and the strings are wiped."
  (let ((romacs-pass-autotype-delay 0)
        (user (copy-sequence "me")) (secret (copy-sequence "hunter2")) (typed nil))
    (cl-letf (((symbol-function 'romacs-pass--focused-p) #'always)
              ((symbol-function 'romacs-pass--type) (lambda (&rest _) (setq typed t))))
      (romacs-pass--type-later user secret)
      (romacs-pass-tests--wait (lambda () (romacs-pass-tests--wiped-p secret))))
    (should-not typed)
    (should (romacs-pass-tests--wiped-p user))))

(ert-deftest romacs-pass-otp-copies-the-current-code ()
  "The one-time code is the entry's TOTP code now, six digits."
  (romacs-pass-tests--with-store romacs-pass-tests--entries
    (let ((romacs-pass-clear-seconds 60) (kill-ring nil) (kill-ring-yank-pointer nil)
          (text (cdr (assoc "web/otp" romacs-pass-tests--entries))))
      (romacs-pass-otp "web/otp")
      (romacs-pass-tests--wait (lambda () (car kill-ring)))
      (let ((now (floor (float-time))))
        (should (string-match-p "\\`[0-9]\\{6\\}\\'" (car kill-ring)))
        (should (member (car kill-ring) (list (car (romacs-pass--otp text now))
                                              (car (romacs-pass--otp text (- now 30)))))))
      (should-not (romacs-pass--otp "pw\nuser: me\n" 0))
      (should-error (romacs-pass--otp "pw\notpauth://hotp/x?secret=JBSWY3DP&counter=1\n" 0)))))

;;;; Writing

(ert-deftest romacs-pass-insert-and-generate-write-through-pass ()
  "An inserted password is stored as given; a generated one is copied and
stored, and a new password for an existing entry keeps its fields."
  (romacs-pass-tests--with-store romacs-pass-tests--entries
    (let ((romacs-pass-clear-seconds 60) (kill-ring nil) (kill-ring-yank-pointer nil))
      (romacs-pass-insert "new/inserted" "typed-secret")
      (romacs-pass-tests--wait (lambda () (romacs-pass-entry-p "new/inserted")))
      (should (equal (romacs-pass-read "new/inserted") "typed-secret\n"))
      (romacs-pass-generate "new/generated")
      (romacs-pass-tests--wait (lambda () (car kill-ring)))
      (let ((generated (car kill-ring)))
        (should (= (length generated) romacs-pass-generate-length))
        (should (equal (romacs-pass-read "new/generated") (concat generated "\n"))))
      (cl-letf (((symbol-function 'yes-or-no-p) #'always))
        (romacs-pass-generate "email/work" 12))
      (romacs-pass-tests--wait (lambda () (= (length (car kill-ring)) 12)))
      (should (equal (romacs-pass-read "email/work")
                     (concat (car kill-ring) "\nuser: me@example.org\nurl: https://mail.example.org\n")))
      (should-error (romacs-pass-generate "new/empty" 0) :type 'user-error))))

(ert-deftest romacs-pass-edit-stores-the-buffer ()
  "Undo during or after a save leaves the original text marked unsaved."
  (romacs-pass-tests--with-store '(("email/work" . "original\n"))
    (romacs-pass-edit "email/work")
    (romacs-pass-tests--wait (lambda () (not romacs-pass--decrypting)))
    (should (equal (buffer-string) "original\n"))
    (should-not (or buffer-file-name buffer-auto-save-file-name (romacs-pass--restart-blocker)))
    (should (get-text-property 0 'romacs-secret (filter-buffer-substring 1 8)))
    (insert "new-")
    (undo-boundary)
    (should (romacs-pass--restart-blocker))
    (romacs-pass-edit "email/work")
    (should (equal (buffer-string) "new-original\n"))
    (romacs-pass-edit-save)
    (should buffer-read-only)
    (let ((inhibit-read-only t) (last-command nil)) (undo-only))
    (should-not (buffer-modified-p))
    (romacs-pass-tests--wait (lambda () (not romacs-pass--saving)))
    (should (and (buffer-modified-p) (equal (romacs-pass-read "email/work") "new-original\n")))
    (let ((last-command nil)) (undo-redo) (undo-boundary) (undo-only))
    (should (buffer-modified-p))
    (should (romacs-pass--restart-blocker))
    (romacs-pass-edit "email/work")
    (should (and (not romacs-pass--decrypting) (equal (buffer-string) "original\n")))
    (romacs-pass-edit-cancel)
    (romacs-pass-edit "new/edited")
    (insert "fresh\n")
    (romacs-pass-edit-save)
    (romacs-pass-tests--wait (lambda () (not (get-buffer "*pass: new/edited*"))))
    (should (equal (romacs-pass-read "new/edited") "fresh\n"))))

(ert-deftest romacs-pass-edit-stores-a-narrowed-buffer-whole ()
  (with-temp-buffer
    (romacs-pass-edit-mode)
    (setq romacs-pass--edited "a/b")
    (insert "secret\nuser: u1\nurl: x\n")
    (goto-char (point-min))
    (search-forward "u1")
    (narrow-to-region (pos-bol) (pos-eol))
    (replace-match "u2")
    (let ((stored nil))
      (cl-letf (((symbol-function 'romacs-pass--write)
                 (lambda (entry text _done) (setq stored (list entry (copy-sequence text))) nil)))
        (romacs-pass-edit-save))
      (should (equal stored '("a/b" "secret\nuser: u2\nurl: x\n"))))
    (should (buffer-narrowed-p))
    (setq buffer-read-only nil)
    (set-buffer-modified-p nil)))

(ert-deftest romacs-pass-edit-waits-for-the-store-before-saving-again ()
  (with-temp-buffer
    (romacs-pass-edit-mode)
    (setq romacs-pass--edited "fixture")
    (insert "example")
    (let ((buffer (current-buffer)) writes captured report)
      (cl-letf (((symbol-function 'romacs-pass--write)
                 (lambda (_entry text done) (setq captured text) (push done writes)))
                ((symbol-function 'message) (lambda (fmt &rest args) (setq report (apply #'format fmt args)))))
        (romacs-pass-edit-save)
        (should-error (romacs-pass-edit-save) :type 'user-error)
        (should-error (romacs-pass-edit-cancel) :type 'user-error)
        (should (length= writes 1))
        (funcall (pop writes) "failed")
        (should-not buffer-read-only)
        (romacs-pass-edit-save)
        (should (length= writes 1))
        (funcall (pop writes) "failed")
        (romacs-pass-edit-save)
        (let ((inhibit-read-only t)) (insert " changed"))
        (funcall (pop writes) nil)
        (should (romacs-pass-tests--wiped-p captured))
        (should (buffer-live-p buffer))
        (should (and (not buffer-read-only) (buffer-modified-p) (equal (buffer-string) "example changed")))
        (should (string-match-p "earlier" report))
        (romacs-pass-edit-save)
        (funcall (pop writes) nil)
        (should (and (not (buffer-live-p buffer)) (romacs-pass-tests--wiped-p captured)))))))

;;;; Waiting for gpg

(defun romacs-pass-tests--slow-gpg (seconds)
  "A gpg that waits SECONDS before it runs: a program file in the test's
temporary directory, for `epg-gpg-program'."
  (let ((file (make-temp-file "slow-gpg-" nil ".sh"
                              (format "#!/bin/sh\nsleep %s\nexec %s \"$@\"\n"
                                      seconds (shell-quote-argument (executable-find "gpg"))))))
    (set-file-modes file #o700)
    file))

(ert-deftest romacs-pass-edit-shows-at-once-and-fills-later ()
  "A slow gpg leaves the edit buffer shown at once, empty, read-only and
not storable, C-g stopping it; its text comes when gpg answers, and C-g is
itself again."
  (romacs-pass-tests--with-store romacs-pass-tests--entries
    (let ((epg-gpg-program (romacs-pass-tests--slow-gpg 1)))
      (romacs-pass-edit "email/work")
      (let ((buffer (get-buffer "*pass: email/work*")))
        (should buffer)
        (with-current-buffer buffer
          (should (process-live-p romacs-pass--decrypting))
          (should buffer-read-only)
          (should (equal (buffer-string) ""))
          (should (equal (substring-no-properties header-line-format)
                         "Decrypting email/work...  C-g or C-c C-k stops"))
          (should (eq (key-binding (kbd "C-g")) #'romacs-pass-edit-cancel))
          (should-error (romacs-pass-edit-save) :type 'user-error))
        ;; Asking again while it waits shows the same buffer, still waiting.
        (romacs-pass-edit "email/work")
        (should (buffer-local-value 'romacs-pass--decrypting buffer))
        (romacs-pass-tests--wait (lambda () (not (buffer-local-value 'romacs-pass--decrypting buffer))))
        (with-current-buffer buffer
          (should (equal (buffer-string) (cdr (assoc "email/work" romacs-pass-tests--entries))))
          (should-not buffer-read-only)
          (should-not (buffer-modified-p))
          (should (eq (key-binding (kbd "C-g")) #'keyboard-quit)))
        ;; Asked again, unmodified, it waits once more: holding none of the
        ;; old text, in its undo list either, and with no change to keep.
        (romacs-pass-edit "email/work")
        (with-current-buffer buffer
          (should romacs-pass--decrypting)
          (should (equal (buffer-string) ""))
          (should-not buffer-undo-list)
          (should-not (buffer-modified-p))
          (should-not (romacs-pass--restart-blocker)))
        (romacs-pass-tests--wait (lambda () (not (buffer-local-value 'romacs-pass--decrypting buffer))))
        (kill-buffer buffer)))))

(ert-deftest romacs-pass-edit-cancel-stops-gpg-quietly ()
  "Cancelling a buffer that waits for gpg kills both, reports no failure,
and leaves the entry as it was."
  (romacs-pass-tests--with-store romacs-pass-tests--entries
    (let ((epg-gpg-program (romacs-pass-tests--slow-gpg 5))
          (said nil))
      (romacs-pass-edit "email/work")
      (let* ((buffer (get-buffer "*pass: email/work*"))
             (process (buffer-local-value 'romacs-pass--decrypting buffer)))
        (cl-letf (((symbol-function 'message)
                   (lambda (format &rest args) (push (apply #'format-message format args) said))))
          (with-current-buffer buffer (romacs-pass-edit-cancel))
          (should-not (buffer-live-p buffer))
          (romacs-pass-tests--wait (lambda () (not (process-live-p process))))
          (accept-process-output nil 0.1))
        (should-not (seq-some (lambda (line) (string-search "could not decrypt" line)) said))))
    (should (equal (romacs-pass-read "email/work") (cdr (assoc "email/work" romacs-pass-tests--entries))))))

(ert-deftest romacs-pass-notes-a-slow-decryption-by-its-times ()
  "A decryption over `romacs-pass-slow-decrypt-seconds' goes on the usage
log's record with its times and outcome, never the entry's name; the
commands say at once that gpg is at work."
  (romacs-pass-tests--with-store romacs-pass-tests--entries
    (let ((romacs-pass-slow-decrypt-seconds 0)
          (romacs-pass-clear-seconds 60) (kill-ring nil) (kill-ring-yank-pointer nil)
          (notes nil) (said nil))
      (cl-letf (((symbol-function 'romacs-usage-log-note)
                 (lambda (kind &rest plist) (push (cons kind plist) notes)))
                ((symbol-function 'message)
                 (lambda (format &rest args) (when format (push (apply #'format-message format args) said)))))
        (romacs-pass-copy "email/work")
        (should (equal (car said) "Decrypting email/work..."))
        (romacs-pass-tests--wait (lambda () (car kill-ring)))
        ;; Written as it is, not through EPA's encrypting handler for .gpg.
        (let ((file-name-handler-alist nil))
          (write-region "not an OpenPGP message" nil
                        (expand-file-name "broken.gpg" auth-source-pass-filename) nil 'silent))
        (should-error (romacs-pass-read "broken")))
      (should (= (length notes) 2))
      (pcase-let ((`(,failed ,ok) notes))
        (should (equal (car ok) "pass-decrypt"))
        (should (equal (plist-get (cdr ok) :status) "ok"))
        (should (natnump (plist-get (cdr ok) :ms)))
        (should (<= (plist-get (cdr ok) :output_ms) (plist-get (cdr ok) :ms)))
        (should (floatp (plist-get (cdr ok) :t)))
        (should (equal (plist-get (cdr failed) :status) "failed")))
      (should-not (seq-some (lambda (note) (string-search "email" (format "%S" note))) notes)))))

;;;; auth-source

(ert-deftest romacs-pass-answers-auth-source ()
  "auth-source-pass finds entries by its standard naming, with no
configuration but the store."
  (romacs-pass-tests--with-store romacs-pass-tests--entries
    (should (equal (auth-source-pass-get 'secret "email/work") "hunter2"))
    (should (equal (auth-source-pass-get "user" "email/work") "me@example.org"))
    ;; auth-source keeps what it finds: a one-time code's seed is not part of it.
    (should (equal (auth-source-pass-parse-entry "web/otp") '((secret . "web-secret"))))
    (let ((found (car (auth-source-search :host "chat.example.org" :user "thanos" :port "xmpp"
                                          :max 1 :require '(:secret)))))
      (should (equal (auth-info-password found) "jabber-secret")))))

(ert-deftest romacs-pass-prefers-the-entry-naming-the-user ()
  "Among one host's entries, the one whose user field matches answers.
A user no entry names still gets the first entry, and the search stops
at the match."
  (let* ((entries '(("home/example.com" (secret . "alice-secret") ("user" . "alice"))
                    ("work/example.com" (secret . "bob-secret") ("user" . "bob"))
                    ("zoo/example.com" (secret . "carol-secret") ("user" . "carol"))))
         (read nil)
         (auth-source-pass-filename temporary-file-directory)
         (auth-sources '(password-store))
         (auth-source-do-cache nil))
    (cl-letf (((symbol-function 'auth-source-pass-entries) (lambda () (mapcar #'car entries)))
              ((symbol-function 'auth-source-pass-parse-entry)
               (lambda (entry) (push entry read) (cdr (assoc entry entries)))))
      (cl-flet ((login (user)
                  (setq read nil)
                  (let ((found (car (auth-source-search :host "example.com" :user user :max 1))))
                    (list (plist-get found :user) (auth-info-password found) (length read)))))
        (should (equal (login "alice") '("alice" "alice-secret" 1)))
        (should (equal (login "bob") '("bob" "bob-secret" 2)))
        (should (equal (login "nobody") '("alice" "alice-secret" 3)))))))

(defun romacs-pass-tests--smtp-server (heard)
  "A local SMTP server that accepts any mail, and calls HEARD with each
line it reads.  It offers AUTH PLAIN only."
  (make-network-process
   :name "romacs-pass-tests-smtp" :server t :host "127.0.0.1" :service t :family 'ipv4
   :noquery t :coding 'binary
   :sentinel (lambda (process event)
               (when (string-prefix-p "open" event)
                 (process-send-string process "220 localhost ESMTP\r\n")))
   :filter
   (lambda (process chunk)
     (let ((pending (concat (or (process-get process :pending) "") chunk)))
       (while (string-match "\r?\n" pending)
         (let ((line (substring pending 0 (match-beginning 0))))
           (setq pending (substring pending (match-end 0)))
           (funcall heard line)
           (process-send-string
            process
            (cond ((process-get process :data)
                   (if (equal line ".") (progn (process-put process :data nil) "250 queued\r\n") ""))
                  ((string-match-p "\\`EHLO" line) "250-localhost\r\n250 AUTH PLAIN\r\n")
                  ((string-match-p "\\`AUTH PLAIN \\S-" line) "235 accepted\r\n")
                  ((string-match-p "\\`AUTH PLAIN" line) "334 \r\n")
                  ((string-match-p "\\`DATA" line) (process-put process :data t) "354 go on\r\n")
                  ((string-match-p "\\`QUIT" line) "221 bye\r\n")
                  ((process-get process :auth-wanted) "235 accepted\r\n")
                  (t "250 ok\r\n")))
           (process-put process :auth-wanted (string-match-p "\\`AUTH PLAIN\\'" line))))
       (process-put process :pending pending)))))

(ert-deftest romacs-pass-answers-smtpmail ()
  "smtpmail sending to a server that wants a login authenticates with the
store's password for the server and user, found through auth-source."
  (require 'smtpmail)
  (romacs-pass-tests--with-store romacs-pass-tests--entries
    (let* ((lines nil)
           (server (romacs-pass-tests--smtp-server (lambda (line) (push line lines)))))
      (unwind-protect
          (with-temp-buffer
            (insert "From: me@example.org\nTo: you@example.org\nSubject: test\n"
                    mail-header-separator "\nbody\n")
            (let ((smtpmail-smtp-server "127.0.0.1")
                  (smtpmail-smtp-service (process-contact server :service))
                  (smtpmail-smtp-user "me@example.org")
                  (smtpmail-stream-type 'plain)
                  (smtpmail-queue-mail nil)
                  (user-mail-address "me@example.org"))
              (smtpmail-send-it)))
        (delete-process server))
      ;; AUTH PLAIN's response is NUL, user, NUL, password, in base64, on
      ;; the AUTH line or the line after it.
      (should (seq-some (lambda (line)
                          (let ((decoded (ignore-errors
                                           (base64-decode-string
                                            (replace-regexp-in-string "\\`AUTH PLAIN " "" line)))))
                            (and decoded (string-suffix-p "\0me@example.org\0smtp-secret" decoded))))
                        lines)))))

;;;; The menu and images

(ert-deftest romacs-pass-menu-folds-folders ()
  "The list shows a closed folder's line only, and its entries once it
is open."
  (should (equal (romacs-pass-menu--rows '("a/b/c" "a/d" "e") nil)
                 '((folder "a/" 0) (entry "e" 0))))
  (should (equal (romacs-pass-menu--rows '("a/b/c" "a/d" "e") '("a/"))
                 '((folder "a/" 0) (folder "a/b/" 1) (entry "a/d" 1) (entry "e" 0))))
  (romacs-pass-tests--with-store romacs-pass-tests--entries
    (romacs-pass)
    (with-current-buffer "*Password Store*"
      (should (equal (romacs-pass-menu--at) '(folder . "email/")))
      (romacs-list-next 10)
      (should (equal (romacs-pass-menu--at) '(folder . "xmpp/")))
      (romacs-list-previous 10)
      (romacs-pass-menu-open)
      (should (equal (romacs-pass-menu--at) '(entry . "email/work")))
      (romacs-pass-menu-close)
      (should (equal (romacs-pass-menu--at) '(folder . "email/")))
      (should-not (string-search "work" (buffer-string)))
      (kill-buffer))))

(ert-deftest romacs-pass-menu-opening-a-folder-drops-the-selection ()
  "RET goes on to the folder's first entry once it has drawn."
  (romacs-pass-tests--with-store romacs-pass-tests--entries
    (save-window-excursion
      (romacs-pass)
      (romacs-test-select "email")
      (execute-kbd-macro (kbd "RET"))
      (should (equal (romacs-pass-menu--at) '(entry . "email/work")))
      (should-not (romacs-test-copied))
      (kill-buffer))))

(ert-deftest romacs-pass-menu-acts-on-no-entry-that-is-gone ()
  "Folding and unfolding read the store again, and an entry deleted outside while
it shows is not edited: that would make a new one under its name."
  (let* ((store (file-name-as-directory (make-temp-file "romacs-pass-" t)))
         (auth-source-pass-filename store) edited)
    (cl-flet ((file (name) (expand-file-name (concat name ".gpg") store)))
      (unwind-protect
          (save-window-excursion
            (dolist (name '("alpha/mail/test" "alpha/mail/work" "forum"))
              (make-directory (file-name-directory (file name)) t)
              (let ((file-name-handler-alist nil)) (write-region "" nil (file name) nil 'silent)))
            (cl-letf (((symbol-function 'romacs-pass-edit) (lambda (name) (push name edited))))
              (romacs-pass)
              (romacs-pass-menu-open)
              (romacs-pass-menu-open)
              (should (equal (romacs-pass-menu--at) '(entry . "alpha/mail/test")))
              (romacs-pass-menu-close)
              (delete-file (file "alpha/mail/test"))
              (romacs-pass-menu-open)
              (should (equal (romacs-pass-menu--at) '(entry . "alpha/mail/work")))
              (delete-file (file "alpha/mail/work"))
              (should-error (romacs-pass-menu-edit) :type 'user-error)
              (should-not edited)
              (should (equal (romacs-pass-menu--at) '(entry . "forum")))))
        (when (get-buffer "*Password Store*") (kill-buffer "*Password Store*"))
        (delete-directory store t)))))

(ert-deftest romacs-pass-menu-is-a-list-like-the-others ()
  "It keeps the row at point over a refresh, cuts a name to its window, and says
what to do where there is none."
  (let ((entries '("bank/a-name-longer-than-the-window-it-is-shown-in" "forum")) (store temporary-file-directory))
    (cl-letf (((symbol-function 'romacs-pass-entries) (lambda () entries))
              ((symbol-function 'romacs-pass-directory) (lambda () store)))
      (save-window-excursion
        (romacs-pass)
        (unwind-protect
            (progn
              (should (derived-mode-p 'romacs-list-mode))
              (romacs-pass-menu-open)
              (romacs-list-next)
              (should (equal (romacs-pass-menu--at) '(entry . "forum")))
              (push "atlas" entries)
              (revert-buffer)
              (should (equal (romacs-pass-menu--at) '(entry . "forum")))
              ;; Two names that differ only at their end look different.
              (let ((shown (mapcar (lambda (name) (romacs-pass-menu--line (list :id name :kind 'entry :depth 1) 20))
                                   '("bank/harbour-service-account-prod" "bank/harbour-service-account-stage"))))
                (should (string-suffix-p "-prod" (car shown)))
                (should (string-suffix-p "stage" (cadr shown)))
                (should (equal (get-text-property (1- (length (car shown))) 'help-echo (car shown))
                               "bank/harbour-service-account-prod")))
              (setq entries nil)
              (revert-buffer)
              (should (equal (string-trim (buffer-string)) "No passwords yet. Insert one or generate it."))
              (setq store "/nowhere/store/")
              (revert-buffer)
              (should (equal (string-trim (buffer-string)) "No password store in /nowhere/store. Make one with pass init.")))
          (kill-buffer "*Password Store*"))))))

(ert-deftest romacs-pass-secrets-stay-out-of-session-images ()
  "A session image keeps the kill ring's other strings, not its secrets."
  (require 'warm-restart)
  (let* ((kill-ring (list "plain" (romacs-pass--secret (copy-sequence "secret")) "older"))
         (kill-ring-yank-pointer (cddr kill-ring))
         (register-alist (list (cons ?s (romacs-pass--secret (copy-sequence "secret")))
                               ;; A secret appended to ordinary text, as `append-to-register' makes it.
                               (cons ?t (concat "plain " (romacs-pass--secret (copy-sequence "secret"))))))
         (globals (warm-restart--globals)))
    (should (equal (plist-get globals :kill-ring) '("plain" "older")))
    (should (equal (plist-get globals :yank-index) 1))
    (should-not (plist-get globals :registers))))

(provide 'romacs-pass-tests)
;;; romacs-pass-tests.el ends here
