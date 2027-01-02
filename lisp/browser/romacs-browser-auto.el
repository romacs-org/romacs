;;; romacs-browser-auto.el --- Browser automation engine  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Browser automation over the user's browser profile and tabs: hidden-page
;; lifecycle and idle reaper, popup claiming, dialog and download handling,
;; named previews, wait-for-match snapshots, and structured element acts.
;; Waits and settle decisions live in `romacs-browser-wait.el' and
;; `romacs-browser-settle.el'; DevTools ticket calls live in
;; `romacs-browser-cdp.el'.

;;; Code:

(require 'cl-lib)
(require 'romacs-rpc)
(require 'romacs-browser-keys)
(require 'romacs-browser-settle)
(require 'romacs-browser-wait)

(declare-function romacs-browser-reopen "romacs-browser-mode" (&optional url on-open))
(declare-function romacs-browser-open-page "romacs-browser" (url &optional buffer width height scale on-open))
(declare-function romacs-browser-own-page "romacs-browser" (page buffer))
(declare-function romacs-browser-close-page "romacs-browser" (page))
(declare-function romacs-browser-call "romacs-browser" (page method &optional params timeout))
(declare-function romacs-browser-answer "romacs-browser" (prompt ok &optional values))
(declare-function romacs-browser-page-buffer "romacs-browser" (page))
(declare-function romacs-browser-pages "romacs-browser" ())
(declare-function romacs-browser--hidden "prims/browser.rs" (id flag))
(declare-function romacs-browser-read "romacs-browser-read" (page options &optional timeout))
(declare-function romacs-browser-read-upload "romacs-browser-read" (page ref files))
(declare-function romacs-browser-read-act "romacs-browser-read" (page ref action &optional value))
(declare-function romacs-browser-read-ready "romacs-browser-read" (page ref keys))
(declare-function romacs-browser-read-state "romacs-browser-read" (page ref))
(declare-function romacs-browser-url-from-input "romacs-browser-url" (input))
(declare-function romacs-browser-show-page-in-buffer "romacs-browser-show" (buffer))
(declare-function romacs-browser-downloads-destination "romacs-browser-downloads" (plist))
(declare-function romacs-browser-downloads-quietly "romacs-browser-downloads" (id))
(declare-function romacs-browser-downloads-release "romacs-browser-downloads" (id))
(declare-function romacs-mcp-deferred-retime "romacs-mcp-peer" (deadline))
(declare-function romacs-mcp-deferred-wake "romacs-mcp-peer" ())
(declare-function romacs-mcp-call-wanted-function "romacs-mcp-peer" ())
(defvar romacs-browser-page)
(defvar romacs-browser-popup-p)
(defvar romacs-browser-download-prompt)

(define-obsolete-variable-alias 'romacs-agent-browser-idle-close 'romacs-browser-auto-idle-close "0.4.0")
(defcustom romacs-browser-auto-idle-close 1800
  "Seconds a hidden automated page, never shown, may go unused before it closes."
  :type 'natnum :group 'romacs-browser)

(defconst romacs-browser-auto--hidden-questions
  '(alert confirm prompt before-unload file permission auth download)
  "The questions a hidden automated page answers itself.")

(defvar romacs-browser-auto--previews (make-hash-table)
  "Named previews by page id, scoped by the page owner.")

(defvar romacs-browser-auto--owners (make-hash-table)
  "The pages automated callers opened, shown or not, and the pages those opened:
page id to its owner.")

(defvar romacs-browser-auto--downloads (make-hash-table)
  "The running downloads automated answers told: download id to t.")

(defvar romacs-browser-auto--timer nil
  "The timer that closes unused hidden automated pages, while there are any.")

;;;; Pages, lifecycle and hooks

(defun romacs-browser-auto-buffer (page)
  "The live buffer that owns PAGE, or nil."
  (romacs-browser-page-buffer page))

(defun romacs-browser-auto-seen ()
  "The pages the windows show, the one the user works in first."
  (let ((selected (if (minibuffer-window-active-p (selected-window)) (minibuffer-selected-window) (selected-window))))
    (delete-dups
     (cl-loop for window in (cons selected (cl-mapcan (lambda (frame) (window-list frame 'no-minibuffer))
                                                      (cons (selected-frame) (visible-frame-list))))
              for page = (and (window-live-p window) (buffer-local-value 'romacs-browser-page (window-buffer window)))
              when (and page (romacs-browser-auto-buffer page)) collect page))))

(defun romacs-browser-auto-page (named &optional dead)
  "Resolve page NAMED, or the one the user looks at; a dead one only when DEAD."
  (require 'romacs-browser-read)
  (let* ((page (or named (car (romacs-browser-auto-seen))
                   (user-error "The user is looking at no web page; give a page (browser_pages lists them)")))
         (state (and (romacs-browser-auto-buffer page) (romacs-browser-wait-state page))))
    (cond ((null state) (user-error "No page %s; browser_pages lists them" page))
          ((and (plist-get state :dead) (not dead))
           (user-error "Page %s is dead: its browser ended or it crashed; close it, or open it again" page)))
    (when-let* ((kept (gethash page romacs-browser-wait--opened))) (setcdr kept (float-time)))
    page))

(defun romacs-browser-auto-keep (page buffer owner)
  "Keep OWNER's hidden PAGE until BUFFER dies or the idle limit passes."
  (with-current-buffer buffer
    (add-hook 'kill-buffer-hook (lambda () (ignore-errors (romacs-browser-close-page page))) nil t))
  (romacs-browser-wait-set-hidden page buffer)
  (puthash page owner romacs-browser-auto--owners)
  (unless (timerp romacs-browser-auto--timer)
    (setq romacs-browser-auto--timer (run-with-timer 60 60 #'romacs-browser-auto-reap))))

(defun romacs-browser-auto-forget (page)
  "Forget automated page PAGE, and kill its hidden buffer."
  (remhash page romacs-browser-auto--previews)
  (remhash page romacs-browser-auto--owners)
  (remhash page romacs-browser-wait--late)
  (remhash page romacs-browser-wait--last)
  (when-let* ((kept (gethash page romacs-browser-wait--opened)))
    (romacs-browser-wait-set-hidden page nil)
    (when (buffer-live-p (car kept)) (kill-buffer (car kept)))))

(defun romacs-browser-auto-reap ()
  "Close hidden pages unused for `romacs-browser-auto-idle-close' seconds,
