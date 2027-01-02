;;; romacs-browser-settle.el --- Browser settle, routing and answer shaping  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Pure state transitions, timing decisions and answer shaping for
;; automated browser operations (`romacs-browser-wait.el' and
;; `romacs-browser-auto.el').  No page, hook or timer is touched here.

;;; Code:

(require 'cl-lib)
(require 'romacs-rpc)

(defconst romacs-browser-settle-load-seconds 30 "Seconds a tool waits for a load before it answers anyway.")

(defconst romacs-browser-settle-click-start 2
  "Seconds a click's load, or the page it opens, has to start once the
click said it would.")

(defconst romacs-browser-settle-press-start 0.2 "Seconds a key press's answer waits for a load to start.")

(defconst romacs-browser-settle-question-start 1
  "Seconds an act a question stopped waits for it, and for a load to
start once it is answered.")

(defconst romacs-browser-settle-answered-start 0.3 "Seconds a load has to start once a hidden page's question is answered.")

(defconst romacs-browser-settle-quiet 150 "Milliseconds a document goes unchanged before an answer counts it settled.")

(defconst romacs-browser-settle-seconds 1.5
  "Seconds an answer waits at most for its page to settle, but one a
click routed (`romacs-browser-settle-route-seconds').")

(defconst romacs-browser-settle-route-seconds 2.5
  "Seconds an answer waits at most for a page a click routed to settle,
and take its new title.")

(defconst romacs-browser-settle-title-wait 1500
  "Milliseconds after its document went quiet an answer waits at most for
the new title of a page a click routed to another URL: a router may
fetch the page that long before it renders it.")

(defconst romacs-browser-settle-head-seconds 0.5
  "Seconds a wait gives its page to say its head: the editor waits
meanwhile.")

(defconst romacs-browser-settle-look-again 0.1
  "Seconds between two looks at a page that settles.")

(defconst romacs-browser-settle-read-seconds 1
  "Seconds an answer gives its page to be read: the editor waits meanwhile.")

(defconst romacs-browser-settle-outline-budget 1500
  "Bytes of outline an answer about a new document gives at most.")

(defconst romacs-browser-settle-dialog-budget 2000
  "Bytes of elements an answer about a dialog it opened gives at most.")

(defconst romacs-browser-settle-url-limit 200 "Characters of a URL an answer gives at most.")

(defconst romacs-browser-settle-late-limit 20 "Lines of what came late one page keeps at most.")

(defconst romacs-browser-settle-asking
  "The page asks the user, who answers in Romacs"
  "Notice text when a browser page opens a user-facing dialog.")

(defconst romacs-browser-settle-unreadable
  "The page did not respond. Try browser_snapshot."
  "Notice text when a settled page cannot be read right away.")

(defconst romacs-browser-settle-moves '("back" "forward" "reload") "Where navigation goes besides a URL.")

;;;; Shaping

(defun romacs-browser-settle-clip-url (url)
  "URL, cut to `romacs-browser-settle-url-limit' characters; a long data:
URL as its media type and size."
  (cond ((not (stringp url)) url)
        ((and (string-prefix-p "data:" url t) (> (length url) 60))
         (let ((bytes (string-bytes url)))
           (format "%s\u2026(%s)" (substring url 0 (min 40 (1+ (or (string-search "," url) 39))))
                   (if (< bytes 1000) (format "%d B" bytes) (format "%.1f kB" (/ bytes 1000.0))))))
        ((> (length url) romacs-browser-settle-url-limit)
         (concat (substring url 0 (1- romacs-browser-settle-url-limit)) "\u2026"))
        (t url)))

(defun romacs-browser-settle-title (title state)
  "A page's TITLE as its document says it, else as its STATE does, as
the browser lists it."
  (if (string-empty-p (or title "")) (plist-get state :title) title))

(defun romacs-browser-settle-mark-focus (fields focus)
  "FIELDS, lines, with the one of the element FOCUS, a line, marked
focused."
  (let ((ref (and focus (car (split-string focus " ")))))
    (mapcar (lambda (line) (if (and ref (string-prefix-p (concat ref " ") line)) (concat line " [focused]") line))
            fields)))

(defun romacs-browser-settle-add-events (answer told)
  "Add the events and focus in TOLD to ANSWER."
  (when (plist-get told :questions) (puthash "dialogs" (string-join (plist-get told :questions) "\n") answer))
  (when (plist-get told :opened) (puthash "opened" (vconcat (plist-get told :opened)) answer))
  (when (plist-get told :downloads) (puthash "downloads" (string-join (plist-get told :downloads) "\n") answer))
  (when (plist-get told :mailto) (puthash "mailto" (string-join (plist-get told :mailto) "\n") answer))
  (when (plist-get told :focus) (puthash "focus" (plist-get told :focus) answer)))

(defun romacs-browser-settle-page-object (page state head &optional note)
  "Describe PAGE from STATE and HEAD with NOTE and any settled refusal."
  (let* ((failure (unless (or (plist-get state :loading) (plist-get state :dead)) (plist-get state :error)))
         (url (or (plist-get failure :url) (plist-get head :url) (plist-get state :url)))
         (answer (romacs-rpc-object "page" page "url" (or (romacs-browser-settle-clip-url url) :null)
                                    "title" (or (romacs-browser-settle-title (plist-get head :title) state) :null)
                                    "loading" (if (plist-get state :loading) t :false))))
    (when failure
      (setq note (string-join (delq nil (list (format "The load failed (net error %d)" (plist-get failure :code)) note)) ". ")))
    (when note (puthash "note" note answer))
    answer))

(defun romacs-browser-settle-read-object (page state read)
  "PAGE's READ and latest STATE as a snapshot."
  (romacs-browser-settle-with-read (romacs-browser-settle-page-object page state read) read))

(defun romacs-browser-settle-inline (watch changed dialog)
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
           (list :include "outline" :budget romacs-browser-settle-outline-budget))
          (dialog (list :include "elements" :from 0 :budget romacs-browser-settle-dialog-budget)))))

(defun romacs-browser-settle-with-read (answer read)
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

(defun romacs-browser-settle-late-line (label line)
  "LINE, of what a page did, as what came after the answer LABEL."
  (if label (format "after %s: %s" label line) line))

(defun romacs-browser-settle-question-name (plist)
  "The message or kind of question PLIST, if known."
  (let ((text (plist-get plist :message)))
    (when plist (if (string-empty-p (or text "")) (format "%s" (plist-get plist :type)) text))))

;;;; Transitions and decisions

(defun romacs-browser-settle-heard (watch type plist)
  "Return WATCH after its page's event TYPE with PLIST.
:gone records how the page ended, :asked a question for the user,
:popped a new page or mail link, :downloaded a new download."
  (let ((watch (copy-sequence watch)))
    (pcase type
      ('start-failed (plist-put watch :gone (cons type (plist-get plist :message))))
      ((or 'crashed 'dead 'closed)
       (if (consp (plist-get watch :gone)) watch (plist-put watch :gone type)))
      ('prompt (if (eq (plist-get plist :type) 'download) watch
                 (plist-put watch :asked (romacs-browser-settle-question-name plist))))
      ((or 'popup 'mailto) (plist-put watch :popped t))
      ('download (plist-put (plist-put watch :downloaded t) :look-at nil))
      (_ watch))))

(defun romacs-browser-settle-began-p (watch count)
  "Whether COUNT has risen since WATCH began acting."
  (> (or count 0) (or (plist-get watch :navigations) 0)))

(defun romacs-browser-settle-load (watch state ended now)
  "Return a future deadline, an expiry reason, or nil if WATCH can settle now.
ENDED is the session's load result.  An act owns only a new navigation,
even if the page STATE still says loading at NOW."
  (let* ((session (eq (plist-get watch :kind) 'session))
         (began (romacs-browser-settle-began-p watch (plist-get state :navigations)))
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

(defun romacs-browser-settle-note (watch verdict)
  "What the answer to WATCH, ending as VERDICT, says besides the page."
  (let ((gone (plist-get watch :gone)))
    (cond ((eq gone 'closed) "The page closed")
          ((consp gone) (if (string-empty-p (or (cdr gone) "")) "The browser could not start" (cdr gone)))
          (gone "The page crashed, or its browser ended: open it again")
          ((plist-get watch :asked)
           (concat romacs-browser-settle-asking ": " (plist-get watch :asked)))
          ((eq verdict 'requested) "Download requested; no file yet")
          ((eq verdict 'late) (format "Still loading after %d s" romacs-browser-settle-load-seconds)))))

(defun romacs-browser-settle-question-line (plist ok &optional text)
  "The line that tells a page's question PLIST, answered OK or not, a
prompt accepted with TEXT."
  (format "%s: %s (%s)" (plist-get plist :type)
          (or (plist-get plist :message) (plist-get plist :url) (plist-get plist :origin) "")
          (cond ((not ok) "dismissed")
                ((eq (plist-get plist :type) 'prompt) (format "accepted: %S" (or text "")))
                (t "accepted"))))

(defun romacs-browser-settle-question-answer (plist policy)
  "Whether a hidden page answers its question PLIST yes, by POLICY, an
act's dialog argument or nil: an alert and leaving a page yes, a confirm
and a prompt as POLICY says, no by default, the rest no (a download is
not asked)."
  (pcase (plist-get plist :type)
    ('alert t)
    ('before-unload (not (equal policy "dismiss")))
    ((or 'confirm 'prompt) (equal policy "accept"))))

(defun romacs-browser-settle-stopped-note (left action acted &optional reason done keys)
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

(defun romacs-browser-settle-act-start (action did asked)
  "How long the answer to ACTION, which DID (`romacs-browser-read-act''s
plist), waits for a load to start; ASKED when a question stopped it."
  (cond (asked romacs-browser-settle-question-start)
        ((and (equal action "click")
              (or (plist-get did :loads) (plist-get did :opens) (plist-get did :routes) (plist-get did :downloads)))
         romacs-browser-settle-click-start)
        ((equal action "press") romacs-browser-settle-press-start)
        (t 0)))

(defun romacs-browser-settle-routed-p (watch head)
  "Whether WATCH routed to a new URL in the same document, per HEAD.
Document tokens distinguish a real replacement from load notifications
during a route.  Without tokens, use the navigation count."
  (let* ((before (plist-get watch :before))
         (url (plist-get before :url))
         (token (plist-get before :token)))
    (and (plist-get watch :routes) url
         (if (and token (plist-get head :token))
             (equal token (plist-get head :token))
           (not (romacs-browser-settle-began-p watch (plist-get watch :looked))))
         (not (equal (car (split-string (plist-get head :url) "#"))
                     (car (split-string url "#")))))))

(defun romacs-browser-settle-new-document-p (url before)
  "Whether loading URL leaves a page at URL BEFORE (nil for a new page)
for a new document, unless it becomes a download: neither about:blank
nor another fragment of BEFORE's."
  (and url (not (equal url "about:blank"))
       (not (and before (string-search "#" url)
                 (equal (car (split-string url "#")) (car (split-string before "#")))))))

(defun romacs-browser-settle-same-document-p (watch head)
  "Whether a load WATCH waits for left its page's document, HEAD's, as it
was: a navigation that became a download, or none."
  (let ((before (plist-get watch :before)))
    (and (plist-get watch :new-document)
         (if before
             (equal (plist-get head :token) (plist-get before :token))
           (member (plist-get head :url) '("" "about:blank"))))))

(defun romacs-browser-settle-step (watch head now)
  "Whether WATCH's page, whose document's HEAD is as it is at NOW, has
settled: t, else when to look again, a `float-time', or `capped' at
WATCH's :settle-by.  Wait while the document is empty or busy.
Otherwise it settles once its document had no change for
`romacs-browser-settle-quiet' milliseconds; a load that left the
document as it was, once a download started; a page a click routed
\(`romacs-browser-settle-routed-p'), once its title is no longer the one
before, else once the document was quiet
`romacs-browser-settle-title-wait' milliseconds more.  Quiet counts from
WATCH's :since at the earliest: a document quiet before the act or load,
as a router's is, has not settled after it."
  (let ((quiet (let ((since (plist-get watch :since)))
                 (if since (min (plist-get head :quiet) (max 0 (round (* 1000 (- now since)))))
                   (plist-get head :quiet))))
        (by (plist-get watch :settle-by)))
    (cond ((>= now by) 'capped)
          ((< quiet romacs-browser-settle-quiet) (min by (+ now (/ (- romacs-browser-settle-quiet quiet) 1000.0))))
          ((or (plist-get head :pending)
               (and (romacs-browser-settle-same-document-p watch head) (not (plist-get watch :downloaded)))
               (and (romacs-browser-settle-routed-p watch head)
                    (equal (plist-get head :title) (plist-get (plist-get watch :before) :title))
                    (< quiet (+ romacs-browser-settle-quiet romacs-browser-settle-title-wait))))
           (min by (+ now romacs-browser-settle-look-again)))
          (t t))))

(defun romacs-browser-settle-note-after (watch head)
  "What the answer to WATCH says of its page, HEAD's, once it settled:
nil, but for a page a click routed that kept its title, which may be
the one before."
  (and (romacs-browser-settle-routed-p watch head)
       (equal (plist-get head :title) (plist-get (plist-get watch :before) :title))
       "The page's title may be the one before: it did not change"))

(defun romacs-browser-settle-look-time (end now limit)
  "Bound a look at NOW by END, giving one final look its usual LIMIT.
A late timer must still observe the document at the deadline."
  (if (< now end) (min (- end now) limit) limit))

(defun romacs-browser-settle-match-step (result last gone end now began)
  "Next find operation at NOW after RESULT begun at BEGAN.
Keep LAST until END unless GONE."
  (cond (gone (list 'finish (list :error (romacs-browser-settle-note (list :gone gone) 'done))))
        ((eq (car-safe result) 'asked) (list 'finish (list :error (cdr result))))
        ((eq (car-safe result) 'failed) result)
        ((and last (not (plist-get last :error))
              (or (> (or (plist-get last :elementCount) 0) 0)
                  (and (not (plist-get last :matchBy)) (> (or (plist-get last :matchCount) 0) 0))))
         (list 'finish last))
        ((>= began end)
         (list 'finish (append '(:timedOut t) (or last (list :error romacs-browser-settle-unreadable)))))
        (t (list 'retry (min end (+ now romacs-browser-settle-look-again))))))

(defun romacs-browser-settle-terminal (watch state)
  "The terminal reason for WATCH given the latest page STATE."
  (or (plist-get watch :gone) (cond ((null state) 'closed) ((plist-get state :dead) 'dead))))

(defun romacs-browser-settle-reading (watch head)
  "Return the read options for WATCH after HEAD."
  (let ((before (plist-get watch :before)))
    (romacs-browser-settle-inline
     watch (and before (not (equal (plist-get head :url) (plist-get before :url))) "url")
     (and (plist-get head :dialogId) (not (equal (plist-get head :dialogId) (plist-get before :dialogId)))))))

(defun romacs-browser-settle-settled (watch head read now began)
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
     ((not head) (list 'head (romacs-browser-settle-look-time by now romacs-browser-settle-head-seconds)))
     ((and miss (< began by))
      (list 'retry (min by (+ now romacs-browser-settle-look-again)) best))
     ((or (not best) (eq read 'timeout)) (list 'finish best nil romacs-browser-settle-unreadable))
     (t
      (let* ((settled (romacs-browser-settle-step watch best now))
             (options (and (not read) (romacs-browser-settle-reading watch best))))
        (cond ((numberp settled) (list 'retry settled best))
              (options (list 'read options))
              (t (list 'finish best read (romacs-browser-settle-note-after watch best)))))))))

(defun romacs-browser-settle-stale-p (watch state head read)
  "Whether WATCH left the document it looked at, even between HEAD and READ."
  (or (and (plist-get watch :looked)
           (/= (plist-get watch :looked) (or (plist-get state :navigations) 0)))
      (when-let* ((token (and (consp read) (plist-get read :token)))
                  (best (if (eq head 'timeout) (plist-get watch :last-head) head))
                  (other (plist-get best :token)))
        (not (equal token other)))))

(defun romacs-browser-settle-early-p (watch now)
  "Whether an unrelated wake at NOW can leave WATCH asleep until its next look."
  (and (plist-get watch :look-at) (< now (or (plist-get watch :settle-by) (plist-get watch :look-at)))
       (not (plist-get watch :gone)) (not (plist-get watch :asked))
       (< now (- (plist-get watch :look-at) 0.005))))

(defun romacs-browser-settle-decision (watch state ended head read now &optional began)
  "What WATCH needs at NOW, given current STATE and whether its load ENDED.
Reconsider both after each HEAD and inline READ, begun at BEGAN, which can park."
  (let* ((gone (romacs-browser-settle-terminal watch state))
         (load (unless gone (romacs-browser-settle-load watch state ended now)))
         (note (romacs-browser-settle-note (if gone (list :gone gone) watch) load)))
    ;; A failed open can be dead before its diagnostic edge is delivered.
    (cond ((and (eq gone 'dead) (not (plist-get watch :gone)) (eq (plist-get watch :kind) 'session)
                (not ended) (< now (plist-get watch :until)))
           (list 'load (plist-get watch :until)))
          ((and (not gone) (eq (plist-get watch :input) 'ready)
                (< now (or (plist-get watch :settle-by)
                           (+ (plist-get watch :until-start) romacs-browser-settle-seconds))))
           '(resume))
          ((or note (plist-get watch :not-sent)) (list 'finish nil nil note))
          ((eq (car-safe head) 'asked) (list 'finish nil nil (cdr head)))
          ((eq (car-safe read) 'asked) (list 'finish nil nil (cdr read)))
          ((numberp load) (list 'load load))
          ((romacs-browser-settle-stale-p watch state head read) '(reset))
          ((romacs-browser-settle-early-p watch now) '(early))
          ((not (plist-get watch :settle-by))
           (list 'begin (+ now (if (plist-get watch :routes) romacs-browser-settle-route-seconds
                                 romacs-browser-settle-seconds))))
          (t (romacs-browser-settle-settled watch head read now (or began now))))))

(defun romacs-browser-settle-idle (opened now limit)
  "The pages of OPENED, an alist (PAGE . LAST-USED), unused for LIMIT
seconds at NOW."
  (cl-loop for (page . used) in opened when (>= (- now used) limit) collect page))

(provide 'romacs-browser-settle)
;;; romacs-browser-settle.el ends here
