;;; romacs-agent-browser.el --- The web browser for agents  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; MCP tools use the user's browser profile and tabs.  Pages an agent
;; opens and their popups stay hidden until shown.  Hidden pages close
;; after `romacs-agent-browser-idle-close' seconds idle.  Acts answer
;; their dialogs and report downloads saved to the user's destination.
;; See romacs-browser-read.el for page data and element refs, and
;; romacs-agent-browser-wait.el for the timing and contents of answers.
;; The first act or navigation on a page owns its events until it
;; answers, even events caused by user input. Eval and CDP alone leave
;; mail links to the user.

;;; Code:

(require 'cl-lib)
(require 'romacs-mcp)
(require 'romacs-agent-browser-keys)
(require 'romacs-agent-browser-wait)
(require 'romacs-agent-browser-call)

(declare-function romacs-browser-reopen "romacs-browser-mode" (&optional url on-open))
(declare-function romacs-browser-open-page "romacs-browser" (url &optional buffer width height scale on-open))
(declare-function romacs-browser-own-page "romacs-browser" (page buffer))
(declare-function romacs-browser-close-page "romacs-browser" (page))
(declare-function romacs-browser-call "romacs-browser" (page method &optional params timeout))
(declare-function romacs-browser-answer "romacs-browser" (prompt ok &optional values))
(declare-function romacs-browser-page-buffer "romacs-browser" (page))
(declare-function romacs-browser-pages "romacs-browser" ())
(declare-function romacs-browser-page-state "prims/browser.rs" (id))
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
(defvar romacs-browser-page)
(defvar romacs-browser-popup-p)
(defvar romacs-browser-download-prompt)

(defcustom romacs-agent-browser-idle-close 1800
  "Seconds a page an agent opened, and never showed, may go unused before
it closes."
  :type 'natnum :group 'romacs-browser)

(defconst romacs-agent-browser--includes
  '(("both" 3500 . 3000) ("outline" 20000 . 0) ("elements" 7000 . 0) ("text" 0 . 7000))
  "What browser_snapshot gives, the first the default: each with the bytes
of elements or outline and characters of text one call gives at most.")
(defconst romacs-agent-browser--find-budget 3500 "Bytes of matching elements one find gives at most.")
(defconst romacs-agent-browser--match-limit 20 "Text matches one find gives at most.")
(defconst romacs-agent-browser--href-limit 10 "Elements whose link alone has the words one find gives at most.")
(defconst romacs-agent-browser--text-limit 30000 "Characters of text one call gives at most, whatever its limit.")
(defconst romacs-agent-browser--actions '("click" "type" "press" "select" "upload") "What browser_act does.")
(defconst romacs-agent-browser--hidden-questions '(alert confirm prompt before-unload file permission auth download)
  "The questions a hidden agent page answers itself.")

(defvar romacs-agent-browser--previews (make-hash-table)
  "Named previews by page id, scoped by the page owner.")

(defvar romacs-agent-browser--owners (make-hash-table)
  "The pages agents opened, shown or not, and the pages those opened:
page id to the agent that opened it (`romacs-agent-browser--caller').")

(defvar romacs-agent-browser--downloads (make-hash-table)
  "The running downloads agents' answers told: download id to t.")

(defvar romacs-agent-browser--timer nil
  "The timer that closes agents' unused pages, while there are any.")

;;;; Checking (pure)

