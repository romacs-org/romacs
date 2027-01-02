;;; romacs-agent-browser.el --- The web browser MCP tools for agents  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; MCP tool registration, argument validation and caller ownership over
;; the browser automation engine in `lisp/browser/'
;; (`romacs-browser-auto.el', `romacs-browser-wait.el',
;; `romacs-browser-settle.el', `romacs-browser-cdp.el',
;; `romacs-browser-keys.el').

;;; Code:

(require 'cl-lib)
(require 'romacs-mcp)
(require 'romacs-browser-keys)
(require 'romacs-browser-settle)
(require 'romacs-browser-wait)
(require 'romacs-browser-cdp)
(require 'romacs-browser-auto)

(defconst romacs-agent-browser--includes
  '(("both" 3500 . 3000) ("outline" 20000 . 0) ("elements" 7000 . 0) ("text" 0 . 7000))
  "What browser_snapshot gives, the first the default: each with the bytes
of elements or outline and characters of text one call gives at most.")
(defconst romacs-agent-browser--find-budget 3500 "Bytes of matching elements one find gives at most.")
(defconst romacs-agent-browser--match-limit 20 "Text matches one find gives at most.")
(defconst romacs-agent-browser--href-limit 10 "Elements whose link alone has the words one find gives at most.")
(defconst romacs-agent-browser--text-limit 30000 "Characters of text one call gives at most, whatever its limit.")
(defconst romacs-agent-browser--actions '("click" "type" "press" "select" "upload") "What browser_act does.")

;;;; Checking and caller ownership

(defun romacs-agent-browser--caller ()
  "Return the current tool's agent session id, connection or nil."
  (let ((peer (plist-get romacs-mcp--active :peer)))
    (or (and (processp peer) (process-get peer 'romacs-agent-session)) peer)))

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

(defun romacs-agent-browser--fill-value (value)
  "VALUE, a fill's JSON value, as the page takes it: a string, or a boolean."
  (cond ((stringp value) value)
        ((numberp value) (number-to-string value))
        ((memq value '(t :false)) value)
        (t (user-error "A field's value is a string, a number or a boolean: %S" value))))

(defun romacs-agent-browser--fill-steps (fill)
  "FILL, a vector of [REF VALUE] pairs or nil, as a list of (REF . VALUE)
in its order, each VALUE as the page takes it."
  (cl-loop for pair across (or fill [])
           unless (and (vectorp pair) (= (length pair) 2) (natnump (aref pair 0)))
           do (user-error "fill's pairs are [ref, value]: %S" pair)
           collect (cons (aref pair 0) (romacs-agent-browser--fill-value (aref pair 1)))))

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

(defun romacs-agent-browser--page (arguments &optional dead)
  "The page ARGUMENTS name, or the one the user looks at; a dead one only when DEAD."
  (romacs-browser-auto-page (romacs-mcp-arg arguments "page") dead))

(defun romacs-agent-browser--close-pages (arguments)
  "The pages ARGUMENTS name to close, page or pages, each once and there."
  (let ((one (romacs-mcp-arg arguments "page"))
        (many (romacs-mcp-arg arguments "pages")))
    (cond ((and one many) (user-error "Give page or pages, not both"))
          (one (list (romacs-agent-browser--page arguments t)))
          ((not (and (vectorp many) (> (length many) 0) (seq-every-p #'natnump many)))
           (user-error "Give page, or pages: a list of page numbers"))
          (t (mapcar (lambda (page) (romacs-browser-auto-page page t))
                     (delete-dups (append many nil)))))))

;;;; The tools' work

(defun romacs-agent-browser--open (arguments)
  "Open or update the page ARGUMENTS name."
  (romacs-browser-auto-open (romacs-mcp-arg arguments "url")
                            (romacs-agent-browser--read-options arguments nil)
                            (romacs-mcp-arg arguments "preview")
                            (romacs-agent-browser--caller)
                            (eq (romacs-mcp-arg arguments "show") t)))

(defun romacs-agent-browser--pages (_arguments)
  "The pages there are: the user's browser buffers' and agents'."
  (romacs-browser-auto-pages (romacs-agent-browser--caller)))

(defun romacs-agent-browser--snapshot (arguments)
  "Read the page ARGUMENTS name, optionally waiting for a find match."
  (let* ((page (romacs-agent-browser--page arguments))
         (read (romacs-agent-browser--read-options arguments (caar romacs-agent-browser--includes)))
         (ms (or (romacs-mcp-arg arguments "waitMs") 0)))
    (when (eq read 'none) (user-error "include is what to read: none reads nothing"))
    (unless (and (natnump ms) (<= ms 10000)) (user-error "waitMs must be between 0 and 10000"))
    (when (and (> ms 0) (not (plist-get read :find))) (user-error "waitMs needs find"))
    (romacs-browser-auto-await-match page read ms (romacs-agent-browser--caller))))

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
    (romacs-browser-auto-act page
                             (romacs-agent-browser--fill-steps fill)
                             action ref text
                             (and (equal action "press") (romacs-browser-key-presses text))
                             files question
                             (romacs-agent-browser--read-options arguments nil)
                             (romacs-agent-browser--caller))))

(defun romacs-agent-browser--navigate (arguments &optional show)
  "Navigate as ARGUMENTS say, optionally SHOW the page first."
  (romacs-browser-auto-navigate (romacs-agent-browser--page arguments)
                                (romacs-mcp-arg arguments "url")
                                (romacs-mcp-arg arguments "go")
                                (romacs-agent-browser--read-options arguments nil)
                                (romacs-mcp-arg arguments "preview")
                                show))

(defun romacs-agent-browser--show-tool (arguments)
  "Show the page ARGUMENTS name to the user."
  (romacs-browser-auto-show-page (romacs-agent-browser--page arguments)
                                 (romacs-agent-browser--caller)))

(defun romacs-agent-browser--screenshot (arguments)
  "A PNG of what the page ARGUMENTS name shows: its file."
  (let ((page (romacs-agent-browser--page arguments)))
    (romacs-browser-cdp-call page "Page.captureScreenshot" '(:format "png") 10
                             (lambda (reply) (romacs-browser-cdp-picture page reply))
                             (romacs-agent-browser--caller))))

(defun romacs-agent-browser--eval (arguments)
  "The value of the page's script ARGUMENTS give."
  (romacs-browser-cdp-call
   (romacs-agent-browser--page arguments) "Runtime.evaluate"
   (romacs-mcp--object "expression" (romacs-mcp-arg arguments "expression")
                       "returnByValue" t "awaitPromise" t "userGesture" t)
   10 #'romacs-browser-cdp-eval-answer (romacs-agent-browser--caller)))

(defun romacs-agent-browser--cdp (arguments)
  "The result of the DevTools call ARGUMENTS give."
  (romacs-browser-cdp-call (romacs-agent-browser--page arguments)
                           (romacs-mcp-arg arguments "method")
                           (or (romacs-mcp-arg arguments "params") (romacs-mcp--object))
                           10 nil (romacs-agent-browser--caller)))

(defun romacs-agent-browser--close (arguments)
  "Close the page ARGUMENTS name, or the pages, and their buffers: none
unless all are there."
  (romacs-browser-auto-close (romacs-agent-browser--close-pages arguments)
                             (romacs-mcp-arg arguments "pages")
                             (romacs-agent-browser--caller)))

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
            ("go" . ,(romacs-mcp--object "type" "string" "enum" (vconcat romacs-browser-settle-moves))))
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
