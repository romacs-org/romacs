;;; romacs-agent-browser-wait.el --- Agents' browser answers, once in  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; When the agents' browser tools (romacs-agent-browser.el) answer, and
;; what with.  Waits are deferred answers, woken by the page's events
;; (`romacs-browser-page-functions'): the editor runs meanwhile.  A load
;; the session asked for ends once the browser reports its serial ended
;; and the page is no longer loading.  An act waits only for navigation
;; begun since its first input.  A click can predict a load or popup.
;; A key press allows `romacs-agent-browser--press-start' seconds for one.
;; Then an answer waits until the document had no change for
;; `romacs-agent-browser--quiet' milliseconds, for the title and content
;; its scripts put in, at most `romacs-agent-browser--settle-seconds'; a
;; page a click routed, until its title changes, or the document stayed
;; quiet `romacs-agent-browser--title-wait' more, else its answer says the
;; title may be the one before; a load that left the document as it was,
;; until a download starts.  Nothing waits on the network: a page's
;; long-lived requests (mail, chat, streams) would hold every answer.
;;
;; What a page does while a tool waits on it (a dialog it answered, a
;; download, a page it opened) is that tool's answer's; what it does
;; after, the next answer tells apart, as `earlier' (what came after
;; which answer).  An answer reads the page too when its tool asks
;; (`romacs-browser-read'), and its outline when it is of a new document.

;;; Code:

(require 'cl-lib)
(require 'romacs-mcp)

(declare-function romacs-browser-status "prims/browser.rs" ())
(declare-function romacs-browser-page-buffer "romacs-browser" (page))
(declare-function romacs-browser-navigate "romacs-browser" (page url))
(declare-function romacs-browser--go "prims/browser.rs" (id how))
(declare-function romacs-browser-load-ended "romacs-browser" (page &optional state))
(declare-function romacs-browser-dialogs-pending "romacs-browser-dialogs" (page))
(declare-function romacs-browser-page-state "prims/browser.rs" (id))
(declare-function romacs-browser-read-head "romacs-browser-read" (page &optional timeout focus))
(declare-function romacs-browser-read "romacs-browser-read" (page options &optional timeout))

(defconst romacs-agent-browser--load-seconds 30 "Seconds a tool waits for a load before it answers anyway.")

(defconst romacs-agent-browser--click-start 2
  "Seconds a click's load, or the page it opens, has to start once the
click said it would.")

(defconst romacs-agent-browser--press-start 0.2 "Seconds a key press's answer waits for a load to start.")

(defconst romacs-agent-browser--question-start 1
  "Seconds an act a question stopped waits for it, and for a load to
start once it is answered.")

(defconst romacs-agent-browser--answered-start 0.3 "Seconds a load has to start once a hidden page's question is answered.")

(defconst romacs-agent-browser--quiet 150 "Milliseconds a document goes unchanged before an answer counts it settled.")

(defconst romacs-agent-browser--settle-seconds 1.5
  "Seconds an answer waits at most for its page to settle, but one a
click routed (`romacs-agent-browser--route-seconds').")

(defconst romacs-agent-browser--route-seconds 2.5
  "Seconds an answer waits at most for a page a click routed to settle,
and take its new title.")

(defconst romacs-agent-browser--title-wait 1500
  "Milliseconds after its document went quiet an answer waits at most for
the new title of a page a click routed to another URL: a router may
fetch the page that long before it renders it.")

(defconst romacs-agent-browser--head-seconds 0.5
  "Seconds a wait gives its page to say its head: the editor waits
meanwhile.")

(defconst romacs-agent-browser--look-again 0.1
  "Seconds between two looks at a page that settles.")

(defconst romacs-agent-browser--read-seconds 1
  "Seconds an answer gives its page to be read: the editor waits meanwhile.")

(defconst romacs-agent-browser--outline-budget 1500
  "Bytes of outline an answer about a new document gives at most.")

(defconst romacs-agent-browser--dialog-budget 2000
  "Bytes of elements an answer about a dialog it opened gives at most.")

(defconst romacs-agent-browser--url-limit 200 "Characters of a URL an answer gives at most.")

(defconst romacs-agent-browser--late-limit 20 "Lines of what came late one page keeps at most.")

(defvar romacs-agent-browser--opened (make-hash-table)
  "The pages agents opened and have not shown: page id to (BUFFER . LAST-USED).")

(defvar romacs-agent-browser--late (make-hash-table)
  "What pages did while no tool waited on them, for their next answer:
page id to its lines, oldest first.")

(defvar romacs-agent-browser--last (make-hash-table)
  "The last answer each page gave: page id to what it answered.")

(defvar romacs-agent-browser--watches nil
  "Oldest first.  Only the running head of each page receives events.
Each entry is (PAGE . WATCH), WATCH a plist the
events update (`romacs-agent-browser--heard').")

;;;; Deciding (pure)

(defun romacs-agent-browser--set-hidden (page buffer)
  "Record PAGE's hidden BUFFER, or nil when shown or closed."
  (if buffer (puthash page (cons buffer (float-time)) romacs-agent-browser--opened)
    (remhash page romacs-agent-browser--opened)))

(defun romacs-agent-browser--clip-url (url)
  "URL, cut to `romacs-agent-browser--url-limit' characters; a long data:
URL as its media type and size."
  (cond ((not (stringp url)) url)
        ((and (string-prefix-p "data:" url t) (> (length url) 60))
         (let ((bytes (string-bytes url)))
           (format "%s\u2026(%s)" (substring url 0 (min 40 (1+ (or (string-search "," url) 39))))
                   (if (< bytes 1000) (format "%d B" bytes) (format "%.1f kB" (/ bytes 1000.0))))))
        ((> (length url) romacs-agent-browser--url-limit)
         (concat (substring url 0 (1- romacs-agent-browser--url-limit)) "\u2026"))
        (t url)))

(defun romacs-agent-browser--title (title state)
  "A page's TITLE as its document says it, else as its STATE does, as
the browser lists it."
  (if (string-empty-p (or title "")) (plist-get state :title) title))

(defun romacs-agent-browser--mark-focus (fields focus)
  "FIELDS, lines, with the one of the element FOCUS, a line, marked
focused."
  (let ((ref (and focus (car (split-string focus " ")))))
    (mapcar (lambda (line) (if (and ref (string-prefix-p (concat ref " ") line)) (concat line " [focused]") line))
            fields)))

(defun romacs-agent-browser--add-events (answer told)
  "Add the events and focus in TOLD to ANSWER."
  (when (plist-get told :questions) (puthash "dialogs" (string-join (plist-get told :questions) "\n") answer))
  (when (plist-get told :opened) (puthash "opened" (vconcat (plist-get told :opened)) answer))
  (when (plist-get told :downloads) (puthash "downloads" (string-join (plist-get told :downloads) "\n") answer))
  (when (plist-get told :mailto) (puthash "mailto" (string-join (plist-get told :mailto) "\n") answer))
  (when (plist-get told :focus) (puthash "focus" (plist-get told :focus) answer)))

(defun romacs-agent-browser--shown (visible state &optional answer)
  "Whether a VISIBLE page in STATE can render, as JSON.  Tell ANSWER why."
  (let ((reason (and visible (plist-get (romacs-browser-status) :headless))))
    (when (and reason answer) (puthash "headless" reason answer))
    (if (and visible state (not reason) (not (plist-get state :dead))) t :false)))

(defun romacs-agent-browser--page-object (page state head &optional note)
  "Describe PAGE from STATE and HEAD with NOTE and any settled refusal."
  (let* ((failure (unless (or (plist-get state :loading) (plist-get state :dead)) (plist-get state :error)))
         (url (or (plist-get failure :url) (plist-get head :url) (plist-get state :url)))
         (answer (romacs-mcp--object "page" page "url" (or (romacs-agent-browser--clip-url url) :null)
                                     "title" (or (romacs-agent-browser--title (plist-get head :title) state) :null)
                                     "loading" (if (plist-get state :loading) t :false))))
    (when failure
      (setq note (string-join (delq nil (list (format "The load failed (net error %d)" (plist-get failure :code)) note)) ". ")))
    (when note (puthash "note" note answer))
    answer))

(defun romacs-agent-browser--read-object (page state read)
  "PAGE's READ and latest STATE as a snapshot."
  (romacs-agent-browser--with-read (romacs-agent-browser--page-object page state read) read))

(defun romacs-agent-browser--answer-object (page state head note told before fields)
  "PAGE's answer: its URL and title as its document's HEAD (as
`romacs-browser-read-head' gives it) says them, else as its STATE does,
whether it loads, and NOTE; what it TOLD, a plist: the :questions it
answered, the pages it :opened (objects), its :downloads, the :mailto
links it followed, which compose for the user alone, and the
element that has the :focus, lines; what changed since
the head BEFORE an act (a new document with the same URL is new
content, and a fill alone changes fields), and the act's FIELDS, lines."
  (let* ((note (or note (and (plist-get state :dead) (romacs-agent-browser--note '(:gone dead) 'done))))
         (answer (romacs-agent-browser--page-object page state head note)))
    (let* ((buffer (romacs-browser-page-buffer page))
           (window (and buffer (get-buffer-window buffer 'visible))))
      (puthash "shown" (romacs-agent-browser--shown window state answer) answer))
    (when before
      (puthash "changed" (cond ((null head) "unknown")
                               ((not (equal (plist-get head :url) (plist-get before :url))) "url")
                               ((not (equal (plist-get head :token) (plist-get before :token))) "content")
                               ((/= (plist-get head :mutations) (plist-get before :mutations)) "content")
                               ((not (equal (plist-get head :dialogId) (plist-get before :dialogId))) "content")
                               ((or fields (not (equal (plist-get head :inputs) (plist-get before :inputs)))) "fields")
                               (t "nothing"))
               answer))
    (when (plist-get head :dialog) (puthash "dialog" (plist-get head :dialog) answer))
    (when fields (puthash "fields" (string-join fields "\n") answer))
    (when told (romacs-agent-browser--add-events answer told))
    answer))

(defun romacs-agent-browser--inline (watch changed dialog)
  "What the answer to WATCH reads of its page, `romacs-browser-read'
options, or nil: what its tool asked for (WATCH's :read), else, when it
is about a new document (a load the session asked for that did not
become a download, or an act whose answer says CHANGED \"url\"), its
outline, and when it opened a DIALOG, the elements, the dialog's first."
  (let ((read (plist-get watch :read)))
    (cond ((eq read 'none) nil)
          (read read)
          ((plist-get watch :downloaded) nil)
          ((or (eq (plist-get watch :kind) 'session) (equal changed "url"))
           (list :include "outline" :budget romacs-agent-browser--outline-budget))
          (dialog (list :include "elements" :from 0 :budget romacs-agent-browser--dialog-budget)))))

(defun romacs-agent-browser--with-read (answer read)
  "ANSWER, an object, with what READ (`romacs-browser-read''s) has but
the head, and notes of READ's error (no section, or no read), of a
section it took by its words and of matches with only some of them."
  (cl-loop for (key value) on read by #'cddr
           unless (memq key '(:url :title :mutations :inputs :quiet :token :focus :dialogId :error :sectionBy :matchBy))
           do (puthash (substring (symbol-name key) 1) (if (null value) :null value) answer))
  (let* ((error (plist-get read :error))
         (most (plist-get read :matchBy))
         (notes (delq nil (list (gethash "note" answer)
                                (if (equal error "no-section")
                                    "No such section, nor one with its words: the outline lists them"
                                  error)
                                (and (plist-get read :sectionBy)
                                     "No heading has that name: this is the stretch where its words occur most")
                                (and most (format "No place has all %d words near each other: these have %d of them"
                                                  (elt most 1) (elt most 0)))))))
    (when notes (puthash "note" (string-join notes ". ") answer)))
  answer)

(defun romacs-agent-browser--late-line (label line)
  "LINE, of what a page did, as what came after the answer LABEL."
  (if label (format "after %s: %s" label line) line))

(defun romacs-agent-browser--question-name (plist)
  "The message or kind of question PLIST, if known."
  (let ((text (plist-get plist :message)))
    (when plist (if (string-empty-p (or text "")) (format "%s" (plist-get plist :type)) text))))

(defun romacs-agent-browser--heard (watch type plist)
  "Return WATCH after its page's event TYPE with PLIST.
:gone records how the page ended, :asked a question for the user,
:popped a new page or mail link, :downloaded a new download."
  (let ((watch (copy-sequence watch)))
    (pcase type
      ('start-failed (plist-put watch :gone (cons type (plist-get plist :message))))
      ((or 'crashed 'dead 'closed)
       (if (consp (plist-get watch :gone)) watch (plist-put watch :gone type)))
      ('prompt (if (eq (plist-get plist :type) 'download) watch
                 (plist-put watch :asked (romacs-agent-browser--question-name plist))))
      ((or 'popup 'mailto) (plist-put watch :popped t))
      ('download (plist-put (plist-put watch :downloaded t) :look-at nil))
      (_ watch))))

(defun romacs-agent-browser--began-p (watch count)
  "Whether COUNT has risen since WATCH began acting."
  (> (or count 0) (or (plist-get watch :navigations) 0)))

(defun romacs-agent-browser--load (watch state ended now)
  "Return a future deadline, an expiry reason, or nil if WATCH can settle now.
ENDED is the session's load result.  An act owns only a new navigation,
even if the page STATE still says loading at NOW."
  (let* ((session (eq (plist-get watch :kind) 'session))
         (began (romacs-agent-browser--began-p watch (plist-get state :navigations)))
         (before (plist-get watch :from))
         (until (plist-get watch :until)))
    (cond ((or (plist-get watch :gone) (plist-get watch :asked) (plist-get watch :downloaded)) nil)
          ((plist-get watch :requested)
           (let ((by (or (plist-get watch :until-start) until))) (if (< now by) by 'requested)))
          ((or (and session (not ended)) (and (or session began) (plist-get state :loading)))
           (if (< now until) until 'late))
          ((or session began (plist-get watch :popped)
               (and before (not (equal before (plist-get state :url))))) nil)
          ((< now (or (plist-get watch :until-start) 0)) (plist-get watch :until-start)))))

(defconst romacs-agent-browser--asking "The page asks the user, who answers in Romacs")

(defun romacs-agent-browser--note (watch verdict)
  "What the answer to WATCH, ending as VERDICT, says besides the page."
  (let ((gone (plist-get watch :gone)))
    (cond ((eq gone 'closed) "The page closed")
          ((consp gone) (if (string-empty-p (or (cdr gone) "")) "The browser could not start" (cdr gone)))
          (gone "The page crashed, or its browser ended: open it again")
          ((plist-get watch :asked)
           (concat romacs-agent-browser--asking ": " (plist-get watch :asked)))
          ((eq verdict 'requested) "Download requested; no file yet")
          ((eq verdict 'late) (format "Still loading after %d s" romacs-agent-browser--load-seconds)))))

(defun romacs-agent-browser--question-line (plist ok &optional text)
  "The line that tells a page's question PLIST, answered OK or not, a
prompt accepted with TEXT."
  (format "%s: %s (%s)" (plist-get plist :type)
          (or (plist-get plist :message) (plist-get plist :url) (plist-get plist :origin) "")
          (cond ((not ok) "dismissed")
                ((eq (plist-get plist :type) 'prompt) (format "accepted: %S" (or text "")))
                (t "accepted"))))

(defun romacs-agent-browser--question-answer (plist policy)
  "Whether a hidden page answers its question PLIST yes, by POLICY, an
act's dialog argument or nil: an alert and leaving a page yes, a confirm
and a prompt as POLICY says, no by default, the rest no (a download is
not asked)."
  (pcase (plist-get plist :type)
    ('alert t)
    ('before-unload (not (equal policy "dismiss")))
    ((or 'confirm 'prompt) (equal policy "accept"))))

(defun romacs-agent-browser--stopped-note (left action acted &optional reason done keys)
  "Report fills DONE, fills LEFT, ACTION attempted when ACTED and unsent KEYS.
REASON distinguishes a quit and a refused call from an open dialog."
  (let* ((name (lambda (step) (format "fill %d" (car step))))
         (steps (append (mapcar name left)
                        (and action (or (not acted) (memq reason '(not-sent blocked partial))) (list action))
                        (and keys (list keys)))))
    (cond (done (format "Already sent: %s; not done: %s" (mapconcat name done ", ") (string-join steps ", ")))
          ((null steps) nil)
          ((memq reason '(not-sent blocked))
           (format "Not done: %s. %s" (string-join steps ", ")
                   (if (eq reason 'blocked) "A dialog interrupted the act" "The page waits for an answer to its question")))
          (t (format "%s interrupted %s%s%s" (if (eq reason 'quit) "C-g" "A dialog") (car steps)
                     (if (cdr steps) (format "; not done: %s" (string-join (cdr steps) ", ")) "")
                     (if (memq reason '(interrupted partial)) ". Check the page before trying again" ""))))))

(defun romacs-agent-browser--act-start (action did asked)
  "How long the answer to ACTION, which DID (`romacs-browser-read-act''s
plist), waits for a load to start; ASKED when a question stopped it."
  (cond (asked romacs-agent-browser--question-start)
        ((and (equal action "click")
              (or (plist-get did :loads) (plist-get did :opens) (plist-get did :routes) (plist-get did :downloads)))
         romacs-agent-browser--click-start)
        ((equal action "press") romacs-agent-browser--press-start)
        (t 0)))

(defun romacs-agent-browser--routed-p (watch head)
  "Whether WATCH routed to a new URL in the same document, per HEAD.
Document tokens distinguish a real replacement from load notifications
during a route.  Without tokens, use the navigation count."
  (let* ((before (plist-get watch :before))
         (url (plist-get before :url))
         (token (plist-get before :token)))
    (and (plist-get watch :routes) url
         (if (and token (plist-get head :token))
             (equal token (plist-get head :token))
           (not (romacs-agent-browser--began-p watch (plist-get watch :looked))))
         (not (equal (car (split-string (plist-get head :url) "#"))
                     (car (split-string url "#")))))))

(defun romacs-agent-browser--new-document-p (url before)
  "Whether loading URL leaves a page at URL BEFORE (nil for a new page)
for a new document, unless it becomes a download: neither about:blank
nor another fragment of BEFORE's."
  (and url (not (equal url "about:blank"))
       (not (and before (string-search "#" url)
                 (equal (car (split-string url "#")) (car (split-string before "#")))))))

(defun romacs-agent-browser--same-document-p (watch head)
  "Whether a load WATCH waits for left its page's document, HEAD's, as it
was: a navigation that became a download, or none."
  (let ((before (plist-get watch :before)))
    (and (plist-get watch :new-document)
         (if before
             (equal (plist-get head :token) (plist-get before :token))
           (member (plist-get head :url) '("" "about:blank"))))))

(defun romacs-agent-browser--settle (watch head now)
  "Whether WATCH's page, whose document's HEAD is as it is at NOW, has
settled: t, else when to look again, a `float-time', or `capped' at
WATCH's :settle-by.  Wait while the document is empty or busy.
Otherwise it settles once its document had no change for
`romacs-agent-browser--quiet' milliseconds; a load that left the
document as it was, once a download started; a page a click routed
\(`romacs-agent-browser--routed-p'), once its title is no longer the one
before, else once the document was quiet
`romacs-agent-browser--title-wait' milliseconds more.  Quiet counts from
WATCH's :since at the earliest: a document quiet before the act or load,
as a router's is, has not settled after it."
  (let ((quiet (let ((since (plist-get watch :since)))
                 (if since (min (plist-get head :quiet) (max 0 (round (* 1000 (- now since)))))
                   (plist-get head :quiet))))
        (by (plist-get watch :settle-by)))
    (cond ((>= now by) 'capped)
          ((< quiet romacs-agent-browser--quiet) (min by (+ now (/ (- romacs-agent-browser--quiet quiet) 1000.0))))
          ((or (plist-get head :pending)
               (and (romacs-agent-browser--same-document-p watch head) (not (plist-get watch :downloaded)))
               (and (romacs-agent-browser--routed-p watch head)
                    (equal (plist-get head :title) (plist-get (plist-get watch :before) :title))
                    (< quiet (+ romacs-agent-browser--quiet romacs-agent-browser--title-wait))))
           (min by (+ now romacs-agent-browser--look-again)))
          (t t))))

(defun romacs-agent-browser--settle-note (watch head)
  "What the answer to WATCH says of its page, HEAD's, once it settled:
nil, but for a page a click routed that kept its title, which may be
the one before."
  (and (romacs-agent-browser--routed-p watch head)
       (equal (plist-get head :title) (plist-get (plist-get watch :before) :title))
       "The page's title may be the one before: it did not change"))

;;;; Waiting

(defun romacs-agent-browser--state (page)
  "PAGE's state, or nil once the browser forgot it."
  (ignore-errors (romacs-browser-page-state page)))

(defun romacs-agent-browser--tell (page key value &optional line)
  "Have the answer a tool waits on PAGE for tell VALUE among its KEY
\(:questions, :opened, :downloads, :mailto); when none waits, the page's next
answer tells LINE (VALUE when nil) as what came after its last."
  (let ((watch (romacs-agent-browser--owner page)))
    (if watch
        (romacs-agent-browser--put watch key (append (plist-get (cdr watch) key) (list value))
                                   :untold (cons (or line value) (plist-get (cdr watch) :untold)))
      (romacs-agent-browser--later page (gethash page romacs-agent-browser--last) (or line value)))))

(defun romacs-agent-browser--later (page label line)
  "Keep LINE from PAGE for the answer after LABEL."
  (let ((late (append (gethash page romacs-agent-browser--late) (list (romacs-agent-browser--late-line label line)))))
    (puthash page (last late romacs-agent-browser--late-limit) romacs-agent-browser--late)))

(defun romacs-agent-browser--take-late (page)
  "The lines PAGE's next answer tells as `earlier', now told."
  (prog1 (gethash page romacs-agent-browser--late) (remhash page romacs-agent-browser--late)))

(defun romacs-agent-browser--opened-object (opened)
  "The page OPENED, (PAGE . URL), as an answer tells it: its id, and its
URL and title as its state says them, else the URL it opened at."
  (let ((state (romacs-agent-browser--state (car opened))))
    (romacs-mcp--object "page" (car opened)
                        "url" (romacs-agent-browser--clip-url
                               (if (member (plist-get state :url) '(nil "" "about:blank")) (cdr opened) (plist-get state :url)))
                        "title" (or (plist-get state :title) ""))))

(defun romacs-agent-browser--head (page &optional timeout focus)
  "PAGE's document head (`romacs-browser-read-head'), with the line of
the element that has the focus when FOCUS, in TIMEOUT seconds at most
\(`romacs-agent-browser--head-seconds' when nil), or nil when PAGE is
gone, dead, held by a question it asks the user, or slow."
  (let ((state (romacs-agent-browser--state page)))
    (and state (not (plist-get state :dead))
         (ignore-errors (romacs-browser-read-head page (or timeout romacs-agent-browser--head-seconds) focus)))))

(defconst romacs-agent-browser--unreadable "The page did not respond. Try browser_snapshot.")

(defun romacs-agent-browser--question-note (page)
  "Name PAGE's question when the user has to answer it."
  (unless (gethash page romacs-agent-browser--opened)
    (require 'romacs-browser-dialogs)
    (let ((name (romacs-agent-browser--question-name (romacs-browser-dialogs-pending page))))
      (if name (concat romacs-agent-browser--asking ": " name) romacs-agent-browser--asking))))

(defun romacs-agent-browser--attempt (function page &rest arguments)
  "Read PAGE with FUNCTION and ARGUMENTS.  Retry only self-answered questions."
  (condition-case err (apply function page arguments)
    (romacs-browser-asking
     (if-let* ((note (romacs-agent-browser--question-note page))) (cons 'asked note) 'timeout))
    (error (if (equal err '(error "Timed out waiting for the browser")) 'timeout (cons 'failed err)))))

(defun romacs-agent-browser--look-time (end now limit)
  "Bound a look at NOW by END, giving one final look its usual LIMIT.
A late timer must still observe the document at the deadline."
  (if (< now end) (min (- end now) limit) limit))

(defun romacs-agent-browser--match-step (result last gone end now began)
  "Next find operation at NOW after RESULT begun at BEGAN.
Keep LAST until END unless GONE."
  (cond (gone (list 'finish (list :error (romacs-agent-browser--note (list :gone gone) 'done))))
        ((eq (car-safe result) 'asked) (list 'finish (list :error (cdr result))))
        ((eq (car-safe result) 'failed) result)
        ((and last (not (plist-get last :error))
              (or (> (or (plist-get last :elementCount) 0) 0)
                  (and (not (plist-get last :matchBy)) (> (or (plist-get last :matchCount) 0) 0))))
         (list 'finish last))
        ((>= began end)
         (list 'finish (append '(:timedOut t) (or last (list :error romacs-agent-browser--unreadable)))))
        (t (list 'retry (min end (+ now romacs-agent-browser--look-again))))))

(defun romacs-agent-browser--terminal (watch state)
  "The terminal reason for WATCH given the latest page STATE."
  (or (plist-get watch :gone) (cond ((null state) 'closed) ((plist-get state :dead) 'dead))))

(defun romacs-agent-browser--reading (watch head)
  "Return the read options for WATCH after HEAD."
  (let ((before (plist-get watch :before)))
    (romacs-agent-browser--inline
     watch (and before (not (equal (plist-get head :url) (plist-get before :url))) "url")
     (and (plist-get head :dialogId) (not (equal (plist-get head :dialogId) (plist-get before :dialogId)))))))

(defun romacs-agent-browser--settled (watch head read now began)
  "Next operation on WATCH at NOW after HEAD and READ begun at BEGAN.
Retry misses until the final look.  Its head can supersede the last
readable one, but a timeout must not erase that one."
  (let* ((by (plist-get watch :settle-by))
         (miss (or (eq head 'timeout) (eq read 'timeout)))
         (best (if (eq head 'timeout) (plist-get watch :last-head) head))
         (fault (cond ((eq (car-safe head) 'failed) (cdr head))
                      ((eq (car-safe read) 'failed) (cdr read)))))
    (cond
     (fault (list 'finish nil nil (format "The page could not be read: %s" (error-message-string fault))))
     ((not head) (list 'head (romacs-agent-browser--look-time by now romacs-agent-browser--head-seconds)))
     ((and miss (< began by))
      (list 'retry (min by (+ now romacs-agent-browser--look-again)) best))
     ((or (not best) (eq read 'timeout)) (list 'finish best nil romacs-agent-browser--unreadable))
     (t
      (let* ((settled (romacs-agent-browser--settle watch best now))
             (options (and (not read) (romacs-agent-browser--reading watch best))))
        (cond ((numberp settled) (list 'retry settled best))
              (options (list 'read options))
              (t (list 'finish best read (romacs-agent-browser--settle-note watch best)))))))))

(defun romacs-agent-browser--stale-p (watch state head read)
  "Whether WATCH left the document it looked at, even between HEAD and READ."
  (or (and (plist-get watch :looked)
           (/= (plist-get watch :looked) (or (plist-get state :navigations) 0)))
      (when-let* ((token (and (consp read) (plist-get read :token)))
                  (best (if (eq head 'timeout) (plist-get watch :last-head) head))
                  (other (plist-get best :token)))
        (not (equal token other)))))

(defun romacs-agent-browser--decision (watch state ended head read now &optional began)
  "What WATCH needs at NOW, given current STATE and whether its load ENDED.
Reconsider both after each HEAD and inline READ, begun at BEGAN, which can park."
  (let* ((gone (romacs-agent-browser--terminal watch state))
         (load (unless gone (romacs-agent-browser--load watch state ended now)))
         (note (romacs-agent-browser--note (if gone (list :gone gone) watch) load)))
    ;; A failed open can be dead before its diagnostic edge is delivered.
    (cond ((and (eq gone 'dead) (not (plist-get watch :gone)) (eq (plist-get watch :kind) 'session)
                (not ended) (< now (plist-get watch :until)))
           (list 'load (plist-get watch :until)))
          ((and (not gone) (eq (plist-get watch :input) 'ready)
                (< now (or (plist-get watch :settle-by)
                           (+ (plist-get watch :until-start) romacs-agent-browser--settle-seconds))))
           '(resume))
          ((or note (plist-get watch :not-sent)) (list 'finish nil nil note))
          ((eq (car-safe head) 'asked) (list 'finish nil nil (cdr head)))
          ((eq (car-safe read) 'asked) (list 'finish nil nil (cdr read)))
          ((numberp load) (list 'load load))
          ((romacs-agent-browser--stale-p watch state head read) '(reset))
          ((romacs-agent-browser--early-p watch now) '(early))
          ((not (plist-get watch :settle-by))
           (list 'begin (+ now (if (plist-get watch :routes) romacs-agent-browser--route-seconds
                                 romacs-agent-browser--settle-seconds))))
          (t (romacs-agent-browser--settled watch head read now (or began now))))))

(defun romacs-agent-browser--reply (watch state head read note)
  "Publish the final STATE, HEAD, READ and NOTE of WATCH with its events."
  (let* ((page (car watch))
         (w (cdr watch))
         (state (cond ((eq (plist-get w :gone) 'closed) nil)
                      ((and (plist-get state :error) (or (plist-get w :downloaded) (plist-get w :gone)))
                       (plist-put (copy-sequence state) :error nil))
                      (t state)))
         (interrupted (and (plist-get w :interrupted) (not (or (plist-get w :questions) (plist-get w :asked)))
                           (romacs-agent-browser--stopped-note nil (plist-get w :interrupted) nil 'interrupted)))
         (notes (delq nil (list (unless (and interrupted (equal note romacs-agent-browser--unreadable)) note)
                                interrupted (plist-get w :note))))
         (answer (romacs-agent-browser--answer-object
                  page state head (and notes (string-join notes ". ")) nil
                  (plist-get w :before) (romacs-agent-browser--mark-focus (plist-get w :fields) (plist-get head :focus)))))
    (when read (romacs-agent-browser--with-read answer read))
    (romacs-agent-browser--add-events
     answer (list :questions (plist-get w :questions) :downloads (plist-get w :downloads)
                  :mailto (plist-get w :mailto)
                  :opened (mapcar #'romacs-agent-browser--opened-object (plist-get w :opened))
                  :focus (and (plist-get w :press) (plist-get head :focus))))
    (when (and (memq watch romacs-agent-browser--watches) (romacs-agent-browser--wanted watch))
      (when-let* ((earlier (romacs-agent-browser--take-late page)))
        (puthash "earlier" (string-join earlier "\n") answer))
      (unless (romacs-agent-browser--terminal w state)
        (puthash page (plist-get w :label) romacs-agent-browser--last))
      (romacs-agent-browser--put watch :untold nil))
    answer))

(defun romacs-agent-browser--next-check (watch at)
  "Have WATCH's wait look again at AT, a `float-time'; nil."
  (setcdr watch (plist-put (cdr watch) :deadline at))
  (romacs-mcp-deferred-retime at)
  nil)

(defun romacs-agent-browser--early-p (watch now)
  "Whether an unrelated wake at NOW can leave WATCH asleep until its next look."
  (and (plist-get watch :look-at) (< now (or (plist-get watch :settle-by) (plist-get watch :look-at)))
       (not (plist-get watch :gone)) (not (plist-get watch :asked))
       (< now (- (plist-get watch :look-at) 0.005))))

(defun romacs-agent-browser--answer (watch)
  "Drive WATCH to its next deadline or final answer."
  (let ((page (car watch)) head read began)
    (catch 'answer
      (while (memq watch romacs-agent-browser--watches)
        (let* ((w (cdr watch))
               (state (romacs-agent-browser--state page))
               (ended (and state (eq (plist-get w :kind) 'session) (romacs-browser-load-ended page state)))
               (now (float-time)))
          (pcase (romacs-agent-browser--decision w state ended head read now began)
            ('(early) (throw 'answer nil))
            ((and step (or '(reset) '(resume) `(load ,_)))
             (romacs-agent-browser--put watch :look-at nil :last-head nil :settle-by nil :looked nil)
             (setq head nil read nil began nil)
             (when (eq (car step) 'resume)
               (romacs-agent-browser--start watch (plist-get w :retry)))
             (when (cdr step) (throw 'answer (romacs-agent-browser--next-check watch (cadr step)))))
            (`(begin ,by) (romacs-agent-browser--put watch :settle-by by :looked (or (plist-get state :navigations) 0)))
            (`(head ,timeout)
             (setq began now
                   head (romacs-agent-browser--attempt #'romacs-browser-read-head page timeout
                                                      (or (plist-get w :press) (plist-get w :fields)))))
            (`(read ,options)
             (setq read (romacs-agent-browser--attempt #'romacs-browser-read page options romacs-agent-browser--read-seconds)))
            (`(retry ,at . ,last)
             (setcdr watch (plist-put (plist-put w :look-at at) :last-head (car last)))
             (throw 'answer (romacs-agent-browser--next-check watch at)))
            (`(finish ,final ,result ,note)
             (throw 'answer (list (romacs-agent-browser--reply watch state final result note))))))))))

(defconst romacs-agent-browser--moves '("back" "forward" "reload") "Where browser_navigate goes but a URL.")

(defun romacs-agent-browser--check-move (url go state)
  "Refuse a move to URL, or GO in history, which a page's STATE cannot make."
  (cond ((and url go) (user-error "Give url or go, not both"))
        ((and (not url) (not (member go romacs-agent-browser--moves)))
         (user-error "Give url, or go: %s" (string-join romacs-agent-browser--moves ", ")))
        ((and state (equal go "back") (not (plist-get state :can-go-back))) (user-error "There is no page to go back to"))
        ((and state (equal go "forward") (not (plist-get state :can-go-forward))) (user-error "There is no page to go forward to"))))

(defun romacs-agent-browser--caller ()
  "Return the current tool's agent session id, connection or nil."
  (let ((peer (plist-get romacs-mcp--active :peer)))
    (or (and (processp peer) (process-get peer 'romacs-agent-session)) peer)))

(defun romacs-agent-browser--after-acts (pages end poll &optional cleanup closing)
  "Defer POLL with CLEANUP behind this caller's earlier acts on PAGES.
END includes the wait.  With nil END run immediately if possible.
CLOSING allows a single dead page whose buffer can still be closed."
  (let* ((caller (and romacs-mcp-serving (romacs-agent-browser--caller)))
         (ahead (and caller (cl-loop for w in romacs-agent-browser--watches
                                     when (and (memq (car w) pages) (equal (plist-get (cdr w) :caller) caller))
                                     collect w)))
         (by (or end (+ (float-time) romacs-agent-browser--load-seconds))))
    (if (not (or ahead end)) (car (funcall poll))
      (romacs-mcp-defer
       (lambda ()
         ;; A timer's with-local-quit would turn quit into a pending poll and repeat its effects.
         (condition-case nil
             (progn
               (when ahead
                 (when (>= (float-time) by) (user-error "Timed out waiting for an earlier browser_act"))
                 (dolist (page pages)
                   (when-let* ((gone (romacs-agent-browser--terminal nil (romacs-agent-browser--state page))))
                     (unless (and closing (eq gone 'dead))
                       (user-error "Page %s closed or died while waiting for browser_act" page))))
                 (unless (cl-some (lambda (w) (plist-get (cdr w) :caller)) ahead) (setq ahead nil)))
               (unless ahead (funcall poll)))
           (quit (user-error "Browser call interrupted"))))
       (if ahead by (float-time)) cleanup))))

(defun romacs-agent-browser--owner (page)
  "The oldest watch on PAGE, once its turn has begun."
  (let ((watch (assq page romacs-agent-browser--watches)))
    (unless (functionp (plist-get (cdr watch) :run)) watch)))

(defun romacs-agent-browser--put (watch &rest pairs)
  "Update WATCH with PAIRS, keeping events received across waits."
  (while pairs (setcdr watch (plist-put (cdr watch) (pop pairs) (pop pairs)))))

(defun romacs-agent-browser--watch (page kind start &rest more)
  "Join PAGE's line as KIND with START seconds to start a load.
MORE holds the request and its events.  A queued :run is a function,
then performing or withdrawn while on the stack, then nil."
  (let* ((now (float-time))
         (watch (cons page (append (list :kind kind :until (+ now romacs-agent-browser--load-seconds)
                                         :until-start (+ now (or start romacs-agent-browser--load-seconds)))
                                   more (list :since now :wanted (romacs-mcp-call-wanted-function))))))
    (when-let* ((first (assq page romacs-agent-browser--watches)))
      (romacs-agent-browser--put watch :queue-by (+ now 30) :behind (plist-get (cdr first) :label)))
    (setq romacs-agent-browser--watches (nconc romacs-agent-browser--watches (list watch)))
    watch))

(defun romacs-agent-browser--unwatch (watch)
  "Release WATCH and wake the next turn.  A performer releases itself."
  (if (memq (plist-get (cdr watch) :run) '(performing withdrawn))
      (romacs-agent-browser--put watch :run 'withdrawn)
    (let ((first (eq watch (assq (car watch) romacs-agent-browser--watches))))
      (when (and first (not (eq (plist-get (cdr watch) :gone) 'closed)))
        (dolist (line (reverse (plist-get (cdr watch) :untold)))
          (romacs-agent-browser--later (car watch) (plist-get (cdr watch) :label) line)))
      (setq romacs-agent-browser--watches (delq watch romacs-agent-browser--watches))
      (when (or (plist-get (cdr watch) :caller) (and first (assq (car watch) romacs-agent-browser--watches)))
        (romacs-agent-browser--put watch :caller nil)
        (romacs-mcp-deferred-wake)))))

(defun romacs-agent-browser--wanted (watch)
  "Whether WATCH can still act for its original caller."
  (let ((wanted (plist-get (cdr watch) :wanted)))
    (and (not (eq (plist-get (cdr watch) :run) 'withdrawn))
         (or (not wanted) (funcall wanted)))))

(defun romacs-agent-browser--step-page (watch)
  "Page of WATCH, stopping before another input if it lost its caller or page."
  (let ((page (car watch)))
    (unless (romacs-agent-browser--wanted watch) (throw 'stopped 'withdrawn))
    (when (romacs-agent-browser--terminal (cdr watch) (romacs-agent-browser--state page))
      (throw 'stopped 'gone))
    page))

(defun romacs-agent-browser--start (watch run)
  "Give WATCH its turn.  Only the turn running RUN may release it now."
  (let ((inhibit-quit t))
    (romacs-agent-browser--put watch :run 'performing :until-start nil :note "No input was sent")
    (unwind-protect
        (catch 'stopped
          (let ((inhibit-quit nil))
            (romacs-agent-browser--step-page watch)
            (funcall run watch))
          ;; Only a refused first call may be replayed, and then only once.
          (let ((w (cdr watch)))
            (romacs-agent-browser--put watch :retry (and (eq (plist-get w :input) 'refused)
                                                         (not (plist-get w :retry)) run)
                                       :until (+ (float-time) romacs-agent-browser--load-seconds))))
      (let ((wanted (romacs-agent-browser--wanted watch)))
        (romacs-agent-browser--put watch :run nil)
        (unless wanted (romacs-agent-browser--unwatch watch))))))

(defun romacs-agent-browser--refused (page state note)
  "Answer a request refused on PAGE with STATE and NOTE, taking no events."
  (list (romacs-agent-browser--answer-object page state nil (concat note "; nothing was done") nil nil nil)))

(defun romacs-agent-browser--advance (watch)
  "Start WATCH once at the front of its page's line, then await its answer."
  (let* ((page (car watch))
         (w (cdr watch))
         (by (plist-get w :queue-by))
         (run (plist-get w :run))
         (state (and run (romacs-agent-browser--state page)))
         (first (and run (assq page romacs-agent-browser--watches))))
    (cond
     ((and run (romacs-agent-browser--terminal nil state))
      (romacs-agent-browser--refused page state (if state "The page died" "The page closed")))
     ((and run by (>= (float-time) by))
      (romacs-agent-browser--refused page state
                                    (format "Page %s is busy with %s" page
                                            (if (eq watch first) (plist-get w :behind)
                                              (plist-get (cdr first) :label)))))
     ((and run (not (eq watch first)))
      (romacs-agent-browser--next-check watch by))
     (t
      (when run (romacs-agent-browser--start watch run))
      (romacs-agent-browser--answer watch)))))

(defun romacs-agent-browser--poll (watch)
  "Advance WATCH, answering even if the user quits the wait."
  (condition-case nil (romacs-agent-browser--advance watch)
    (quit
     (let ((state (romacs-agent-browser--state (car watch))))
       (if (functionp (plist-get (cdr watch) :run))
           (romacs-agent-browser--refused (car watch) state "The user quit the wait (C-g)")
         (list (romacs-agent-browser--reply watch state nil nil "The user quit the wait (C-g)")))))))

(defun romacs-agent-browser--wait (watch &optional display)
  "Run DISPLAY for a new page under WATCH, deferring an MCP act from the start."
  ;; A page can ask inside the first input.  Its prompt must be able to
  ;; admit another request, so release MCP admission before that input.
  (let ((later (and romacs-mcp-serving (eq (plist-get (cdr watch) :kind) 'act))) deferred)
    (unwind-protect
        (let ((now (unless later
                     (let ((inhibit-quit nil))
                       (when display (funcall display))
                       (romacs-agent-browser--poll watch)))))
          (if now (car now)
            (setq deferred (romacs-mcp-defer
                            (lambda () (romacs-agent-browser--poll watch))
                            (if later (float-time) (plist-get (cdr watch) :deadline))
                            (lambda () (romacs-agent-browser--unwatch watch))))))
      (unless deferred (romacs-agent-browser--unwatch watch)))))

(defun romacs-agent-browser--admit (page kind run &rest more)
  "Register PAGE's KIND and MORE before RUN can wait or receive an event."
  (let ((inhibit-quit t))
    (romacs-agent-browser--wait
     (apply #'romacs-agent-browser--watch page kind nil :run run :claim-mail t more))))

(defun romacs-agent-browser--move (watch target go preview)
  "Move WATCH's page to TARGET or by GO, reloading an unchanged PREVIEW."
  (let* ((page (car watch))
         (before (romacs-agent-browser--head page))
         (state (romacs-agent-browser--state (romacs-agent-browser--step-page watch)))
         (previous (plist-get state :url))
         (reload (and preview (not (plist-get state :error)) (equal target previous))))
    (romacs-agent-browser--check-move target go state)
    (romacs-agent-browser--put watch :since (float-time) :before before :note nil
                               :new-document (or reload (equal go "reload")
                                                 (romacs-agent-browser--new-document-p target previous)))
    (if (and target (not reload))
        (romacs-browser-navigate page target)
      (romacs-browser--go page (if reload 'reload (intern go))))))

(provide 'romacs-agent-browser-wait)
;;; romacs-agent-browser-wait.el ends here