(defun romacs-agent-browser--check-act (action ref text fill question)
  "Check ACTION on REF with TEXT, FILL and QUESTION before acting."
  (when (and fill (not (vectorp fill)))
    (user-error "fill is an array of [ref, value] pairs"))
  (unless (or action (and fill (> (length fill) 0)))
    (user-error "Give an action, or fields to fill"))
  (when (and action (not (member action romacs-agent-browser--actions)))
    (user-error "action is one of %s" (string-join romacs-agent-browser--actions ", ")))
  (when (and action (not ref) (not (equal action "press"))) (user-error "%s needs the ref of an element" action))
  (when (and (member action '("type" "press" "select")) (not text))
    (user-error "%s needs text: %s" action
                (pcase action ("type" "what to type") ("press" "the keys, in `kbd' notation (RET, TAB, <down>)")
                       (_ "the option's value or text"))))
  (when (and question (not (member question '("accept" "dismiss"))))
    (user-error "dialog is accept or dismiss")))

(defun romacs-agent-browser--fill-steps (fill)
  "FILL, a vector of [REF VALUE] pairs or nil, as a list of (REF . VALUE)
in its order, each VALUE as the page takes it."
  (cl-loop for pair across (or fill [])
           unless (and (vectorp pair) (= (length pair) 2) (natnump (aref pair 0)))
           do (user-error "fill's pairs are [ref, value]: %S" pair)
           collect (cons (aref pair 0) (romacs-agent-browser--fill-value (aref pair 1)))))

(defun romacs-agent-browser--presses (text)
  "The key presses TEXT, keys in `kbd' notation, makes."
  (mapcar #'romacs-agent-browser-key-press (romacs-agent-browser-keys text)))

(defun romacs-agent-browser--read-options (arguments default)
  "The `romacs-browser-read' options ARGUMENTS ask for with include, find,
word, section, limit, offset and from; DEFAULT the include when they
name none (a section's is text), nil for no read then; `none' when
include is \"none\"."
  (let* ((arg (lambda (name) (romacs-mcp-arg arguments name)))
         (find (let ((find (string-trim (or (funcall arg "find") "")))) (and (not (string-empty-p find)) find)))
         (section (funcall arg "section"))
         (limit (funcall arg "limit"))
         (include (or (funcall arg "include") (and section "text") (and find "both") default)))
    (cond ((equal include "none") 'none)
          ((null include) nil)
          (t (let ((budgets (or (cdr (assoc include romacs-agent-browser--includes))
                                (user-error "include is one of %s, none"
                                            (string-join (mapcar #'car romacs-agent-browser--includes) ", ")))))
               (list :include include :find find :word (eq (funcall arg "word") t) :section section
                     :from (max 0 (or (funcall arg "from") 0)) :offset (max 0 (or (funcall arg "offset") 0))
                     :budget (if find romacs-agent-browser--find-budget (car budgets))
                     :textLimit (if limit (min (max 1 limit) romacs-agent-browser--text-limit) (cdr budgets))
                     :matchLimit romacs-agent-browser--match-limit :hrefLimit romacs-agent-browser--href-limit))))))

(defun romacs-agent-browser--fill-value (value)
  "VALUE, a fill's JSON value, as the page takes it: a string, or a boolean."
  (cond ((stringp value) value)
        ((numberp value) (number-to-string value))
        ((memq value '(t :false)) value)
        (t (user-error "A field's value is a string, a number or a boolean: %S" value))))

;;;; Shaping (pure)

(defun romacs-agent-browser--idle (opened now limit)
  "The pages of OPENED, an alist (PAGE . LAST-USED), unused for LIMIT
seconds at NOW."
  (cl-loop for (page . used) in opened when (>= (- now used) limit) collect page))

;;;; Pages and buffers

(defun romacs-agent-browser--buffer (page)
  "The live buffer that owns PAGE, or nil."
  (romacs-browser-page-buffer page))

(defun romacs-agent-browser--seen ()
  "The pages the windows show, the one the user works in first."
  (let ((selected (if (minibuffer-window-active-p (selected-window)) (minibuffer-selected-window) (selected-window))))
    (delete-dups
     (cl-loop for window in (cons selected (cl-mapcan (lambda (frame) (window-list frame 'no-minibuffer))
                                                      (cons (selected-frame) (visible-frame-list))))
              for page = (and (window-live-p window) (buffer-local-value 'romacs-browser-page (window-buffer window)))
              when (and page (romacs-agent-browser--buffer page)) collect page))))

(defun romacs-agent-browser--page (arguments &optional dead)
  "The page ARGUMENTS name, or the one the user looks at; a dead one
only when DEAD."
  (require 'romacs-browser-read)
  (let* ((named (romacs-mcp-arg arguments "page"))
         (page (or named (car (romacs-agent-browser--seen))
                   (user-error "The user is looking at no web page; give a page (browser_pages lists them)")))
         (state (and (romacs-agent-browser--buffer page) (romacs-agent-browser--state page))))
    (cond ((null state) (user-error "No page %s; browser_pages lists them" page))
          ((and (plist-get state :dead) (not dead))
           (user-error "Page %s is dead: its browser ended or it crashed; close it, or open it again" page)))
    (when-let* ((kept (gethash page romacs-agent-browser--opened))) (setcdr kept (float-time)))
    page))

(defun romacs-agent-browser--keep (page buffer owner)
  "Keep OWNER's hidden PAGE until BUFFER dies or the idle limit passes."
  (with-current-buffer buffer
    (add-hook 'kill-buffer-hook (lambda () (ignore-errors (romacs-browser-close-page page))) nil t))
  (romacs-agent-browser--set-hidden page buffer)
  (puthash page owner romacs-agent-browser--owners)
  (unless (timerp romacs-agent-browser--timer)
    (setq romacs-agent-browser--timer (run-with-timer 60 60 #'romacs-agent-browser--reap))))

(defun romacs-agent-browser--forget (page)
  "Forget the agent's page PAGE, and kill its hidden buffer."
  (remhash page romacs-agent-browser--previews)
  (remhash page romacs-agent-browser--owners)
  (remhash page romacs-agent-browser--late)
  (remhash page romacs-agent-browser--last)
  (when-let* ((kept (gethash page romacs-agent-browser--opened)))
    (romacs-agent-browser--set-hidden page nil)
    (when (buffer-live-p (car kept)) (kill-buffer (car kept)))))

(defun romacs-agent-browser--reap ()
  "Close the agents' pages unused for `romacs-agent-browser-idle-close'
seconds, and forget those whose buffer is gone."
  (let ((opened nil))
    (maphash (lambda (page kept) (push (cons page (if (buffer-live-p (car kept)) (cdr kept) 0)) opened))
             romacs-agent-browser--opened)
    (mapc #'romacs-agent-browser--forget
          (romacs-agent-browser--idle opened (float-time) romacs-agent-browser-idle-close)))
  (when (zerop (hash-table-count romacs-agent-browser--opened))
    (cancel-timer romacs-agent-browser--timer)
    (setq romacs-agent-browser--timer nil)))

(defun romacs-agent-browser--claim (opener plist)
  "Keep the page OPENER opened, PLIST's :popup-page, hidden as OPENER is
when OPENER is an agent's hidden page: its buffer, else nil.  A dead
one is an agent's too, for browser_pages to say so."
  (let* ((page (plist-get plist :popup-page))
         (state (romacs-agent-browser--state page)))
    (when (and state (gethash opener romacs-agent-browser--opened))
      (let ((buffer (generate-new-buffer " *agent web*")))
        (with-current-buffer buffer (setq-local romacs-browser-popup-p t))
        (romacs-browser-own-page page buffer)
        (romacs-agent-browser--keep page buffer (gethash opener romacs-agent-browser--owners))
        (unless (plist-get state :dead) (romacs-browser--hidden page nil))
        buffer))))

(defun romacs-agent-browser--answers-p (page plist)
  "Whether PAGE answers its question PLIST itself: an agent's hidden
page does, a download's where it goes too."
  (and (gethash page romacs-agent-browser--opened)
       (memq (plist-get plist :type) romacs-agent-browser--hidden-questions)
       t))

(defun romacs-agent-browser--save (page plist watch)
  "Save PAGE's download PLIST quietly, marking WATCH, or tell why it was refused."
  (require 'romacs-browser-downloads)
  (let ((id (plist-get plist :download))
        (prompt (plist-get plist :prompt)))
    (romacs-browser-downloads-quietly id)
    (condition-case err
        (let ((file (let ((romacs-browser-download-prompt nil)) (romacs-browser-downloads-destination plist))))
          (romacs-browser-answer prompt t (list file))
          (when watch (romacs-agent-browser--put watch :requested t)))
      ((error quit)
       (when watch (romacs-agent-browser--put watch :requested nil))
       (condition-case nil
           (romacs-browser-answer prompt nil)
         ((error quit) (romacs-browser-downloads-release id)))
       (romacs-agent-browser--tell page :questions (concat "Download refused: " (error-message-string err)))))))

(defun romacs-agent-browser--claim-question (page plist)
  "Answer a hidden PAGE's question PLIST.  Only an act that has sent
input may accept its dialogs.  Downloads have their own policy."
  (when (romacs-agent-browser--answers-p page plist)
    (let* ((watch (romacs-agent-browser--owner page))
           (w (cdr watch)) (act (eq (plist-get w :kind) 'act))
           (old (and act (not (eq (plist-get w :input) 'sent)))))
      (if (eq (plist-get plist :type) 'download)
          (romacs-agent-browser--save page plist watch)
        (let* ((ok (romacs-agent-browser--question-answer plist (if old "dismiss" (plist-get w :question))))
               (text (or (plist-get w :answer-text) (plist-get plist :default) ""))
               (line (romacs-agent-browser--question-line plist ok text)))
          (ignore-errors
            (romacs-browser-answer (plist-get plist :prompt) ok
                                   (and ok (eq (plist-get plist :type) 'prompt) (list text))))
          (if old
              (progn
                (romacs-agent-browser--later page nil (concat "before this act: " line))
                (when (plist-get w :retry) (romacs-agent-browser--put watch :input 'ready)))
            (romacs-agent-browser--tell page :questions line)
            (when act
              (romacs-agent-browser--put watch :until-start
                                         (min (or (plist-get w :until-start) most-positive-fixnum)
                                              (+ (float-time) romacs-agent-browser--answered-start)))))))
      (when watch (romacs-mcp-deferred-wake))
      t)))

(defun romacs-agent-browser--hear (page type plist)
  "Tell the current owner of PAGE its event TYPE with PLIST; forget it once closed.
Report popups and the first path of each download on an agent page or
a watched page.  Forget the download id when the download ends."
  (when (eq type 'closed) (romacs-agent-browser--forget page))
  (let* ((told (or (gethash page romacs-agent-browser--owners) (romacs-agent-browser--owner page)))
         (id (plist-get plist :download))
         (started (and (eq type 'download) (not (member (plist-get plist :path) '(nil "")))
                       (not (gethash id romacs-agent-browser--downloads)))))
    (when told
      (pcase type
        ('popup (let ((opened (cons (plist-get plist :popup-page) (plist-get plist :url))))
                  (romacs-agent-browser--tell page :opened opened (format "opened page %s %s" (car opened)
                                                                          (romacs-agent-browser--clip-url (cdr opened))))))
        ('mailto (let ((url (romacs-agent-browser--clip-url (plist-get plist :url))))
                   (romacs-agent-browser--tell page :mailto url (concat "mail link: " url))))
        ('download (when started
                     (puthash id t romacs-agent-browser--downloads)
                     (let ((file (plist-get plist :path)))
                       (romacs-agent-browser--tell page :downloads file (format "download: %s" file)))))))
    (when (and (eq type 'download) (memq (plist-get plist :status) '(complete canceled interrupted)))
      (remhash id romacs-agent-browser--downloads))
    (unless (or (and (eq type 'prompt) (romacs-agent-browser--answers-p page plist))
                (and (eq type 'download) (not started)))
      (when-let* ((watch (romacs-agent-browser--owner page)))
        (setcdr watch (romacs-agent-browser--heard (cdr watch) type plist)))
      (when (assq page romacs-agent-browser--watches) (romacs-mcp-deferred-wake)))))

(defun romacs-agent-browser--claim-mail (page _plist)
  "Claim a mail link on PAGE while an agent acts there or navigates it."
  (plist-get (cdr (romacs-agent-browser--owner page)) :claim-mail))

(defun romacs-agent-browser--listen ()
  "Hear the pages' events, keep what agents' hidden pages open hidden,
and answer their questions."
  (add-hook 'romacs-browser-page-functions #'romacs-agent-browser--hear)
  (add-hook 'romacs-browser-mailto-claim-functions #'romacs-agent-browser--claim-mail)
  (add-hook 'romacs-browser-popup-claim-functions #'romacs-agent-browser--claim)
  (add-hook 'romacs-browser-dialogs-claim-functions #'romacs-agent-browser--claim-question))

(defun romacs-agent-browser--show (page)
  "Show PAGE in a browser buffer beside the user's window, keeping its refs."
  (require 'romacs-browser-show)
  (when (romacs-browser-show-page-in-buffer (romacs-agent-browser--buffer page))
    (romacs-agent-browser--set-hidden page nil)))

;;;; The tools' work

(defun romacs-agent-browser--preview (name owner)
  "Find OWNER's preview NAME while its buffer still owns it."
  (when name
    (unless (and (stringp name) (string-match-p "[^[:space:]]" name))
      (user-error "Give preview a nonempty name"))
    (cl-loop for page being the hash-keys of romacs-agent-browser--previews using (hash-values label)
             when (and (equal name label) (equal owner (gethash page romacs-agent-browser--owners))
                       (when-let* ((buffer (romacs-agent-browser--buffer page)))
                         (eq page (buffer-local-value 'romacs-browser-page buffer))))
             return page)))

(defun romacs-agent-browser--open (arguments)
  "Open or update the page ARGUMENTS name."
  (require 'romacs-browser-read)
  (require 'romacs-browser-url)
  (let* ((name (romacs-mcp-arg arguments "preview"))
         (owner (romacs-agent-browser--caller))
         (show (eq (romacs-mcp-arg arguments "show") t))
         (page (romacs-agent-browser--preview name owner))
         (state (and page (romacs-agent-browser--state page))))
    (if (and state (not (plist-get state :dead)))
        (let ((move (copy-hash-table arguments)))
          (puthash "page" page move)
          (romacs-agent-browser--navigate move show))
      (romacs-agent-browser--create arguments name owner show (and state page)))))

(defun romacs-agent-browser--create (arguments name owner show dead)
  "Open ARGUMENTS for OWNER, replacing DEAD in place if shown."
  (let* ((url (romacs-browser-url-from-input (romacs-mcp-arg arguments "url")))
         (read (romacs-agent-browser--read-options arguments nil))
         ;; A reopened preview no window shows stays outside hidden pages and asks the user, like a buried live one.
         (reuse (and dead (not (gethash dead romacs-agent-browser--opened)) (romacs-agent-browser--buffer dead)))
         (buffer (or reuse (generate-new-buffer " *agent web*")))
         (inhibit-quit t) watch page)
    (romacs-agent-browser--listen)
    (unwind-protect
        (let ((setup (lambda (id)
                       (setq watch (romacs-agent-browser--watch id 'session nil :read read :label "browser_open"
                                                                :new-document (romacs-agent-browser--new-document-p url nil)))
                       (when name (puthash id name romacs-agent-browser--previews))
                       (if reuse (puthash id owner romacs-agent-browser--owners)
                         (romacs-agent-browser--keep id buffer owner))
                       (when dead (romacs-agent-browser--forget dead)))))
          (setq page (if reuse (with-current-buffer buffer (romacs-browser-reopen url setup))
                       (romacs-browser-open-page url buffer nil nil nil setup))))
      (unless page
        (when watch (romacs-agent-browser--unwatch watch))
        (unless reuse (kill-buffer buffer))))
    (romacs-agent-browser--wait watch (and show (lambda () (romacs-agent-browser--show page))))))

(defun romacs-agent-browser--pages (_arguments)
  "The pages there are: the user's browser buffers' and agents'."
  (require 'romacs-browser)
  (let ((seen (romacs-agent-browser--seen))
        (caller (romacs-agent-browser--caller)))
    (romacs-mcp--object
     "pages" (vconcat (cl-loop for page in (romacs-browser-pages)
                               for state = (romacs-agent-browser--state page)
                               when state collect
                               (romacs-mcp--object
                                "page" page "url" (romacs-agent-browser--clip-url (plist-get state :url))
                                "title" (plist-get state :title)
                                "shown" (romacs-agent-browser--shown (memq page seen) state)
                                "hidden" (if (gethash page romacs-agent-browser--opened) t :false)
                                "mine" (if (equal (gethash page romacs-agent-browser--owners 'nobody) caller) t :false)
                                "dead" (if (plist-get state :dead) t :false)))))))

(defun romacs-agent-browser--snapshot-answer (page result wanted)
  "Return PAGE's RESULT with late events only if still WANTED."
  (let ((answer (romacs-agent-browser--read-object page (romacs-agent-browser--state page) result))
        (earlier (and (funcall wanted) (romacs-agent-browser--take-late page))))
    (when earlier (puthash "earlier" (string-join earlier "\n") answer))
    answer))

(defun romacs-agent-browser--await-match (page read ms)
  "Defer PAGE's READ, retrying a find for up to MS milliseconds."
  (let* ((next (float-time)) (end (+ next (if (zerop ms) 10 (/ ms 1000.0))))
         (wanted (romacs-mcp-call-wanted-function)) last)
    (romacs-agent-browser--after-acts
     (list page) end
     (lambda ()
       (if (zerop ms)
           (let ((result (condition-case nil
                             (romacs-browser-read page read (max 0.001 (- end (float-time))))
                           (romacs-browser-asking
                            (list :error (or (romacs-agent-browser--question-note page)
                                             "A page question interrupted the read. Try browser_snapshot."))))))
             (list (romacs-agent-browser--snapshot-answer page result wanted)))
         (let* ((now (float-time)) (gone (romacs-agent-browser--terminal nil (romacs-agent-browser--state page))))
           (when (or gone (>= now next))
             (let* ((timeout (romacs-agent-browser--look-time end now romacs-agent-browser--read-seconds))
                    (result (unless gone (romacs-agent-browser--attempt #'romacs-browser-read page read timeout))))
               (setq gone (romacs-agent-browser--terminal nil (romacs-agent-browser--state page)))
               (when (and (consp result) (keywordp (car result))) (setq last result))
               (pcase (romacs-agent-browser--match-step result last gone end (float-time) now)
                 (`(finish ,value) (list (romacs-agent-browser--snapshot-answer page value wanted)))
                 (`(failed ,type . ,args) (signal type args))
                 (`(retry ,at) (setq next at) (romacs-mcp-deferred-retime at) nil))))))))))

(defun romacs-agent-browser--snapshot (arguments)
  "Read the page ARGUMENTS name, optionally waiting for a find match."
  (let* ((page (romacs-agent-browser--page arguments))
         (read (romacs-agent-browser--read-options arguments (caar romacs-agent-browser--includes)))
         (ms (or (romacs-mcp-arg arguments "waitMs") 0)))
    (when (eq read 'none) (user-error "include is what to read: none reads nothing"))
    (unless (and (natnump ms) (<= ms 10000)) (user-error "waitMs must be between 0 and 10000"))
    (when (and (> ms 0) (not (plist-get read :find))) (user-error "waitMs needs find"))
    (romacs-agent-browser--await-match page read ms)))

(defun romacs-agent-browser--checked (ref did &optional value)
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

(defun romacs-agent-browser--act-on (page ref action &optional value)
  "Do ACTION on PAGE's REF with VALUE."
  (romacs-agent-browser--checked ref (romacs-browser-read-act page ref action value) value))

(defun romacs-agent-browser--ready (page ref &optional keys)
  "Check PAGE's REF again just before sending text or KEYS.
The page can still move focus in the milliseconds between this check and input."
  (romacs-agent-browser--checked ref (romacs-browser-read-ready page ref keys)))

(defmacro romacs-agent-browser--after-input (&rest body)
  "A refused call in BODY cannot undo the input already sent in this step."
  `(condition-case problem
       (progn ,@body)
     (romacs-browser-asking
      (signal 'romacs-browser-asking (list (cadr problem) 'partial)))))

(defun romacs-agent-browser--fill-one (page ref value)
  "Set PAGE's field REF to VALUE and return its line."
  (let* ((did (romacs-agent-browser--act-on page ref 'fill value))
         (target (or (plist-get did :ref) ref)))
    (when (plist-get did :type)
      (let ((before (romacs-agent-browser--after-input
                      (plist-get (romacs-agent-browser--ready page target) :line))))
        (romacs-agent-browser--after-input
          (romacs-browser-call page "Input.insertText" (list :text value) 5)
          (setq did (romacs-browser-read-state page target)))
        (when (and (plist-get did :left) (equal (plist-get did :line) before))
          (user-error "Element %s shows no change. Focus moved during input to %s. Check the page before trying again"
                      target (plist-get did :left)))))
    (or (plist-get did :line) (format "%d (gone)" target))))

(defun romacs-agent-browser--press (page press)
  "Send PRESS through DevTools, even on a hidden PAGE."
  (pcase-let ((`(,key ,code ,text ,modifiers) press))
    (romacs-browser-call page "Input.dispatchKeyEvent"
                         (append (list :type (if text "keyDown" "rawKeyDown") :key key
                                       :windowsVirtualKeyCode code :modifiers modifiers)
                                 (and text (list :text text :unmodifiedText text)))
                         5)
    (romacs-agent-browser--after-input
      (romacs-browser-call page "Input.dispatchKeyEvent"
                           (list :type "keyUp" :key key :windowsVirtualKeyCode code :modifiers modifiers) 5))))

(defun romacs-agent-browser--files (action files)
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

(defun romacs-agent-browser--perform (page action ref text presses files)
  "Act on PAGE by ACTION and REF with TEXT, PRESSES or FILES."
  (pcase action
    ("upload" (romacs-browser-read-upload page ref files)
              (list :note (format "Files selected: %d" (length files))))
    ("click" (romacs-agent-browser--act-on page ref 'click))
    ((or "type" "select") (list :fields (list (romacs-agent-browser--fill-one page ref text))))
    ("press" (romacs-agent-browser--send-keys page ref text presses))))

(defun romacs-agent-browser--send-keys (page ref text presses)
  "Send PRESSES from TEXT to PAGE, focusing REF first when given.
On interruption report only keys whose key-down was never sent."
  (let ((left presses) sent)
    (condition-case problem
        (progn
          (when ref
            (romacs-agent-browser--act-on page ref 'focus)
            (setq sent t)
            (romacs-agent-browser--ready page ref t)
            (setq ref nil))
          (while left
            (when sent (romacs-agent-browser--step-page (romacs-agent-browser--owner page)))
            (romacs-agent-browser--press page (car left))
            (pop left)
            (setq sent t)))
      (romacs-browser-asking
       ;; A refused key-down is still due. A refused key-up is partial.
       (let ((refused (eq (nth 2 problem) 'not-sent)))
         (unless (or ref refused) (pop left))
         (unless (or sent (and left (not refused))) (signal (car problem) (cdr problem)))
         (signal 'romacs-browser-asking
                 (list page 'partial
                       (and left (key-description (vconcat (last (romacs-agent-browser-keys text) (length left))))))))))))

(defun romacs-agent-browser--input (watch left action ref text presses files)
  "Fill LEFT then perform ACTION on REF with TEXT, PRESSES and FILES for WATCH."
  (let ((page (car watch)) (steps left) fields did acted asked keys)
    (condition-case problem
        (progn
          (let* ((before (romacs-agent-browser--head page 1)) (state (romacs-agent-browser--state page)))
            (romacs-agent-browser--put watch :before before :note nil :from (plist-get state :url)
                                       :navigations (plist-get state :navigations) :input 'sent))
          (while left
            (push (romacs-agent-browser--fill-one (romacs-agent-browser--step-page watch) (caar left) (cdar left)) fields)
            (pop left))
          (romacs-agent-browser--put watch :since (float-time) :popped nil)
          (when action
            (romacs-agent-browser--put watch :until-start nil)
            (romacs-agent-browser--step-page watch)
            (setq acted t did (romacs-agent-browser--perform page action ref text presses files))))
      (user-error
       (unless fields (signal (car problem) (cdr problem)))
       (user-error "%s. %s" (error-message-string problem)
                   (romacs-agent-browser--stopped-note left action nil nil (seq-take steps (length fields)))))
      (romacs-browser-asking
       (setq asked (or (nth 2 problem) 'interrupted) keys (nth 3 problem))
       (when (and (eq asked 'not-sent) (gethash page romacs-agent-browser--opened))
         (unless fields (romacs-agent-browser--put watch :input 'refused))
         (setq asked 'blocked)))
      (quit
       (unless (plist-get (cdr watch) :note)
         (romacs-agent-browser--put watch :note (romacs-agent-browser--stopped-note left action nil 'quit)))
       (signal 'quit nil)))
    (romacs-agent-browser--put
     watch :routes (plist-get did :routes) :new-document (plist-get did :loads)
     :fields (append (nreverse fields) (plist-get did :fields))
     :requested (if (plist-member (cdr watch) :requested) (plist-get (cdr watch) :requested) (plist-get did :downloads))
     :not-sent (or (eq asked 'not-sent) (and (eq asked 'partial) (not (gethash page romacs-agent-browser--opened))))
     :interrupted (and acted (eq asked 'interrupted) action)
     :note (or (plist-get did :note) (and asked (romacs-agent-browser--stopped-note left action acted asked nil keys)))
     :until-start (min (+ (float-time) (romacs-agent-browser--act-start action did asked))
                       (or (plist-get (cdr watch) :until-start) most-positive-fixnum)))))

(defun romacs-agent-browser--act (arguments)
  "Reserve the page for ARGUMENTS, then report the effects of the act."
  (let* ((page (romacs-agent-browser--page arguments))
         (action (romacs-mcp-arg arguments "action"))
         (ref (romacs-mcp-arg arguments "ref"))
         (text (romacs-mcp-arg arguments "text"))
         (files (romacs-mcp-arg arguments "files"))
         (fill (romacs-mcp-arg arguments "fill"))
         (question (romacs-mcp-arg arguments "dialog")))
    (romacs-agent-browser--check-act action ref text fill question)
    (let ((left (romacs-agent-browser--fill-steps fill))
          (presses (and (equal action "press") (romacs-agent-browser--presses text)))
          (read (romacs-agent-browser--read-options arguments nil)))
      (romacs-agent-browser--listen)
      (romacs-agent-browser--admit
       page 'act (lambda (watch)
                   (romacs-agent-browser--input watch left action ref text presses (romacs-agent-browser--files action files)))
       :caller (romacs-agent-browser--caller) :question question :answer-text (and (member action '(nil "click")) text)
       :press (equal action "press") :read read
       :label (format "browser_act %s%s" (or action "fill") (if ref (format " %s" ref) ""))))))

(defun romacs-agent-browser--navigate (arguments &optional show)
  "Navigate as ARGUMENTS say, optionally SHOW the page first."
  (require 'romacs-browser-url)
  (let* ((page (romacs-agent-browser--page arguments))
         (url (romacs-mcp-arg arguments "url"))
         (go (romacs-mcp-arg arguments "go"))
         (read (romacs-agent-browser--read-options arguments nil))
         (preview (romacs-mcp-arg arguments "preview"))
         (target (progn (romacs-agent-browser--check-move url go nil)
                        (and url (romacs-browser-url-from-input url)))))
    (romacs-agent-browser--listen)
    (romacs-agent-browser--admit
     page 'session (lambda (watch)
                     (when show (romacs-agent-browser--show page))
                     (romacs-agent-browser--move watch target go preview))
     :read read :label (format "browser_navigate %s" (or (romacs-agent-browser--clip-url target) go)))))

(defun romacs-agent-browser--show-tool (arguments)
  "Show the page ARGUMENTS name to the user."
  (let ((page (romacs-agent-browser--page arguments)))
    (romacs-agent-browser--after-acts
     (list page) nil
     (lambda ()
       (romacs-agent-browser--show page)
       (list (romacs-agent-browser--answer-object
              page (romacs-agent-browser--state page) (romacs-agent-browser--head page) nil nil nil nil))))))

(defun romacs-agent-browser--screenshot (arguments)
  "A PNG of what the page ARGUMENTS name shows: its file."
  (let ((page (romacs-agent-browser--page arguments)))
    (romacs-agent-browser--call page "Page.captureScreenshot" '(:format "png") 10
                                (lambda (reply) (romacs-agent-browser--picture page reply)))))

(defun romacs-agent-browser--eval (arguments)
  "The value of the page's script ARGUMENTS give."
  (romacs-agent-browser--call
   (romacs-agent-browser--page arguments) "Runtime.evaluate"
   (romacs-mcp--object "expression" (romacs-mcp-arg arguments "expression")
                       "returnByValue" t "awaitPromise" t "userGesture" t)
   10 #'romacs-agent-browser--eval-answer))

(defun romacs-agent-browser--cdp (arguments)
  "The result of the DevTools call ARGUMENTS give."
  (let ((page (romacs-agent-browser--page arguments)))
    (romacs-agent-browser--call page (romacs-mcp-arg arguments "method")
                                (or (romacs-mcp-arg arguments "params") (romacs-mcp--object))
                                10)))

(defun romacs-agent-browser--close-pages (arguments)
  "The pages ARGUMENTS name to close, page or pages, each once and there."
  (let ((one (romacs-mcp-arg arguments "page"))
        (many (romacs-mcp-arg arguments "pages")))
    (cond ((and one many) (user-error "Give page or pages, not both"))
          (one (list (romacs-agent-browser--page arguments t)))
          ((not (and (vectorp many) (> (length many) 0) (seq-every-p #'natnump many)))
           (user-error "Give page, or pages: a list of page numbers"))
          (t (mapcar (lambda (page) (romacs-agent-browser--page (romacs-mcp--object "page" page) t))
                     (delete-dups (append many nil)))))))

(defun romacs-agent-browser--close (arguments)
  "Close the page ARGUMENTS name, or the pages, and their buffers: none
unless all are there."
  (let ((many (romacs-mcp-arg arguments "pages"))
        (pages (romacs-agent-browser--close-pages arguments)))
    (romacs-agent-browser--after-acts
     pages nil
     (lambda ()
       (dolist (page pages)
         (when-let* ((buffer (romacs-agent-browser--buffer page))) (kill-buffer buffer))
         (romacs-agent-browser--forget page))
       (list (if many
                 (romacs-mcp--object "pages" (vconcat pages) "closed" t)
               (romacs-mcp--object "page" (car pages) "closed" t))))
     nil (null (cdr pages)))))

;;;; The tools

(defconst romacs-agent-browser--fill-schema
  (romacs-mcp--object
   "type" "array"
   "items" (romacs-mcp--object
            "type" "array" "minItems" 2 "maxItems" 2
            "items" (romacs-mcp--object "anyOf" (vector (romacs-mcp--object "type" "number")
                                                        (romacs-mcp--object "type" "string")
                                                        (romacs-mcp--object "type" "boolean")))))
  "The schema of an act's fill: [ref, value] pairs.")

(defconst romacs-agent-browser--which
  "page: its id (browser_pages); none: the page the user looks at."
  "How a tool's description says which page it acts on.")

(defconst romacs-agent-browser--reading
  '(("include" . "string") ("find" . "string") ("word" . "boolean") ("section" . "string") ("limit" . "integer")
    ("offset" . "integer") ("from" . "integer"))
  "The arguments that say how to read a page
\(`romacs-agent-browser--read-options').")

(defconst romacs-agent-browser--inline
  "The answer reads the page too when include, find or section is given, as browser_snapshot does (include none reads nothing); else an answer about a new document has its outline, and one about a dialog it opened the elements, the dialog's \
first; dialog names the dialog open. If a page is still loading after 30 s, the answer skips the read. Use browser_snapshot to read what is available. Anything a page did after an earlier answer comes as earlier: what it did, after which answer. "
  "How a tool's description says its answer reads the page.")

(romacs-mcp-register-instance-tool "browser_open"
  (concat "Open a web page in the user's browser, logged in as the user is, and answer its page id, url and title once \
it loaded and settled. Give preview a stable name and show true to present work beside the chat. Repeat with the \
same preview in this session to reload or change its URL in place. Check shown for visibility. url: a URL (data: and about: too), \
a host, or words to search. New pages are hidden unless show is true, \
which shows it beside what the user does without taking their focus, for them to watch or take over (a captcha, a \
login). Pages it opens stay hidden too; a hidden page's dialogs never reach the user (browser_act answers them), \
and its downloads are saved in the user's download directory. " romacs-agent-browser--inline)
  (append `(("url" . "string")
            ("show" . ,(romacs-mcp--object "type" "boolean" "default" :false "description"
                                           "Show beside current work without taking focus. Check shown in the reply."))
            ("preview" . ,(romacs-mcp--object "type" "string" "description"
                                              "Reuse this name in the session to reload or change URL. Set show true to display it.")))
          romacs-agent-browser--reading)
  '("url") #'romacs-agent-browser--open)

(romacs-mcp-register-instance-tool "browser_pages"
  "The web pages there are: the user's browser buffers and agents' pages, each with its id (a page another page \
opened has a large one), url, title, whether a window shows it, whether it is an agent's hidden page, and whether \
you opened it (mine)."
  nil nil #'romacs-agent-browser--pages (romacs-mcp--object "readOnlyHint" t))

(romacs-mcp-register-instance-tool "browser_snapshot"
  (concat "Read a page, as little as you need. include: both (default: a first page of elements and of text), \
outline (its headings, each `INDEX @OFFSET # HEADING', and how many elements), elements, or text. \
Headings omitted from the outline are still available by name or index. section: a \
heading's index or name, for its section's text alone (no heading of that name: the stretch where its words occur \
most, with a note). limit: characters of text (default 7000). find: words, all of them (whole words when word is \
true), which gives instead where the text has them near each other (@offset [section index and heading] and the \
text around; from offset on, next where the rest start, of matchCount; where no place has them all, the places \
with the most of them, with a note of how many) and the elements whose name has them, else \
whose name and link; include elements or text gives only those. find with include elements is the cheapest way to \
a link or a field. With find, waitMs (0 to 10000) retries until all words match in text or an element, \
returning timedOut if still absent. Use include elements to wait for a control. \
Controls in iframes and shadow roots are not listed. Use browser_eval for those. \
Elements are lines `REF ROLE NAME', with ` (CONTEXT)' (when others share its role and name: \
its card's heading, row text, link or text, which find searches too when the name has one of the words), ` -> HREF', \
` [x]'/` [ ]' (checked), ` = VALUE' (a password's never), ` {OPTIONS}' and ` [focused]' as they have them; ROLE is \
link, button, select, or an input's type (text, checkbox, radio, email, date...). An open dialog's elements come \
first. A ref names one element for the life of the page: one from before a new document is gone; a link, or a \
button in a dialog or with a context, the page drew again is found again when it is the only one alike. Paging: \
from (next_from: a position in the list, not a ref, where the rest start, of elementCount) and offset (next: where the rest of the text starts, of textLength); null at the end. Headings in the text are marked # as in Markdown. "
          romacs-agent-browser--which)
  (append '(("page" . "integer") ("waitMs" . "integer")) romacs-agent-browser--reading)
  nil #'romacs-agent-browser--snapshot (romacs-mcp--object "readOnlyHint" t))

(romacs-mcp-register-instance-tool "browser_act"
  (concat "Act on a page's elements by their snapshot refs, as the user would, and answer once what the act loads \
is in and the page settled: its url and title, changed (url, content, fields or nothing), each field's line as it \
was set (fields, before any following action), pages it opened (opened), the dialogs it answered (dialogs), \
the files it downloaded (downloads), its mail links (mailto), and the focused control after a press (focus), if any. \
If a ref passes focus elsewhere, the error names the new focus. \
fill, set first: [ref, value] pairs, in order: text for a field (replaces its text), a date, time, number or \
color; an option's value or text for a select; true or false for a checkbox or radio. action, after: click; type \
(replaces the field's text with text); press (text is keys in `kbd' notation, RET, TAB, <down>, C-a. Optional ref \
targets the first key. Later keys follow focus); select (by option value or text); \
upload (ref of a file input, including a hidden one, and files: absolute local file paths, no directories; \
selection can start sending immediately). \
dialog: accept or dismiss a confirm or prompt the act brings up on a hidden page (dismiss by default). There, alerts are \
always accepted and leaving a page is accepted unless dialog is dismiss. A click's text is what an accepted prompt answers. " romacs-agent-browser--inline
          romacs-agent-browser--which)
  (append `(("page" . "integer") ("ref" . "integer") ("action" . "string") ("text" . "string")
            ("files" . ,(romacs-mcp--object "type" "array" "minItems" 1 "items" (romacs-mcp--object "type" "string")))
            ("fill" . ,romacs-agent-browser--fill-schema) ("dialog" . "string"))
          romacs-agent-browser--reading)
  nil #'romacs-agent-browser--act)

(romacs-mcp-register-instance-tool "browser_navigate"
  (concat "Load url in a page, or go back, forward or reload, and answer its url and title once loaded and settled. "
          romacs-agent-browser--inline romacs-agent-browser--which)
  (append `(("page" . "integer") ("url" . "string")
            ("go" . ,(romacs-mcp--object "type" "string" "enum" (vconcat romacs-agent-browser--moves))))
          romacs-agent-browser--reading)
  nil #'romacs-agent-browser--navigate)

(romacs-mcp-register-instance-tool "browser_show"
  (concat "Show a page to the user beside what they do, without taking their focus: for them to watch, or to \
take over (a captcha, a login). Once shown it is theirs, as any browser buffer. " romacs-agent-browser--which)
  '(("page" . "integer")) nil #'romacs-agent-browser--show-tool)

(romacs-mcp-register-instance-tool "browser_screenshot"
  (concat "Make a PNG of what a page shows and answer its path, for you to look at. " romacs-agent-browser--which)
  '(("page" . "integer")) nil #'romacs-agent-browser--screenshot (romacs-mcp--object "readOnlyHint" t))

(romacs-mcp-register-instance-tool "browser_eval"
  (concat "The JSON value of a JavaScript expression in a page, a promise's once it settles; NaN, Infinity, -0 \
and big integers as their text. Await one call before sending another that depends on it. " romacs-agent-browser--which)
  '(("page" . "integer") ("expression" . "string")) '("expression") #'romacs-agent-browser--eval)

(romacs-mcp-register-instance-tool "browser_cdp"
  (concat "Call a Chrome DevTools Protocol method on a page with params, and answer its result. "
          "Await one call before sending another that depends on it. " romacs-agent-browser--which)
  '(("page" . "integer") ("method" . "string") ("params" . "object")) '("method") #'romacs-agent-browser--cdp)

(romacs-mcp-register-instance-tool "browser_close"
  "Close a page, dead or alive, and its buffer; pages: several at once, none unless all are there."
  `(("page" . "integer") ("pages" . ,(romacs-mcp--object "type" "array" "items" (romacs-mcp--object "type" "integer"))))
  nil #'romacs-agent-browser--close)

(provide 'romacs-agent-browser)
;;; romacs-agent-browser.el ends here