and forget those whose buffer is gone."
  (let ((opened nil))
    (maphash (lambda (page kept) (push (cons page (if (buffer-live-p (car kept)) (cdr kept) 0)) opened))
             romacs-browser-wait--opened)
    (mapc #'romacs-browser-auto-forget
          (romacs-browser-settle-idle opened (float-time) romacs-browser-auto-idle-close)))
  (when (zerop (hash-table-count romacs-browser-wait--opened))
    (cancel-timer romacs-browser-auto--timer)
    (setq romacs-browser-auto--timer nil)))

(defun romacs-browser-auto-reset ()
  "Clear automation tables, active watches and the idle reaper timer."
  (dolist (table (list romacs-browser-wait--late romacs-browser-wait--last romacs-browser-wait--opened
                       romacs-browser-auto--previews romacs-browser-auto--owners romacs-browser-auto--downloads))
    (clrhash table))
  (setq romacs-browser-wait--watches nil)
  (when (timerp romacs-browser-auto--timer)
    (cancel-timer romacs-browser-auto--timer)
    (setq romacs-browser-auto--timer nil)))

(defun romacs-browser-auto-claim-popup (opener plist)
  "Keep the page OPENER opened, PLIST's :popup-page, hidden as OPENER is
when OPENER is a hidden automated page: its buffer, else nil.  A dead
one is kept too, for browser_pages to say so."
  (let* ((page (plist-get plist :popup-page))
         (state (romacs-browser-wait-state page)))
    (when (and state (gethash opener romacs-browser-wait--opened))
      (let ((buffer (generate-new-buffer " *agent web*")))
        (with-current-buffer buffer (setq-local romacs-browser-popup-p t))
        (romacs-browser-own-page page buffer)
        (romacs-browser-auto-keep page buffer (gethash opener romacs-browser-auto--owners))
        (unless (plist-get state :dead) (romacs-browser--hidden page nil))
        buffer))))

(defun romacs-browser-auto-answers-p (page plist)
  "Whether PAGE answers its question PLIST itself: a hidden automated
page does, a download's where it goes too."
  (and (gethash page romacs-browser-wait--opened)
       (memq (plist-get plist :type) romacs-browser-auto--hidden-questions)
       t))

