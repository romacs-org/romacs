;;; romacs-browser-adblock.el --- Ad blocking for browser buffers  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Controls the browser helper's `adblock-rust' engine over internal
;; `Romacs.adblock.*' RPC calls: configuration sync, per-site toggle,
;; manual list refresh, status reporting, and mode-line badge.

;;; Code:

(require 'seq)
(require 'romacs-browser)
(require 'romacs-browser-lifecycle)
(require 'romacs-quantity)

(declare-function romacs-browser--call "prims/browser.rs" (id method params &optional timeout))
(declare-function romacs-browser--go "prims/browser.rs" (id how))
(declare-function romacs-browser-page-state "prims/browser.rs" (id))
(declare-function romacs-browser-status "prims/browser.rs" ())
(declare-function romacs-browser--page "romacs-browser-mode" ())

(defgroup romacs-browser-adblock nil
  "Ad blocking in Romacs browser buffers."
  :group 'romacs-browser
  :prefix "romacs-browser-adblock-")

(defface romacs-browser-adblock-badge
  '((t :inherit shadow))
  "Face of the mode line's adblock indicator when blocking is active."
  :group 'romacs-browser-adblock)

(defface romacs-browser-adblock-off
  '((t :inherit warning))
  "Face of the mode line's adblock indicator when blocking is off."
  :group 'romacs-browser-adblock)

(defvar romacs-browser-adblock--sent nil
  "The configuration the browser helper has, as
`romacs-browser-adblock--config' gives it, or nil.")

(defvar-local romacs-browser-adblock--page-status nil
  "Last `Romacs.adblock.status' plist observed for this buffer's page.")

