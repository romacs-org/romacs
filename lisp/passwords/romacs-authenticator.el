;;; romacs-authenticator.el --- Time-based codes from pass  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; `romacs-authenticator' lists accounts in the otp/ folder of pass.
;; Use `romacs-otp' to choose an account and copy its code in any buffer.
;; Enroll an account from a setup key, an otpauth URI or a QR image.

;;; Code:

(require 'romacs-pass)
(require 'romacs-faces)
(require 'romacs-list)
(require 'romacs-list-whole)
(require 'romacs-truncate)
(require 'romacs-ui)

(declare-function romacs-view-keys-register-default "romacs-view-keys" (mode keys &optional menu))
(defvar warm-restart-regenerable)

(defgroup romacs-authenticator nil
  "Time-based one-time passwords in the otp/ folder of pass.
To encrypt separately, use pass init -p otp KEY before enrolling."
  :group 'romacs-pass)

(defface romacs-authenticator-name '((t :inherit romacs-ui-section-heading))
  "An account's name.")

(defface romacs-authenticator-code '((t :inherit romacs-ui-section-heading))
  "A revealed one-time password.")

(defface romacs-authenticator-ending '((t :inherit romacs-ui-warning :weight semibold))
  "The last seconds of a code shown.
Its colour is the kit's warning, made to read on the selected row too.")

(defun romacs-authenticator--derive ()
  "Give `romacs-authenticator-ending' the theme's warning at 4.5:1 on its row."
  (let ((warning (romacs-color-hex (face-foreground 'romacs-ui-warning nil t)))
        (grounds (delq nil (mapcar (lambda (face) (romacs-color-hex (face-background face nil t)))
                                   '(romacs-list-row default)))))
    (when (and warning grounds)
      (romacs-faces-derive 'romacs-authenticator-ending
                           (list :weight 'semibold :foreground (romacs-color-floor-on warning grounds 4.5))))))
;; Once the kit has its colours.
(add-hook 'romacs-chrome-faces-functions #'romacs-authenticator--derive 90)
(romacs-authenticator--derive)
;; The row's own comes with `hl-line', which the first list loads.
(with-eval-after-load 'hl-line (romacs-authenticator--derive))

(defvar romacs-authenticator--writing nil)
(defvar-local romacs-authenticator--request nil)
(defvar-local romacs-authenticator--timer nil)
(defvar-local romacs-authenticator--codes nil)
(defvar-local romacs-authenticator--overlay nil)
(defvar-local romacs-authenticator--name-width 0 "The columns of an account's name.")

(defun romacs-authenticator--entry ()
  "The entry of the account at point, or nil."
  (plist-get (romacs-list-row) :entry))

(defun romacs-authenticator--account ()
  (or (romacs-authenticator--entry) (user-error "Select an account first")))

(defun romacs-authenticator--hide ()
  (setq romacs-authenticator--request nil)
  (dolist (item romacs-authenticator--codes) (clear-string (car item)))
  (setq romacs-authenticator--codes nil)
  (when romacs-authenticator--timer
    (cancel-timer romacs-authenticator--timer)
    (setq romacs-authenticator--timer nil))
  (when romacs-authenticator--overlay
    (delete-overlay romacs-authenticator--overlay)
    (setq romacs-authenticator--overlay nil)))

(defun romacs-authenticator--display (code remaining)
  "CODE in two halves and its REMAINING seconds, their last digit in one place."
  (let ((split (/ (length code) 2)))
    (romacs-pass--secret
     (concat (propertize (concat (substring code 0 split) " " (substring code split))
                         'face 'romacs-authenticator-code)
             "  "
             (propertize (format "%2ds" remaining)
                         'face (if (<= remaining 5) 'romacs-authenticator-ending 'romacs-ui-muted))))))

(defun romacs-authenticator--tick (buffer request start)
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (eq request romacs-authenticator--request)
        (let* ((now (floor (float-time)))
               (item (seq-find (lambda (pair) (< now (cdr pair))) romacs-authenticator--codes)))
          (if (or (not item) (< now start) (>= now (cdr request))
                  (not (get-buffer-window buffer t)))
              (romacs-authenticator--hide)
            (overlay-put romacs-authenticator--overlay 'display
                         (romacs-authenticator--display (car item) (- (cdr item) now)))))))))

(defun romacs-authenticator--window (text now)
  (pcase (romacs-pass--otp text now)
    ('nil (user-error "No time-based code for this account"))
    (`(,code . ,valid) (cons (romacs-pass--secret code) (+ now valid)))))

(defun romacs-authenticator--unlock (request)
  (let ((buffer (current-buffer)))
    (romacs-pass-with-entry
     (car request)
     (lambda (text) (romacs-authenticator--show buffer request text))
     (lambda ()
       (when (and (buffer-live-p buffer)
                  (eq request (buffer-local-value 'romacs-authenticator--request buffer)))
         (with-current-buffer buffer (romacs-authenticator--hide)))))))

(defun romacs-authenticator--show (buffer request text)
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (and (eq request romacs-authenticator--request)
                 (get-buffer-window buffer t))
        (unwind-protect
            (let* ((now (floor (float-time)))
                   (first (romacs-authenticator--window text now)))
              (setq romacs-authenticator--codes
                    (if (< (cdr first) (cdr request))
                        (list first (romacs-authenticator--window text (cdr first)))
                      (list first))
                    romacs-authenticator--timer
                    (run-at-time t 1 #'romacs-authenticator--tick buffer request now))
              (romacs-authenticator--tick buffer request now)
              (message nil))
          (when (and (eq request romacs-authenticator--request)
                     (not romacs-authenticator--timer))
            (romacs-authenticator--hide)))))))

(defun romacs-authenticator--dots ()
  "Where the dots standing for the code are on point's line, (START . END).
Nil in a window too narrow for them."
  (when-let* ((start (text-property-any (pos-bol) (pos-eol) 'romacs-authenticator-dots t)))
    (cons start (next-single-property-change start 'romacs-authenticator-dots nil (pos-eol)))))

(defun romacs-authenticator-reveal ()
  "Toggle the selected code for up to a minute while visible.
Show at most two successive codes.  Wipe the setup key after one unlock."
  (interactive nil romacs-authenticator-mode)
  (let* ((entry (romacs-authenticator--account))
         (dots (or (romacs-authenticator--dots) (user-error "Widen the window to show a code")))
         (same (equal entry (car romacs-authenticator--request)))
         (request (cons entry (+ 60 (floor (float-time))))))
    (romacs-authenticator--hide)
    (unless same
      (setq romacs-authenticator--request request
            romacs-authenticator--overlay (make-overlay (car dots) (cdr dots)))
      (overlay-put romacs-authenticator--overlay 'face 'romacs-authenticator-code)
      (romacs-authenticator--unlock request))))

(defun romacs-authenticator--entries ()
  (seq-filter (lambda (entry) (string-prefix-p "otp/" entry)) (romacs-pass-entries)))

(defvar romacs-otp-history nil
  "Account names chosen with `romacs-otp'.")

;;;###autoload
(defun romacs-otp ()
  "Choose an authenticator account and copy its current one-time code.
Only the chosen entry is decrypted.  The copy is cleared at expiry
or after `romacs-pass-clear-seconds', whichever comes first."
  (interactive)
  (let ((names (mapcar (lambda (entry) (substring entry 4))
                       (romacs-authenticator--entries))))
    (unless names
      (user-error "No accounts yet.  Add one with \\[romacs-authenticator]"))
    (let ((name (completing-read "Copy code: " names nil t nil 'romacs-otp-history)))
      (unless (member name names) (user-error "Select an authenticator account"))
      (romacs-pass-otp (concat "otp/" name)))))

(defun romacs-authenticator-copy ()
  "Copy a freshly calculated code for the account at point."
  (interactive nil romacs-authenticator-mode)
  (romacs-pass-otp (romacs-authenticator--account)))

(defconst romacs-authenticator--code-width 12
  "The columns a code of six digits and its seconds take.
One of eight has the two more it needs from what a list leaves free.")

(defconst romacs-authenticator--head 5 "The columns before a name: it starts under the heading's.")

(defun romacs-authenticator--account-line (entry width)
  "The account ENTRY as a line WIDTH wide: its name, then dots.
The code itself is only ever an overlay's `display' over them, for which
the name leaves room: a line too narrow for both has no dots."
  (let* ((name (substring entry 4))
         (beside (- width romacs-authenticator--head 2 romacs-authenticator--code-width))
         (dots (>= beside 8))
         (room (if dots (min romacs-authenticator--name-width beside) (max 0 (- width romacs-authenticator--head)))))
    (romacs-list-cells
     `((,(lambda (_) (propertize (romacs-truncate name room) 'face 'romacs-authenticator-name 'help-echo name))
        . ,(if dots (1+ room) room))
       ,@(and dots
              (list (cons (lambda (_) (propertize "••• •••" 'romacs-authenticator-dots t
                                                  ;; Dim there alone: a code over it is not.
                                                  'display (propertize "••• •••" 'face 'romacs-ui-muted)))
                          7))))
     nil width (make-string romacs-authenticator--head ?\s))))

(defun romacs-authenticator--line (row width)
  "ROW as a line WIDTH wide: an account, or the heading over them all."
  (if-let* ((entry (plist-get row :entry)))
      (romacs-authenticator--account-line entry width)
    (romacs-ui-section-heading "Accounts" :icon 'pass :count (plist-get row :count) :open t :rule t)))

(defun romacs-authenticator--keep-shown ()
  "Put the code shown over its account's dots again, after a draw.
What it shows, and until when, stay as they were.  Hide it when its
account or dots are gone."
  (when romacs-authenticator--overlay
    (if-let* ((dots (save-excursion
                      (and (romacs-list-goto (car romacs-authenticator--request)) (romacs-authenticator--dots)))))
        (move-overlay romacs-authenticator--overlay (car dots) (cdr dots))
      (romacs-authenticator--hide))))

(defun romacs-authenticator--to-account ()
  "Move off a line that is no account to the next one that is, else the last."
  (unless (romacs-authenticator--entry)
    (romacs-list-next)
    (unless (romacs-authenticator--entry) (romacs-list-previous))))

(defun romacs-authenticator--redraw (&optional refresh)
  "Draw the accounts, hiding a code shown when to REFRESH them.
A draw for a new width keeps it, or a window resized by the passphrase
prompt would drop the code asked for."
  (when refresh (romacs-authenticator--hide))
  (let ((entries (romacs-authenticator--entries)))
    (setq romacs-authenticator--name-width
          (apply #'max 0 (mapcar (lambda (entry) (- (string-width entry) 4)) entries)))
    (romacs-list-render (current-buffer)
                        (and entries (cons (list :id 'heading :count (length entries))
                                           (mapcar (lambda (entry) (list :id entry :entry entry)) entries))))
    ;; First drawn, point is on the heading; the last account gone, past them.
    (romacs-list-keep-selection
     (lambda ()
       (dolist (window (romacs-list-windows (current-buffer)))
         (set-window-point window (save-excursion (goto-char (window-point window))
                                                  (romacs-authenticator--to-account)
                                                  (point))))
       (romacs-authenticator--to-account)))
    (romacs-list-highlight))
  (romacs-authenticator--keep-shown))

(defun romacs-authenticator--show-heading ()
  "After row motion, show the heading over the first account."
  (when (memq this-command '(romacs-list-next romacs-list-previous)) (romacs-list-show-whole 0)))

(defun romacs-authenticator--empty ()
  "What the list says without an account."
  (propertize "  No accounts yet. Add a setup key or scan a QR image." 'face 'romacs-ui-muted))

(defun romacs-authenticator--save (name uri)
  (let ((entry (concat "otp/" name))
        (buffer (current-buffer))
        (case-fold-search nil))
    (when (and romacs-authenticator--writing (process-live-p romacs-authenticator--writing))
      (user-error "Wait for the previous account to finish saving"))
    (unless (and (string-match-p "\\`[[:alnum:]][[:alnum:] @_.+-]*\\'" name)
                 (not (romacs-pass-entry-p entry)))
      (user-error "Use a new account name without slashes, starting with a letter or digit"))
    (unless (and (string-match-p "\\`otpauth://totp/[^\r\n]+\\'" uri)
                 (ignore-errors (romacs-pass--otp uri 0)))
      (user-error "Invalid TOTP setup key or URI"))
    (setq romacs-authenticator--writing
          (romacs-pass--write-reported
           entry (concat "TOTP\n" uri "\n")
           (lambda ()
             (when (buffer-live-p buffer)
               (with-current-buffer buffer
                 (when (derived-mode-p 'romacs-authenticator-mode)
                   (romacs-authenticator--redraw t))))
             (message "Added %s" name))))))

(defun romacs-authenticator-add (name)
  "Enroll NAME from a base32 key or a complete otpauth TOTP URI."
  (interactive (list (read-string "Account name: ")) romacs-authenticator-mode)
  (let* ((input (read-passwd "Setup key or otpauth URI: "))
         (uri (if (string-prefix-p "otpauth://" input) input
                (concat "otpauth://totp/account?secret=" input))))
    (unwind-protect (romacs-authenticator--save name uri)
      (unless (eq uri input) (clear-string uri))
      (clear-string input))))

(defun romacs-authenticator--decode (name command)
  (let ((buffer (current-buffer))
        (errors (generate-new-buffer " *authenticator QR errors*"))
        (chunks nil))
    (make-process
     :name "authenticator-qr" :buffer nil :noquery t :connection-type 'pipe
     :command (append '("timeout" "10") command)
     :coding 'utf-8 :stderr errors
     :filter (lambda (_process chunk) (push chunk chunks))
     :sentinel
     (lambda (process _event)
       (unless (process-live-p process)
         (unwind-protect
             (when (buffer-live-p buffer)
               (with-current-buffer buffer
                 (when (derived-mode-p 'romacs-authenticator-mode)
                   (unless (romacs-pass--succeeded-p process)
                     (user-error "Could not read QR image"))
                   (let* ((raw (apply #'concat (reverse chunks)))
                          (uri (string-trim raw)))
                     (unwind-protect (romacs-authenticator--save name uri)
                       (clear-string uri)
                       (clear-string raw))))))
           (kill-buffer errors)
           (mapc #'clear-string chunks)))))))

(defun romacs-authenticator-scan (name file)
  "Enroll NAME from one QR code in local image FILE using zbarimg.
With a prefix argument, read a PNG from the clipboard instead."
  (interactive (list (read-string "Account name: ")
                     (unless current-prefix-arg (read-file-name "QR image: " nil nil t)))
               romacs-authenticator-mode)
  (when (and file (file-remote-p file)) (user-error "Choose a local QR image"))
  (unless (executable-find "zbarimg") (user-error "Install zbarimg to scan QR images"))
  (romacs-authenticator--decode
   name (if file
            (list "zbarimg" "--nodbus" "--quiet" "--raw" (expand-file-name file))
          (let ((reader (if (getenv "WAYLAND_DISPLAY")
                            "wl-paste --type image/png"
                          "xclip -selection clipboard -t image/png -o")))
            (list "sh" "-c" (concat reader " | zbarimg --nodbus --quiet --raw -"))))))

(defvar-keymap romacs-authenticator-mode-map
  :doc "Keys for time-based accounts."
  :parent romacs-list-mode-map
  "RET" #'romacs-authenticator-copy
  "v" #'romacs-authenticator-reveal
  "a" #'romacs-authenticator-add
  "s" #'romacs-authenticator-scan)

(with-eval-after-load 'romacs-mode-menu
  (romacs-view-keys-register-default
   'romacs-authenticator-mode '((romacs-authenticator-copy . "copy") (romacs-authenticator-reveal . "show/hide")
                                (romacs-authenticator-add . "add") (romacs-authenticator-scan . "scan QR")
                                (revert-buffer . "refresh"))))

(define-derived-mode romacs-authenticator-mode romacs-list-mode "Authenticator"
  "Encrypted time-based accounts.  Search with isearch.
\\{romacs-authenticator-mode-map}"
  (setq-local romacs-list-redraw-function #'romacs-authenticator--redraw
              ;; Shown again, it starts hidden.
              romacs-list-shown-function (lambda () (romacs-authenticator--redraw t))
              romacs-list-line-function #'romacs-authenticator--line
              romacs-list-stop-function (lambda (row) (plist-get row :entry))
              romacs-list-empty-function #'romacs-authenticator--empty
              warm-restart-regenerable "time-based accounts")
  (add-hook 'post-command-hook #'romacs-authenticator--show-heading nil t)
  (add-hook 'kill-buffer-hook #'romacs-authenticator--hide nil t)
  (add-hook 'change-major-mode-hook #'romacs-authenticator--hide nil t)
  (add-hook 'quit-window-hook #'romacs-authenticator--hide nil t))

;;;###autoload
(defun romacs-authenticator ()
  "List time-based accounts in the otp/ folder of pass without decrypting.
Use \\[romacs-authenticator-add] in the list to import a key or otpauth URI.
The folder inherits the store's GPG recipients by default.  Use
pass init -p otp KEY before enrollment to choose a separate recipient.
Access follows GPG and agent caching, just as for other pass entries."
  (interactive)
  (pop-to-buffer "*Authenticator*")
  (unless (derived-mode-p 'romacs-authenticator-mode) (romacs-authenticator-mode))
  (romacs-authenticator--redraw t))

(provide 'romacs-authenticator)
;;; romacs-authenticator.el ends here