(defun romacs-browser-auto-save-download (page plist watch)
  "Save PAGE's download PLIST quietly, marking WATCH, or tell why it was refused."
  (require 'romacs-browser-downloads)
  (let ((id (plist-get plist :download))
        (prompt (plist-get plist :prompt)))
    (romacs-browser-downloads-quietly id)
    (condition-case err
        (let ((file (let ((romacs-browser-download-prompt nil)) (romacs-browser-downloads-destination plist))))
          (romacs-browser-answer prompt t (list file))
          (when watch (romacs-browser-wait-put watch :requested t)))
      ((error quit)
       (when watch (romacs-browser-wait-put watch :requested nil))
       (condition-case nil
           (romacs-browser-answer prompt nil)
         ((error quit) (romacs-browser-downloads-release id)))
       (romacs-browser-wait-tell page :questions (concat "Download refused: " (error-message-string err)))))))

(defun romacs-browser-auto-claim-question (page plist)
  "Answer a hidden PAGE's question PLIST.  Only an act that has sent
input may accept its dialogs.  Downloads have their own policy."
  (when (romacs-browser-auto-answers-p page plist)
    (let* ((watch (romacs-browser-wait-owner page))
           (w (cdr watch)) (act (eq (plist-get w :kind) 'act))
           (old (and act (not (eq (plist-get w :input) 'sent)))))
      (if (eq (plist-get plist :type) 'download)
          (romacs-browser-auto-save-download page plist watch)
        (let* ((ok (romacs-browser-settle-question-answer plist (if old "dismiss" (plist-get w :question))))
               (text (or (plist-get w :answer-text) (plist-get plist :default) ""))
               (line (romacs-browser-settle-question-line plist ok text)))
          (ignore-errors
            (romacs-browser-answer (plist-get plist :prompt) ok
                                   (and ok (eq (plist-get plist :type) 'prompt) (list text))))
          (if old
              (progn
                (romacs-browser-wait-later page nil (concat "before this act: " line))
                (when (plist-get w :retry) (romacs-browser-wait-put watch :input 'ready)))
            (romacs-browser-wait-tell page :questions line)
            (when act
              (romacs-browser-wait-put watch :until-start
                                       (min (or (plist-get w :until-start) most-positive-fixnum)
                                            (+ (float-time) romacs-browser-settle-answered-start)))))))
      (when (and watch (fboundp 'romacs-mcp-deferred-wake)) (romacs-mcp-deferred-wake))
      t)))

(defun romacs-browser-auto-hear (page type plist)
  "Tell the current owner of PAGE its event TYPE with PLIST; forget it once closed.
Report popups and the first path of each download on an owned page or
a watched page.  Forget the download id when the download ends."
  (when (eq type 'closed) (romacs-browser-auto-forget page))
  (let* ((told (or (gethash page romacs-browser-auto--owners) (romacs-browser-wait-owner page)))
         (id (plist-get plist :download))
         (started (and (eq type 'download) (not (member (plist-get plist :path) '(nil "")))
                       (not (gethash id romacs-browser-auto--downloads)))))
    (when told
      (pcase type
        ('popup (let ((opened (cons (plist-get plist :popup-page) (plist-get plist :url))))
                  (romacs-browser-wait-tell page :opened opened (format "opened page %s %s" (car opened)
                                                                        (romacs-browser-settle-clip-url (cdr opened))))))
        ('mailto (let ((url (romacs-browser-settle-clip-url (plist-get plist :url))))
                   (romacs-browser-wait-tell page :mailto url (concat "mail link: " url))))
        ('download (when started
                     (puthash id t romacs-browser-auto--downloads)
                     (let ((file (plist-get plist :path)))
                       (romacs-browser-wait-tell page :downloads file (format "download: %s" file)))))))
    (when (and (eq type 'download) (memq (plist-get plist :status) '(complete canceled interrupted)))
      (remhash id romacs-browser-auto--downloads))
    (unless (or (and (eq type 'prompt) (romacs-browser-auto-answers-p page plist))
                (and (eq type 'download) (not started)))
      (when-let* ((watch (romacs-browser-wait-owner page)))
        (setcdr watch (romacs-browser-settle-heard (cdr watch) type plist)))
      (when (and (assq page romacs-browser-wait--watches) (fboundp 'romacs-mcp-deferred-wake))
        (romacs-mcp-deferred-wake)))))

(defun romacs-browser-auto-claim-mail (page _plist)
  "Claim a mail link on PAGE while a watch acts there or navigates it."
  (plist-get (cdr (romacs-browser-wait-owner page)) :claim-mail))

(defun romacs-browser-auto-listen ()
  "Hear page events, keep hidden popups hidden, and answer hidden questions."
  (add-hook 'romacs-browser-page-functions #'romacs-browser-auto-hear)
  (add-hook 'romacs-browser-mailto-claim-functions #'romacs-browser-auto-claim-mail)
  (add-hook 'romacs-browser-popup-claim-functions #'romacs-browser-auto-claim-popup)
  (add-hook 'romacs-browser-dialogs-claim-functions #'romacs-browser-auto-claim-question))

(defun romacs-browser-auto-show (page)
  "Show PAGE in a browser buffer beside the user's window, keeping its refs."
  (require 'romacs-browser-show)
  (when (romacs-browser-show-page-in-buffer (romacs-browser-auto-buffer page))
    (romacs-browser-wait-set-hidden page nil)))

;;;; Previews, open, list, snapshot, navigate and close

(defun romacs-browser-auto-preview (name owner)
  "Find OWNER's preview NAME while its buffer still owns it."
  (when name
    (unless (and (stringp name) (string-match-p "[^[:space:]]" name))
      (user-error "Give preview a nonempty name"))
    (cl-loop for page being the hash-keys of romacs-browser-auto--previews using (hash-values label)
             when (and (equal name label) (equal owner (gethash page romacs-browser-auto--owners))
                       (when-let* ((buffer (romacs-browser-auto-buffer page)))
                         (eq page (buffer-local-value 'romacs-browser-page buffer))))
             return page)))

(defun romacs-browser-auto--create (url-input read name owner show dead)
  "Open URL-INPUT with READ for OWNER, replacing DEAD in place if shown."
  (let* ((url (romacs-browser-url-from-input url-input))
         ;; A reopened preview no window shows stays outside hidden pages and asks the user, like a buried live one.
         (reuse (and dead (not (gethash dead romacs-browser-wait--opened)) (romacs-browser-auto-buffer dead)))
         (buffer (or reuse (generate-new-buffer " *agent web*")))
         (inhibit-quit t) watch page)
    (romacs-browser-auto-listen)
    (unwind-protect
        (let ((setup (lambda (id)
                       (setq watch (romacs-browser-wait-watch id 'session nil :read read :label "browser_open"
                                                              :new-document (romacs-browser-settle-new-document-p url nil)))
                       (when name (puthash id name romacs-browser-auto--previews))
                       (if reuse (puthash id owner romacs-browser-auto--owners)
                         (romacs-browser-auto-keep id buffer owner))
                       (when dead (romacs-browser-auto-forget dead)))))
          (setq page (if reuse (with-current-buffer buffer (romacs-browser-reopen url setup))
                       (romacs-browser-open-page url buffer nil nil nil setup))))
      (unless page
        (when watch (romacs-browser-wait-unwatch watch))
        (unless reuse (kill-buffer buffer))))
    (romacs-browser-wait-run watch (and show (lambda () (romacs-browser-auto-show page))))))

(defun romacs-browser-auto-open (url read &optional name owner show)
  "Open or update a page at URL with READ options, optional preview NAME, OWNER and SHOW."
  (require 'romacs-browser-read)
  (require 'romacs-browser-url)
  (let* ((page (romacs-browser-auto-preview name owner))
         (state (and page (romacs-browser-wait-state page))))
    (if (and state (not (plist-get state :dead)))
        (romacs-browser-auto-navigate (romacs-browser-auto-page page) url nil read name show)
      (romacs-browser-auto--create url read name owner show (and state page)))))

(defun romacs-browser-auto-pages (&optional caller)
  "Describe all open browser pages, marking those owned by CALLER as mine."
  (require 'romacs-browser)
  (let ((seen (romacs-browser-auto-seen)))
    (romacs-rpc-object
     "pages" (vconcat (cl-loop for page in (romacs-browser-pages)
                               for state = (romacs-browser-wait-state page)
                               when state collect
                               (romacs-rpc-object
                                "page" page "url" (romacs-browser-settle-clip-url (plist-get state :url))
                                "title" (plist-get state :title)
                                "shown" (romacs-browser-wait-shown (memq page seen) state)
                                "hidden" (if (gethash page romacs-browser-wait--opened) t :false)
                                "mine" (if (equal (gethash page romacs-browser-auto--owners 'nobody) caller) t :false)
                                "dead" (if (plist-get state :dead) t :false)))))))

(defun romacs-browser-auto--snapshot-answer (page result wanted)
  "Return PAGE's RESULT with late events only if still WANTED."
  (let ((answer (romacs-browser-settle-read-object page (romacs-browser-wait-state page) result))
        (earlier (and (or (not wanted) (funcall wanted)) (romacs-browser-wait-take-late page))))
    (when earlier (puthash "earlier" (string-join earlier "\n") answer))
    answer))

(defun romacs-browser-auto-await-match (page read ms &optional caller)
  "Defer PAGE's READ for CALLER, retrying a find for up to MS milliseconds."
  (let* ((next (float-time)) (end (+ next (if (zerop ms) 10 (/ ms 1000.0))))
         (wanted (and (fboundp 'romacs-mcp-call-wanted-function) (romacs-mcp-call-wanted-function))) last)
    (romacs-browser-wait-after-acts
     (list page) end
     (lambda ()
       (if (zerop ms)
           (let ((result (condition-case nil
                             (romacs-browser-read page read (max 0.001 (- end (float-time))))
                           (romacs-browser-asking
                            (list :error (or (romacs-browser-wait-question-note page)
                                             "A page question interrupted the read. Try browser_snapshot."))))))
             (list (romacs-browser-auto--snapshot-answer page result wanted)))
         (let* ((now (float-time)) (gone (romacs-browser-settle-terminal nil (romacs-browser-wait-state page))))
           (when (or gone (>= now next))
             (let* ((timeout (romacs-browser-settle-look-time end now romacs-browser-settle-read-seconds))
                    (result (unless gone (romacs-browser-wait-attempt #'romacs-browser-read page read timeout))))
               (setq gone (romacs-browser-settle-terminal nil (romacs-browser-wait-state page)))
               (when (and (consp result) (keywordp (car result))) (setq last result))
               (pcase (romacs-browser-settle-match-step result last gone end (float-time) now)
                 (`(finish ,value) (list (romacs-browser-auto--snapshot-answer page value wanted)))
                 (`(failed ,type . ,args) (signal type args))
                 (`(retry ,at) (setq next at) (romacs-mcp-deferred-retime at) nil)))))))
     nil nil caller)))

(defun romacs-browser-auto-navigate (page url go read &optional preview show)
  "Navigate PAGE to URL or GO with READ options, optional PREVIEW and SHOW."
  (require 'romacs-browser-url)
  (let ((target (progn (romacs-browser-wait-check-move url go nil)
                       (and url (romacs-browser-url-from-input url)))))
    (romacs-browser-auto-listen)
    (romacs-browser-wait-admit
     page 'session (lambda (watch)
                     (when show (romacs-browser-auto-show page))
                     (romacs-browser-wait-move watch target go preview))
     :read read :label (format "browser_navigate %s" (or (romacs-browser-settle-clip-url target) go)))))

(defun romacs-browser-auto-show-page (page &optional caller)
  "Show PAGE beside the user's window after CALLER's earlier acts."
  (romacs-browser-wait-after-acts
   (list page) nil
   (lambda ()
     (romacs-browser-auto-show page)
     (list (romacs-browser-wait-answer-object
            page (romacs-browser-wait-state page) (romacs-browser-wait-head page) nil nil nil nil)))
   nil nil caller))

(defun romacs-browser-auto-close (pages many &optional caller)
  "Close PAGES after CALLER's earlier acts; MANY reports the pages vector."
  (romacs-browser-wait-after-acts
   pages nil
   (lambda ()
     (dolist (page pages)
       (when-let* ((buffer (romacs-browser-auto-buffer page))) (kill-buffer buffer))
       (romacs-browser-auto-forget page))
     (list (if many
               (romacs-rpc-object "pages" (vconcat pages) "closed" t)
             (romacs-rpc-object "page" (car pages) "closed" t))))
   nil (null (cdr pages)) caller))

;;;; Acting on elements

(defun romacs-browser-auto--checked (ref did &optional value)
  "Return DID or report why REF refused the act with VALUE."
  (pcase (plist-get did :error)
    ((guard (plist-get did :gone)) (user-error "Element %s is gone: take a new browser_snapshot" ref))
    ("no-focus" (if-let* ((at (plist-get did :focus)))
                    (user-error "Element %s did not take focus. Focus is on %s. %s if intended"
                                ref at (if (plist-get did :nested) "Press without ref" "Use that ref"))
                  (user-error "Element %s did not take focus. Nothing is focused" ref)))
    ((or "disabled" "read-only") (user-error "Element %s is %s" ref (plist-get did :error)))
    ("bad-value" (user-error "Element %s rejected the entry and kept its previous value. Expected %s"
                             ref (plist-get did :format)))
    ("disabled-option" (user-error "Option %s of element %s is disabled" value ref))
    ("no-option" (user-error "Element %s has no option %s: %s" ref value (string-join (plist-get did :options) ", ")))
    ("not-a-checkbox" (user-error "Element %s takes text, not true or false" ref))
    ('nil did)
    (_ (user-error "Element %s is no field to fill" ref))))

(defun romacs-browser-auto--act-on (page ref action &optional value)
  "Do ACTION on PAGE's REF with VALUE."
  (romacs-browser-auto--checked ref (romacs-browser-read-act page ref action value) value))

(defun romacs-browser-auto--ready (page ref &optional keys)
  "Check PAGE's REF again just before sending text or KEYS.
The page can still move focus in the milliseconds between this check and input."
  (romacs-browser-auto--checked ref (romacs-browser-read-ready page ref keys)))

(defmacro romacs-browser-auto--after-input (&rest body)
  "A refused call in BODY cannot undo the input already sent in this step."
  `(condition-case problem
       (progn ,@body)
     (romacs-browser-asking
      (signal 'romacs-browser-asking (list (cadr problem) 'partial)))))

(defun romacs-browser-auto--fill-one (page ref value)
  "Set PAGE's field REF to VALUE and return its line."
  (let* ((did (romacs-browser-auto--act-on page ref 'fill value))
         (target (or (plist-get did :ref) ref)))
    (when (plist-get did :type)
      (let ((before (romacs-browser-auto--after-input
                      (plist-get (romacs-browser-auto--ready page target) :line))))
        (romacs-browser-auto--after-input
          (romacs-browser-call page "Input.insertText" (list :text value) 5)
          (setq did (romacs-browser-read-state page target)))
        (when (and (plist-get did :left) (equal (plist-get did :line) before))
          (user-error "Element %s shows no change. Focus moved during input to %s. Check the page before trying again"
                      target (plist-get did :left)))))
    (or (plist-get did :line) (format "%d (gone)" target))))

(defun romacs-browser-auto--press (page press)
  "Send PRESS through DevTools, even on a hidden PAGE."
  (pcase-let ((`(,key ,code ,text ,modifiers) press))
    (romacs-browser-call page "Input.dispatchKeyEvent"
                         (append (list :type (if text "keyDown" "rawKeyDown") :key key
                                       :windowsVirtualKeyCode code :modifiers modifiers)
                                 (and text (list :text text :unmodifiedText text)))
                         5)
    (romacs-browser-auto--after-input
      (romacs-browser-call page "Input.dispatchKeyEvent"
                           (list :type "keyUp" :key key :windowsVirtualKeyCode code :modifiers modifiers) 5))))

(defun romacs-browser-auto--files (action files)
  "Validate FILES before any field changes for ACTION."
  (if (equal action "upload")
      (unless (and (vectorp files) (> (length files) 0)
                   (seq-every-p (lambda (path)
                                  (and (stringp path) (string-prefix-p "/" path) (not (file-remote-p path))
                                       (file-regular-p path) (file-readable-p path)))
                                files))
        (user-error "upload needs files: absolute paths to readable local files"))
    (when files (user-error "files requires action upload")))
  files)

(defun romacs-browser-auto--perform (page action ref text presses files)
  "Act on PAGE by ACTION and REF with TEXT, PRESSES or FILES."
  (pcase action
    ("upload" (romacs-browser-read-upload page ref files)
              (list :note (format "Files selected: %d" (length files))))
    ("click" (romacs-browser-auto--act-on page ref 'click))
    ((or "type" "select") (list :fields (list (romacs-browser-auto--fill-one page ref text))))
    ("press" (romacs-browser-auto--send-keys page ref text presses))))

(defun romacs-browser-auto--send-keys (page ref text presses)
  "Send PRESSES from TEXT to PAGE, focusing REF first when given.
On interruption report only keys whose key-down was never sent."
  (let ((left presses) sent)
    (condition-case problem
        (progn
          (when ref
            (romacs-browser-auto--act-on page ref 'focus)
            (setq sent t)
            (romacs-browser-auto--ready page ref t)
            (setq ref nil))
          (while left
            (when sent (romacs-browser-wait-step-page (romacs-browser-wait-owner page)))
            (romacs-browser-auto--press page (car left))
            (pop left)
            (setq sent t)))
      (romacs-browser-asking
       ;; A refused key-down is still due. A refused key-up is partial.
       (let ((refused (eq (nth 2 problem) 'not-sent)))
         (unless (or ref refused) (pop left))
         (unless (or sent (and left (not refused))) (signal (car problem) (cdr problem)))
         (signal 'romacs-browser-asking
                 (list page 'partial
                       (and left (key-description (vconcat (last (romacs-browser-keys text) (length left))))))))))))

(defun romacs-browser-auto--finish-input (watch fields did left action acted asked keys)
  "Record the outcome of an act on WATCH after input completes or stops."
  (let ((page (car watch)))
    (romacs-browser-wait-put
     watch :routes (plist-get did :routes) :new-document (plist-get did :loads)
     :fields (append (nreverse fields) (plist-get did :fields))
     :requested (if (plist-member (cdr watch) :requested) (plist-get (cdr watch) :requested) (plist-get did :downloads))
     :not-sent (or (eq asked 'not-sent) (and (eq asked 'partial) (not (gethash page romacs-browser-wait--opened))))
     :interrupted (and acted (eq asked 'interrupted) action)
     :note (or (plist-get did :note) (and asked (romacs-browser-settle-stopped-note left action acted asked nil keys)))
     :until-start (min (+ (float-time) (romacs-browser-settle-act-start action did asked))
                       (or (plist-get (cdr watch) :until-start) most-positive-fixnum)))))

(defun romacs-browser-auto--input (watch left action ref text presses files)
  "Fill LEFT then perform ACTION on REF with TEXT, PRESSES and FILES for WATCH."
  (let ((page (car watch)) (steps left) fields did acted asked keys)
    (condition-case problem
        (progn
          (let* ((before (romacs-browser-wait-head page 1)) (state (romacs-browser-wait-state page)))
            (romacs-browser-wait-put watch :before before :note nil :from (plist-get state :url)
                                     :navigations (plist-get state :navigations) :input 'sent))
          (while left
            (push (romacs-browser-auto--fill-one (romacs-browser-wait-step-page watch) (caar left) (cdar left)) fields)
            (pop left))
          (romacs-browser-wait-put watch :since (float-time) :popped nil)
          (when action
            (romacs-browser-wait-put watch :until-start nil)
            (romacs-browser-wait-step-page watch)
            (setq acted t did (romacs-browser-auto--perform page action ref text presses files))))
      (user-error
       (unless fields (signal (car problem) (cdr problem)))
       (user-error "%s. %s" (error-message-string problem)
                   (romacs-browser-settle-stopped-note left action nil nil (seq-take steps (length fields)))))
      (romacs-browser-asking
       (setq asked (or (nth 2 problem) 'interrupted) keys (nth 3 problem))
       (when (and (eq asked 'not-sent) (gethash page romacs-browser-wait--opened))
         (unless fields (romacs-browser-wait-put watch :input 'refused))
         (setq asked 'blocked)))
      (quit
       (unless (plist-get (cdr watch) :note)
         (romacs-browser-wait-put watch :note (romacs-browser-settle-stopped-note left action nil 'quit)))
       (signal 'quit nil)))
    (romacs-browser-auto--finish-input watch fields did left action acted asked keys)))

(defun romacs-browser-auto-act (page left action ref text presses files question read &optional caller)
  "Reserve PAGE for CALLER, fill LEFT and run ACTION, reporting settled effects."
  (romacs-browser-auto-listen)
  (romacs-browser-wait-admit
   page 'act (lambda (watch)
               (romacs-browser-auto--input watch left action ref text presses
                                           (romacs-browser-auto--files action files)))
   :caller caller :question question :answer-text (and (member action '(nil "click")) text)
   :press (equal action "press") :read read
   :label (format "browser_act %s%s" (or action "fill") (if ref (format " %s" ref) ""))))

(provide 'romacs-browser-auto)
;;; romacs-browser-auto.el ends here