(defun romacs-browser-adblock--set-option (symbol value)
  "Set adblock option SYMBOL to VALUE and sync with the live helper if any."
  (set-default symbol value)
  (when (fboundp 'romacs-browser-adblock--sync)
    (with-demoted-errors "Ad blocking not configured: %S" (romacs-browser-adblock--sync))))

(defcustom romacs-browser-adblock-enabled t
  "Non-nil to enable network and cosmetic ad blocking in browser pages."
  :type 'boolean
  :set #'romacs-browser-adblock--set-option
  :group 'romacs-browser-adblock)

(defcustom romacs-browser-adblock-lists
  '("https://easylist.to/easylist/easylist.txt"
    "https://easylist.to/easylist/easyprivacy.txt"
    "https://ublockorigin.github.io/uAssetsCDN/filters/filters.min.txt"
    "https://ublockorigin.github.io/uAssetsCDN/filters/quick-fixes.min.txt"
    "https://ublockorigin.github.io/uAssetsCDN/filters/privacy.min.txt"
    "https://ublockorigin.github.io/uAssetsCDN/filters/badware.min.txt"
    "https://ublockorigin.github.io/uAssetsCDN/filters/unbreak.min.txt")
  "Filter list URLs loaded by the browser helper's ad blocker.
Lists hosted under uBlock Origin's uAssets CDN or GitHub repository are
parsed with trusted scriptlet permissions."
  :type '(repeat string)
  :set #'romacs-browser-adblock--set-option
  :group 'romacs-browser-adblock)

(defcustom romacs-browser-adblock-disabled-sites nil
  "Hostnames where ad blocking is disabled, including their subdomains."
  :type '(repeat string)
  :set #'romacs-browser-adblock--set-option
  :group 'romacs-browser-adblock)

(defcustom romacs-browser-adblock-refresh-interval 86400
  "Seconds between automatic background filter list refreshes (0 disables)."
  :type 'natnum
  :set #'romacs-browser-adblock--set-option
  :group 'romacs-browser-adblock)

(defcustom romacs-browser-adblock-cache-directory nil
  "Directory for compiled adblock cache files, or nil for the XDG default."
  :type '(choice (const :tag "Default cache directory" nil) directory)
  :set #'romacs-browser-adblock--set-option
  :group 'romacs-browser-adblock)

(defun romacs-browser-adblock--normalize-host (host)
  "Return HOST lowercased with surrounding whitespace and dots removed."
  (let ((trimmed (string-trim (downcase (or host "")))))
    (string-trim trimmed "\\.+" "\\.+")))

(defun romacs-browser-adblock--host (url)
  "Extract the normalized hostname from an HTTP(S) URL, or nil."
  (when (and (stringp url)
             (string-match "\\`https?://\\(?:[^/@?#]+@\\)?\\(\\[[^]]+\\]\\|[^/:?#]+\\)" url))
    (let* ((raw (match-string 1 url))
           (bare (if (and (string-prefix-p "[" raw) (string-suffix-p "]" raw))
                     (substring raw 1 -1)
                   raw))
           (host (romacs-browser-adblock--normalize-host bare)))
      (unless (string-empty-p host) host))))

(defun romacs-browser-adblock--resources-file ()
  "Return the bundled uBO scriptlet catalogue path if it exists on disk."
  (let ((path (expand-file-name "browser/adblock-resources.json" data-directory)))
    (and (file-exists-p path) path)))

(defun romacs-browser-adblock--live-page-p (page)
  "Whether PAGE has a state and is not dead.
Reading the state of a page signals once the helper closed it."
  (when-let* ((state (ignore-errors (romacs-browser-page-state page))))
    (not (plist-get state :dead))))

(defun romacs-browser-adblock--any-live-page ()
  "This buffer's page if it is live, else the first live one a buffer owns."
  (if (and romacs-browser-page (romacs-browser-adblock--live-page-p romacs-browser-page))
      romacs-browser-page
    (seq-find #'romacs-browser-adblock--live-page-p (romacs-browser-pages))))

(defun romacs-browser-adblock--config-params ()
  "Build the JSON-serializable plist for `Romacs.adblock.configure'."
  (let ((params (list :enabled (if romacs-browser-adblock-enabled t :false)
                      :lists (vconcat romacs-browser-adblock-lists)
                      :disabledSites (vconcat romacs-browser-adblock-disabled-sites)
                      :refreshSeconds romacs-browser-adblock-refresh-interval))
        (resources (romacs-browser-adblock--resources-file)))
    (when romacs-browser-adblock-cache-directory
      (setq params (plist-put params :cacheDir (expand-file-name romacs-browser-adblock-cache-directory))))
    (when resources
      (setq params (plist-put params :resourcesPath resources)))
    params))

(defun romacs-browser-adblock--config ()
  "What the browser helper is to have: (GENERATION . JSON), GENERATION
naming the helper as `romacs-browser-status' does."
  (cons (plist-get (romacs-browser-status) :generation)
        (romacs-browser-json (romacs-browser-adblock--config-params))))

;;;###autoload
(defun romacs-browser-adblock-configure (page &optional wait)
  "Give the helper of PAGE the options unless it has them.
With WAIT, wait until it took them.  Else the call goes right behind
PAGE's open, so a new helper has them before the page starts to load."
  (let ((config (romacs-browser-adblock--config)))
    (when (eq (romacs-browser-adblock--config-step 'configure config romacs-browser-adblock--sent) 'send)
      ;; Noted first: options changed during a wait are noted over these.
      (setq romacs-browser-adblock--sent config)
      (condition-case err
          (romacs-browser--call page "Romacs.adblock.configure" (cdr config) (if wait 5 0))
        ;; Out of time at once, the call is on its way.
        (error (when wait
                 (when (eq (romacs-browser-adblock--config-step 'failed config romacs-browser-adblock--sent)
                           'rollback)
                   (setq romacs-browser-adblock--sent nil))
                 (signal (car err) (cdr err))))))))

;; A launch runs this: a session need not have loaded this file.
;;;###autoload
(add-hook 'romacs-browser-opened-functions #'romacs-browser-adblock-configure)

(defun romacs-browser-adblock--sync (&optional page)
  "Give the helper the current options through PAGE, or any live page.
Wait until it took them, unless it still starts.  With no live page the
next one opened brings them, as it does after a call that failed."
  (when-let* ((target (or page (romacs-browser-adblock--any-live-page))))
    (romacs-browser-adblock-configure target (not (plist-get (romacs-browser-status) :starting)))))

(defun romacs-browser-adblock--refresh-badge (_)
  "Ask for this buffer's page's adblock status and show it in the mode line."
  (when-let* ((page romacs-browser-page)
              (status (ignore-errors
                        (romacs-browser-call page "Romacs.adblock.status" (list :page page) 2)))
              ;; A dead page can keep its ID while the call waits.
              (state (ignore-errors (romacs-browser-page-state page)))
              ((eq (romacs-browser-adblock--status-step 'reply page romacs-browser-page state) 'publish)))
    (setq romacs-browser-adblock--page-status status)
    (force-mode-line-update)))

(defun romacs-browser-adblock--on-event (page type _plist)
  "Keep the mode line's badge up to date with this buffer's page's event TYPE."
  (pcase (romacs-browser-adblock--status-step type page romacs-browser-page)
    ('clear
     (setq romacs-browser-adblock--page-status nil))
    ('defer
     (romacs-browser--after-batch #'romacs-browser-adblock--refresh-badge))))

(defun romacs-browser-adblock--badge ()
  "Return the mode-line adblock badge string for this browser buffer."
  (let ((st romacs-browser-adblock--page-status))
    (if (null st)
        ""
      (if (or (not (plist-get st :enabled)) (plist-get st :siteDisabled))
          (propertize " Ad:off" 'face 'romacs-browser-adblock-off)
        (let ((blocked (or (plist-get st :blocked) 0)))
          (propertize (if (> blocked 0) (format " Ad:%d" blocked) " Ad")
                      'face 'romacs-browser-adblock-badge))))))

(defun romacs-browser-adblock--site-matches-p (host entry)
  "Return non-nil when HOST matches disabled-site ENTRY exactly or as a subdomain."
  (let ((h (romacs-browser-adblock--normalize-host host))
        (e (romacs-browser-adblock--normalize-host entry)))
    (and (not (string-empty-p h))
         (not (string-empty-p e))
         (or (equal h e)
             (string-suffix-p (concat "." e) h)))))

(defun romacs-browser-adblock--host-disabled-p (host)
  "Return non-nil when HOST matches any exact or parent entry in disabled sites."
  (seq-some (lambda (entry) (romacs-browser-adblock--site-matches-p host entry))
            romacs-browser-adblock-disabled-sites))

(defun romacs-browser-toggle-adblock ()
  "Toggle ad blocking for the current host, sync, and reload.
Private pages cannot change the shared list of sites."
  (interactive nil romacs-browser-mode)
  (when romacs-browser-private-p
    (user-error "Cannot change site blocking on a private page"))
  (let* ((page (romacs-browser--page))
         (url (plist-get (romacs-browser-page-state page) :url))
         (host (romacs-browser-adblock--host url)))
    (unless host (user-error "No web host on this page"))
    (let ((disabling (not (romacs-browser-adblock--host-disabled-p host))))
      (setq romacs-browser-adblock-disabled-sites
            (if disabling
                (cons host romacs-browser-adblock-disabled-sites)
              (seq-remove (lambda (entry)
                            (romacs-browser-adblock--site-matches-p host entry))
                          romacs-browser-adblock-disabled-sites)))
      (romacs-browser-adblock--sync page)
      (romacs-browser--go page 'reload)
      (message "%s"
               (propertize (format "Ad blocking %s for %s"
                                   (if disabling "disabled" "enabled") host)
                           'face (if disabling
                                     'romacs-browser-adblock-off
                                   'romacs-browser-adblock-badge))))))

;;;###autoload
(defun romacs-browser-adblock-update (&optional wait)
  "Refresh adblock filter lists from their configured URLs.
By default queues the refresh in the background without blocking the editor.
With non-nil WAIT, waits for completion and reports the updated rule counts."
  (interactive)
  (let ((page (or (romacs-browser-adblock--any-live-page)
                  (user-error "No live browser page"))))
    (romacs-browser-adblock--sync page)
    (let ((status (romacs-browser-call page "Romacs.adblock.refresh"
                                       (list :wait (if wait t :false))
                                       (if wait 120 5))))
      (message "%s"
               (propertize
                (if wait
                    (format "Adblock updated: %d network, %s, %s"
                            (or (plist-get status :networkRules) 0)
                            (romacs-counted (plist-get status :cosmeticRules) "cosmetic rule")
                            (romacs-counted (plist-get status :resources) "resource"))
                  "Adblock filter list refresh queued in background")
                'face 'romacs-browser-adblock-badge))
      status)))

;;;###autoload
(defun romacs-browser-adblock-status (&optional page)
  "Return the adblock status plist for PAGE, reporting a summary interactively."
  (interactive)
  (let* ((target (or page (romacs-browser-adblock--any-live-page)
                     (user-error "No live browser page")))
         (status (romacs-browser-call target "Romacs.adblock.status" (list :page target) 5)))
    (when (called-interactively-p 'any)
      (let* ((off (or (not (plist-get status :enabled)) (plist-get status :siteDisabled)))
             (label (cond ((not (plist-get status :enabled)) "disabled globally")
                          ((plist-get status :siteDisabled) "disabled on this site")
                          (t "enabled"))))
        (message "%s"
                 (propertize
                  (format "Adblock %s: %d blocked on page (%d network, %s, %s%s)"
                          label
                          (or (plist-get status :blocked) 0)
                          (or (plist-get status :networkRules) 0)
                          (romacs-counted (plist-get status :cosmeticRules) "cosmetic rule")
                          (romacs-counted (plist-get status :resources) "resource")
                          (if (plist-get status :updating) ", updating" ""))
                  'face (if off 'romacs-browser-adblock-off 'romacs-browser-adblock-badge)))))
    status))

(provide 'romacs-browser-adblock)
;;; romacs-browser-adblock.el ends here
