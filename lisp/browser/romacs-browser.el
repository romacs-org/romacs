;;; romacs-browser.el --- Web pages through the browser helper  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; The session's web pages, the low level: open a page, read its state,
;; wait for its load, call the browser's DevTools protocol on it, and hear
;; its events.  One helper process (`romacs-browser', which loads the CEF
;; the system provides) hosts every page; it starts at the first page and
;; runs headless until pages are shown.
;;
;; A page call can park its caller while other turns run.  C-g quits it.
;; The GUI delivers pending events in order, one batch per idle pass.
;; Each batch updates the state of the buffer that owns the page and runs
;; `romacs-browser-page-functions'.
;;
;; What a page asks the user (a script's dialog, files, a permission,
;; HTTP credentials, where a download goes) is a `prompt' event, which
;; the handler in `romacs-browser-event-handlers' answers with
;; `romacs-browser-answer' (romacs-browser-dialogs.el); a download's
;; progress is a `download' event (romacs-browser-downloads.el).  A page
;; a page opens (a popup, a link to a new tab) is its opener's `popup'
;; event, its id past the session's own (romacs-browser-popup.el).  A
;; `mailto:' link the user follows is a `mailto' event, which composes.

;;; Code:

(require 'xdg)
(require 'romacs-browser-lifecycle)

(declare-function romacs-browser--open "prims/browser.rs" (url width height scale hidden plist &optional private))
(declare-function romacs-browser--navigate "prims/browser.rs" (id url))
(declare-function romacs-browser--close "prims/browser.rs" (id))
(declare-function romacs-browser-page-state "prims/browser.rs" (id))
(declare-function romacs-browser--send "prims/browser.rs" (id method params))
(declare-function romacs-browser--take-reply "prims/browser.rs" (ticket))
(declare-function romacs-browser--cancel "prims/browser.rs" (ticket))
(declare-function romacs-browser--call "prims/browser.rs" (id method params &optional timeout))
(declare-function romacs-browser--wait "prims/browser.rs" (id &optional timeout))
(declare-function romacs-browser--take-events "prims/browser.rs" (&optional replies-only))
(declare-function romacs-browser--shutdown "prims/browser.rs" ())
(declare-function romacs-browser--cef-runtime "prims/browser.rs" (dirs))
(declare-function romacs-browser--answer "prims/browser.rs" (prompt ok values))
(declare-function romacs-browser--download "prims/browser.rs" (id action))

(defvar browse-url-mailto-function)
(defvar romacs-pane-header)
(declare-function browse-url-mail "browse-url" (url &optional new-window))

(defgroup romacs-browser nil
  "Web pages in Romacs, through the CEF the system provides."
  :group 'applications
  :prefix "romacs-browser-")

(defcustom romacs-browser-cef-path
  (list "/usr/lib/cef"
        "/usr/lib64/cef"
        "/usr/local/lib/cef"
        (expand-file-name "romacs/cef" (xdg-data-home)))
  "Directories to look for a CEF runtime in, in order.
On macOS, point to `Chromium Embedded Framework.framework', its parent,
or a distribution containing it under `Release/'.  On Linux, use a
directory with `libcef.so' beside `icudtl.dat', or CEF's own `Release/'
and `Resources/' directories.  Includes `$XDG_DATA_HOME/romacs/cef' (falling
back to `~/.local/share/romacs/cef' when unset or relative) for
user-local installs.  The first
whose helper starts is used."
  :type '(repeat directory))

(defcustom romacs-browser-profile-directory (locate-user-emacs-file "browser/")
  "Directory of the browser's persistent profile: cookies, storage, cache.
A session that finds it in use by another uses a temporary profile, as
`--batch' sessions always do."
  :type 'directory)

(defcustom romacs-browser-helper-program nil
  "The browser helper program, or nil for `romacs-browser' beside Romacs."
  :type '(choice (const :tag "Beside Romacs" nil) file))

(defvar romacs-browser-page-functions nil
  "Functions called with (PAGE TYPE PLIST) for each page event.
TYPE is `state' (PLIST is the page's state, as `romacs-browser-page-state'
gives it), `load-finished', `load-failed', `crashed', `dead' or `closed'
\(PLIST is (:status N)), or `start-failed' (PLIST is (:status 0 :message
TEXT), TEXT saying why no browser could start and what to do), or one of
`romacs-browser-event-handlers' types.  They run between commands, with
the buffer that owns PAGE current when it has one.")
(put 'romacs-browser-page-functions 'romacs-lint-hot "on every page event")

(defvar romacs-browser-opened-functions nil
  "Functions called with each page `romacs-browser-open-page' opens,
right behind its open: what they send reaches the helper before the page
starts to load.")

;; A session that opened pages with no browser buffer has not loaded these.
(autoload 'romacs-browser-dialogs-handle "romacs-browser-dialogs")
(autoload 'romacs-browser-dialogs-forget "romacs-browser-dialogs")
(autoload 'romacs-browser-downloads-update "romacs-browser-downloads")
(autoload 'romacs-browser-popup-open "romacs-browser-popup")
(autoload 'romacs-browser-menu-handle "romacs-browser-menu")

(defvar romacs-browser-event-handlers
  '((prompt . romacs-browser-dialogs-handle)
    (prompt-gone . romacs-browser-dialogs-forget)
    (download . romacs-browser-downloads-update)
    (popup . romacs-browser-popup-open)
    (context-menu . romacs-browser-menu-handle)
    (mailto . romacs-browser-mailto))
  "The function that handles each page event type that needs an answer
or a record, called with (PAGE PLIST) before
`romacs-browser-page-functions' run.  A `prompt' (PLIST (:prompt N :type
TYPE ...)) waits for `romacs-browser-answer'; a `prompt-gone' (PLIST
(:prompt N)) no longer does; a `download' (PLIST (:download N :status
STATUS ...)) is a download's latest change; a `popup' (PLIST (:popup-page
N :url URL :disposition WHERE), with :private t for private pages)
is a page PAGE opened, its id N, which
wants to be shown as WHERE says (romacs-browser-popup.el); a `mailto'
\(PLIST (:url URL)) is a link the user followed in PAGE.")

(defvar romacs-browser--buffers (make-hash-table)
  "The buffer that owns each page by id, or nil while its view closes.")

(defvar-local romacs-browser-clicked nil
  "Targets of the current browser context menu, nil outside that menu.
The plist includes :page, :document, :serial, :link, :raw-link, :image,
:selection, :editable, :edit-flags, :misspelling and :suggestions.
A target over 1 MiB is empty and its name is in :omitted.")

(defvar-local romacs-browser-private-p nil
  "Non-nil in a browser buffer whose pages use private storage.")

(defvar-local romacs-browser-page nil
  "The page this buffer shows, or nil.")

(defvar-local romacs-browser-state nil
  "This buffer's page's state as its last event gave it.")

(defun romacs-browser--make-private ()
  "Keep this browser buffer out of desktop and restart before attaching its page."
  (setq-local romacs-browser-private-p t
              desktop-save-buffer nil
              warm-restart-left-out "Private browser page")
  (when (eq (bound-and-true-p romacs-pane-header) 'auto)
    (setq-local romacs-pane-header 'embed))
  (rename-buffer "*web: Private*" t))

(defun romacs-browser-cef-runtime ()
  "The directory of the CEF runtime a start would try first: the first of
`romacs-browser-cef-path' that holds one, or nil.  Starts no helper."
  (romacs-browser--cef-runtime (mapcar #'expand-file-name romacs-browser-cef-path)))

(defun romacs-browser--open-plist ()
  "The options `romacs-browser--open' starts the helper with.
A `--batch' session uses a temporary profile."
  (list :cef-path (mapcar #'expand-file-name romacs-browser-cef-path)
        :profile (unless noninteractive (expand-file-name romacs-browser-profile-directory))
        :helper (and romacs-browser-helper-program (expand-file-name romacs-browser-helper-program))))

;;;###autoload
(defun romacs-browser-open-page (url &optional buffer width height scale on-open)
  "Open URL in a new page owned by BUFFER, and return the page's id.
The page is WIDTH x HEIGHT device pixels (1280 x 800 by default) at
SCALE device pixels per CSS pixel (1 by default).  BUFFER, when non-nil,
gets the page's state as it changes and selects private storage when
its `romacs-browser-private-p' is set.  ON-OPEN, when non-nil, is called
with the new page id before `romacs-browser-opened-functions'.  Returns
at once: the first page starts the browser in the background.  When no
browser can start, the page is dead and its `start-failed' event says
what to do."
  (let* ((private (and buffer (buffer-local-value 'romacs-browser-private-p buffer)))
         (page (apply #'romacs-browser--open url (or width 1280) (or height 800) (or scale 1.0) nil
                      (romacs-browser--open-plist) (and private '(t)))))
    (when buffer (romacs-browser-own-page page buffer))
    (when on-open (funcall on-open page))
    (run-hook-wrapped 'romacs-browser-opened-functions
                      (lambda (function)
                        ;; One function's failure is said, and the rest still run.
                        (condition-case err (funcall function page)
                          (error (message "Page %s not set up by %s: %s" page function (error-message-string err))))
                        nil))
    page))

(defun romacs-browser-own-page (page buffer)
  "Make BUFFER the owner of PAGE so it gets the page's state as it changes.
A nil BUFFER releases the owner while its view closes."
  (puthash page buffer romacs-browser--buffers)
  (when buffer (with-current-buffer buffer (setq romacs-browser-page page))))

(defun romacs-browser-page-buffer (page)
  "The live buffer that owns PAGE, or nil."
  (let ((buffer (gethash page romacs-browser--buffers)))
    (and (buffer-live-p buffer) buffer)))

(defun romacs-browser--private-page-p (page)
  "Whether PAGE belongs to a private browser buffer."
  (when-let* ((owner (romacs-browser-page-buffer page)))
    (buffer-local-value 'romacs-browser-private-p owner)))

(defun romacs-browser--released-page-p (page)
  "Whether PAGE had an owner that has died or released it."
  (let ((owner (gethash page romacs-browser--buffers 'unowned)))
    (and (not (eq owner 'unowned)) (not (buffer-live-p owner)))))

(defun romacs-browser-pages ()
  "The pages live buffers own, by id."
  (let ((pages nil))
    (maphash (lambda (page buffer) (when (buffer-live-p buffer) (push page pages))) romacs-browser--buffers)
    (sort pages #'<)))

(defun romacs-browser-navigate (page url)
  "Load URL in PAGE."
  (romacs-browser--navigate page url))

(defun romacs-browser-close-page (page)
  "Close PAGE; its `closed' event follows, and the page is forgotten.
A dead page keeps its last state until it is closed."
  (romacs-browser--close page))

(defun romacs-browser-wait-load (page &optional timeout)
  "Wait until PAGE's current load ends, and return its state.
The current load is the last the session asked for (an open, a
navigation, a move in history); a load the page starts itself, as a
click on a link does, is not awaited: its events say when it starts
and ends.  Waits at most TIMEOUT seconds when non-nil; C-g quits the
wait."
  (romacs-browser--wait page timeout))

(defun romacs-browser-load-ended (page &optional state)
  "Return PAGE's STATE if its last session load ended, nil otherwise.
Read STATE now when omitted.  A question wakes `romacs-browser-wait-load'
but cannot by itself end the load."
  (let ((state (or state (ignore-errors (romacs-browser-page-state page)))))
    (and (plist-get state :load-ended) state)))

(defun romacs-browser-answer (prompt ok &optional values)
  "Answer PROMPT, a `prompt' event's :prompt: when OK, with VALUES, a list
of strings (a script prompt's text, the files chosen, a user and a
password, a download's path); else cancel or deny it.  Signals an error
when the page no longer waits on it."
  (romacs-browser--answer prompt ok values))

(defun romacs-browser-download-action (id action)
  "Do ACTION, one of `cancel', `pause' or `resume', to download ID."
  (romacs-browser--download id action))

(defun romacs-browser-mailto-p (url)
  "Whether URL is a `mailto:' one, which is composed and never loaded."
  (string-prefix-p "mailto:" url t))

(defun romacs-browser-compose-mail (url)
  "Compose the mail the `mailto:' URL describes in another window, with
`browse-url-mailto-function'.  Nothing is sent."
  (require 'browse-url)
  (funcall (or browse-url-mailto-function #'browse-url-mail) url t))

(defvar romacs-browser-mailto-claim-functions nil
  "Functions called with PAGE and PLIST before composing a selected mail link.
The first non-nil result claims the link and suppresses composition.")

(defun romacs-browser-mailto (page plist)
  "Compose PLIST's mail link on PAGE when selected and unclaimed."
  (let ((url (plist-get plist :url)))
    (when (and (eq (window-buffer) (romacs-browser-page-buffer page))
               (romacs-browser-mailto-p url)
               (not (run-hook-with-args-until-success 'romacs-browser-mailto-claim-functions page plist)))
      (romacs-browser-compose-mail url))))

(defun romacs-browser-json (value)
  "VALUE as JSON text, a multibyte string as the helper and pages take it."
  (decode-coding-string (json-serialize value) 'utf-8))

(defvar romacs-browser-replies-ready-hook nil
  "Hook signalling that deferred callers should check their tickets.")

(defun romacs-browser-send (page method params)
  "Send DevTools METHOD with PARAMS to PAGE and return its ticket.
Take the reply once or cancel.  Check immediately, then after each
`romacs-browser-replies-ready-hook' until the operation times out."
  (romacs-browser--send page method (if params (romacs-browser-json params) "{}")))

(defun romacs-browser-take-reply (ticket)
  "Consume TICKET's raw JSON or signal its browser error, nil if pending."
  (romacs-browser--take-reply ticket))

(defun romacs-browser-cancel (ticket)
  "Discard TICKET's reply even if still to come.  This cannot undo effects."
  (romacs-browser--cancel ticket))

(put 'romacs-browser-call 'romacs-lint-cost '(wait . "waits for the browser's answer"))
(defun romacs-browser-call (page method &optional params timeout)
  "Call the DevTools METHOD on PAGE with PARAMS and return its result.
PARAMS is a plist with keyword keys, or nil; the result is one too.
Waits at most TIMEOUT seconds when non-nil; C-g quits the wait.  Signals
an error with the browser's message when the call fails, and
`romacs-browser-asking' while the page waits for the answer to a question
it asks the user (a `prompt' event's).  The signal carries PAGE, followed
by `not-sent' when a pending question prevented dispatch."
  (let ((json (romacs-browser--call page method
                                    (if params (romacs-browser-json params) "{}")
                                    timeout)))
    (json-parse-string json :object-type 'plist :null-object nil :false-object nil)))

(put 'romacs-browser--user-gesture 'romacs-lint-cost '(wait . "waits for the browser to register input"))
(defun romacs-browser--user-gesture (page timeout)
  "Register user input on PAGE before a script, waiting at most TIMEOUT seconds.
Chromium counts a second scripted download as automatic even with
userGesture set and can block the site.  This buttonless press can
focus the page but sends it no mouse event.  Chromium does not
document this behavior.  If CEF stops counting the press as input,
`romacs-agent-browser-one-download-per-click-on-cef' will fail."
  (romacs-browser-call page "Input.dispatchMouseEvent"
                       '(:type "mousePressed" :button "none" :x -10 :y -10) timeout))

;;;; Isolated worlds

(defvar romacs-browser--worlds (make-hash-table :test #'equal)
  "Pages' isolated worlds: (PAGE . NAME) to (CONTEXT . TOKEN), the
world's execution context id and the token its functions answer to.
While installation is pending, the value is (nil . INSTALLER-COUNT).")

(defun romacs-browser--world-eval (page context expression gesture deadline &optional remote)
  "Evaluate EXPRESSION in PAGE's CONTEXT by DEADLINE, a `float-time', and
return its value, as the user's own act when GESTURE.  Signals an error
with the page's message when it throws.  For REMOTE, return the
object id instead, for the caller to release."
  (when gesture (romacs-browser--user-gesture page (max 0.01 (- deadline (float-time)))))
  (let* ((reply (romacs-browser-call page "Runtime.evaluate"
                                     (append (list :expression expression :contextId context :returnByValue (if remote :false t))
                                             (and gesture '(:userGesture t)))
                                     (max 0.01 (- deadline (float-time)))))
         (thrown (plist-get reply :exceptionDetails)))
    (when thrown
      (error "Page script failed: %s"
             (or (plist-get (plist-get thrown :exception) :description) (plist-get thrown :text))))
    (plist-get (plist-get reply :result) (if remote :objectId :value))))

(defun romacs-browser--world-make (page world deadline)
  "Make WORLD in PAGE's main frame by DEADLINE, and return its (CONTEXT . TOKEN)."
  (pcase-let* ((`(,name ,_global ,script) world)
               (tree (romacs-browser-call page "Page.getFrameTree" nil (max 0.01 (- deadline (float-time)))))
               (frame (plist-get (plist-get (plist-get tree :frameTree) :frame) :id))
               (context (plist-get (romacs-browser-call page "Page.createIsolatedWorld"
                                                        (list :frameId frame :worldName name)
                                                        (max 0.01 (- deadline (float-time))))
                                   :executionContextId)))
    (cons context (romacs-browser--world-eval page context script nil deadline))))

(defun romacs-browser--world-check (key cell &optional event made keep)
  "Reject a late result if KEY's page lost CELL while the call waited.
Return the decision for EVENT and installation result MADE, respecting KEEP."
  (let ((step (romacs-browser--world-step (or event 'reply) cell
                                          (gethash key romacs-browser--worlds) keep made)))
    (when (eq (car step) 'stale)
      (error "Browser page %s lost its isolated world" (car key)))
    step))

(defun romacs-browser--world-install (key world deadline &optional keep)
  "Return KEY's WORLD by DEADLINE.  Overlapping installers share a cell.
The first success fills it.  KEEP requires an already installed world."
  (let* ((cell (gethash key romacs-browser--worlds))
         (step (romacs-browser--world-step 'begin nil cell keep)))
    (pcase (car step)
      ('refuse (error "No world"))
      ('create (setq cell (puthash key (cdr step) romacs-browser--worlds)))
      ('join (setcdr cell (cdr step))))
    (unless (eq (car step) 'reuse)
      (unwind-protect
          (let* ((made (romacs-browser--world-make (car key) world deadline))
                 (result (romacs-browser--world-check key cell 'installed made)))
            (when (eq (car result) 'publish)
              (setcar cell (cadr result))
              (setcdr cell (cddr result))))
        (let ((end (romacs-browser--world-step 'unwind cell (gethash key romacs-browser--worlds))))
          (unless (eq (car end) 'retain)
            (setcdr cell (cdr end))
            (when (eq (car end) 'remove) (remhash key romacs-browser--worlds))))))
    cell))

(defun romacs-browser--world-expression (global token function args)
  "The expression that calls GLOBAL's FUNCTION with ARGS, JSON values, in
the world whose token is TOKEN, and fails in any other."
  (format "(window.%s && %s.token === %s) ? %s.%s(%s) : (() => { throw new Error('No world'); })()"
          global global (romacs-browser-json token) global function (mapconcat #'romacs-browser-json args ",")))

(defun romacs-browser--world-gone-p (err)
  "Whether ERR, a world call's error, says the world is not the page's."
  (string-match-p "No world\\|Cannot find context\\|context was destroyed" (error-message-string err)))

(defun romacs-browser-world-call (page world function args &optional timeout gesture keep remote)
  "Call FUNCTION with ARGS, JSON values, in PAGE's isolated WORLD, and
return its value, in TIMEOUT seconds in all (10 when nil), as the user's
own act when GESTURE.  WORLD is (NAME GLOBAL SCRIPT): SCRIPT installs
`window.GLOBAL', an object with FUNCTION and a `token', once, and
returns the token.  The page's scripts and CSP cannot see or stop it.
A world gone with its document, or in a context that is no longer it
(an id a new process reused), or not made yet, is made first, unless
KEEP: then the call fails.  Any other failure is the call's error.
With REMOTE return a DevTools object id to release with Runtime.releaseObject."
  (let* ((deadline (+ (float-time) (or timeout 10)))
         (key (cons page (car world)))
         (cached (gethash key romacs-browser--worlds))
         (call (lambda (made)
                 (prog1 (romacs-browser--world-eval
                         page (car made) (romacs-browser--world-expression (nth 1 world) (cdr made) function args)
                         gesture deadline remote)
                   (romacs-browser--world-check key made)))))
    (if (not (car cached))
        (funcall call (romacs-browser--world-install key world deadline keep))
      (condition-case err
          (funcall call cached)
        (error
         (unless (and (or keep (romacs-browser--world-gone-p err))
                      (eq (car (romacs-browser--world-check key cached 'lost nil keep)) 'replace))
           (signal (car err) (cdr err)))
         (remhash key romacs-browser--worlds)
         (funcall call (romacs-browser--world-install key world deadline)))))))

(defun romacs-browser-world-forget (page)
  "Forget PAGE's isolated worlds."
  (let ((keys nil))
    (maphash (lambda (key _) (when (eql (car key) page) (push key keys))) romacs-browser--worlds)
    (dolist (key keys) (remhash key romacs-browser--worlds))))

;;;###autoload
(defun romacs-browser-shutdown ()
  "End the browser helper and every page it hosts.
Each page gets a `dead' event; the next page opened starts a new helper."
  (interactive)
  (romacs-browser--shutdown))

(defun romacs-browser--deliver (page type plist)
  "Record PAGE's event TYPE with PLIST in its buffer and run the hook.
TYPE's handler in `romacs-browser-event-handlers' runs first.  A page
with no live buffer only runs `romacs-browser-page-functions'."
  (let ((buffer (gethash page romacs-browser--buffers))
        (handler (alist-get type romacs-browser-event-handlers)))
    (dolist (action (romacs-browser--event-plan type (romacs-browser--released-page-p page)))
      (pcase action
        ('detach (remhash page romacs-browser--buffers))
        ;; The helper may have died before closing a released view.
        ('reclose (when (ignore-errors (romacs-browser-page-state page))
                    (romacs-browser-close-page page)))
        ('forget (romacs-browser-world-forget page))))
    (when handler (funcall handler page plist))
    (if (buffer-live-p buffer)
        (with-current-buffer buffer
          (when (eq type 'state) (setq romacs-browser-state plist))
          (run-hook-with-args 'romacs-browser-page-functions page type plist))
      (run-hook-with-args 'romacs-browser-page-functions page type plist))))

(defvar romacs-browser--dispatching nil
  "Non-nil until the whole current batch has reached the page hooks.")

(defvar romacs-browser-dispatched-hook nil
  "Hook run when a whole batch of events has reached the page hooks.
A function here may wait on a page: newer events are delivered meanwhile.")

(defvar romacs-browser--events nil
  "The events of the current batch not delivered yet.")

(defvar romacs-browser--due nil
  "The calls that wait for the current batch of events to be delivered,
oldest first, each ((BUFFER . FUNCTION) . ARG).")

(defun romacs-browser--after-batch (function &optional arg)
  "Call FUNCTION with ARG in this buffer once the current events are
delivered: a wait on a page amid them would hold up every other page's.
However often one batch asks, it is one call, with ARG if any of them
gave one.  Outside a batch, as when a loaded page is shown, call it now."
  (let ((key (cons (current-buffer) function)))
    (if-let* ((due (assoc key romacs-browser--due)))
        (when arg (setcdr due arg))
      (setq romacs-browser--due (append romacs-browser--due (list (cons key arg))))))
  (romacs-browser--run-due))

(defun romacs-browser--run-due ()
  "Make the calls due, leaving the rest to the end of a newer batch of
events that started while one of them waited."
  (unwind-protect
      (while (and romacs-browser--due (not romacs-browser--dispatching))
        (pcase-let ((`((,buffer . ,function) . ,arg) (pop romacs-browser--due)))
          (when (buffer-live-p buffer)
            (with-current-buffer buffer (funcall function arg)))))
    ;; A quit gives up the call that waited, not the others.
    (when (and romacs-browser--due (not romacs-browser--dispatching))
      (run-at-time 0 nil #'romacs-browser--run-due))))

(add-hook 'romacs-browser-dispatched-hook #'romacs-browser--run-due)

(defun romacs--browser-dispatch ()
  "Deliver pending events in order and return non-nil if any ran.
A hook can park.  Leave newer events queued until this batch ends.  After
one that delivered any, run `romacs-browser-dispatched-hook'.  A quit
gives up the event being delivered; the rest follow from a timer."
  (if romacs-browser--dispatching
      (romacs-browser--receive t)
    ;; A dynamic binding would be swapped out when the turn parks.
    (setq romacs-browser--dispatching t)
    (let ((delivered 'quit))
      (unwind-protect (setq delivered (romacs-browser--deliver-batch))
        (setq romacs-browser--dispatching nil)
        (when (eq delivered 'quit) (run-at-time 0 nil #'romacs--browser-dispatch)))
      (when (or delivered romacs-browser--due)
        (run-hooks 'romacs-browser-dispatched-hook)
        t))))

(defun romacs-browser--receive (&optional replies-only)
  "Wake ticket owners now, including while a page handler is parked.
With REPLIES-ONLY leave page events coalescing for the next batch."
  (let* ((batch (if replies-only (romacs-browser--take-events t) (romacs-browser--take-events)))
         (ready (eq (cadar batch) 'reply-ready)))
    (unless replies-only
      (setq romacs-browser--events (append romacs-browser--events (if ready (cdr batch) batch))))
    (when ready (run-hooks 'romacs-browser-replies-ready-hook))
    ready))

(defun romacs-browser--deliver-batch ()
  "Deliver one batch of events from the browser helper, after those a
quit left: whether there were any."
  (romacs-browser--receive)
  (when romacs-browser--events
    (while-let ((event (pop romacs-browser--events)))
      ;; One event's failure (a page closed meanwhile) is said, and the
      ;; rest are still delivered.
      (condition-case err
          (romacs-browser--deliver (car event) (cadr event) (cddr event))
        (error (message "Browser event %s of page %s: %s"
                        (cadr event) (car event) (error-message-string err)))))
    t))

(provide 'romacs-browser)
;;; romacs-browser.el ends here
