;;; romacs-browser-wait.el --- Browser watches, polling and late events  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Deferred browser waits driven by page events
;; (`romacs-browser-page-functions') and the pure settle/routing state
;; machine in `romacs-browser-settle.el'.  Manages per-page FIFO watch
;; turns, hidden-page records, late-event rings and quiet-DOM polling.
;; Deferred watches autoload `romacs-mcp-defer' from `romacs-mcp-peer'.

;;; Code:

(require 'cl-lib)
(require 'romacs-rpc)
(require 'romacs-browser-settle)

(declare-function romacs-browser-status "prims/browser.rs" ())
(declare-function romacs-browser-page-buffer "romacs-browser" (page))
(declare-function romacs-browser-navigate "romacs-browser" (page url))
(declare-function romacs-browser--go "prims/browser.rs" (id how))
(declare-function romacs-browser-load-ended "romacs-browser" (page &optional state))
(declare-function romacs-browser-dialogs-pending "romacs-browser-dialogs" (page))
(declare-function romacs-browser-page-state "prims/browser.rs" (id))
(declare-function romacs-browser-read-head "romacs-browser-read" (page &optional timeout focus))
(declare-function romacs-browser-read "romacs-browser-read" (page options &optional timeout))
(declare-function romacs-mcp-defer "romacs-mcp-peer" (poll &optional deadline cleanup))
(autoload 'romacs-mcp-defer "romacs-mcp-peer")
(declare-function romacs-mcp-deferred-retime "romacs-mcp-peer" (deadline))
(declare-function romacs-mcp-deferred-wake "romacs-mcp-peer" ())
(declare-function romacs-mcp-call-wanted-function "romacs-mcp" ())
(defvar romacs-mcp-serving)

(defvar romacs-browser-wait--opened (make-hash-table)
  "Hidden automated pages not yet shown: page id to (BUFFER . LAST-USED).")

(defvar romacs-browser-wait--late (make-hash-table)
  "What pages did while no watch waited on them, for their next answer:
page id to its lines, oldest first.")

(defvar romacs-browser-wait--last (make-hash-table)
  "The last answer each page gave: page id to what it answered.")

(defvar romacs-browser-wait--watches nil
  "Oldest first.  Only the running head of each page receives events.
Each entry is (PAGE . WATCH), WATCH a plist updated by page events
\(`romacs-browser-settle-heard').")

;;;; Hidden pages and answers

(defun romacs-browser-wait-set-hidden (page buffer)
  "Record PAGE's hidden BUFFER, or nil when shown or closed."
  (if buffer (puthash page (cons buffer (float-time)) romacs-browser-wait--opened)
    (remhash page romacs-browser-wait--opened)))

(defun romacs-browser-wait-hidden-p (page)
  "Return non-nil when PAGE is currently tracked as a hidden automated page."
  (and (gethash page romacs-browser-wait--opened) t))

(defun romacs-browser-wait-touch (page)
  "Update PAGE's last-used timestamp if PAGE is tracked as hidden."
  (when-let* ((kept (gethash page romacs-browser-wait--opened)))
    (setcdr kept (float-time))))

(defun romacs-browser-wait-hidden-usage ()
  "Return (PAGE . LAST-USED) for all hidden pages, using 0 for dead buffers."
  (let ((opened nil))
    (maphash (lambda (page kept)
               (push (cons page (if (buffer-live-p (car kept)) (cdr kept) 0)) opened))
             romacs-browser-wait--opened)
    opened))

(defun romacs-browser-wait-any-hidden-p ()
  "Return non-nil when at least one hidden automated page is tracked."
  (> (hash-table-count romacs-browser-wait--opened) 0))

(defun romacs-browser-wait-forget (page)
  "Drop PAGE's late, last and hidden records, returning its hidden buffer if any."
  (remhash page romacs-browser-wait--late)
  (remhash page romacs-browser-wait--last)
  (when-let* ((kept (gethash page romacs-browser-wait--opened)))
    (remhash page romacs-browser-wait--opened)
    (car kept)))

(defun romacs-browser-wait-reset ()
  "Clear wait tables and active watches."
  (clrhash romacs-browser-wait--late)
  (clrhash romacs-browser-wait--last)
  (clrhash romacs-browser-wait--opened)
  (setq romacs-browser-wait--watches nil))

(defun romacs-browser-wait-hear (page type plist)
  "Update PAGE's active watch with event TYPE and PLIST and wake waiters."
  (when-let* ((watch (romacs-browser-wait-owner page)))
    (setcdr watch (romacs-browser-settle-heard (cdr watch) type plist)))
  (when (and (assq page romacs-browser-wait--watches) (fboundp 'romacs-mcp-deferred-wake))
    (romacs-mcp-deferred-wake)))

(defun romacs-browser-wait-shown (visible state &optional answer)
  "Whether a VISIBLE page in STATE can render, as JSON.  Tell ANSWER why."
  (let ((reason (and visible (plist-get (romacs-browser-status) :headless))))
    (when (and reason answer) (puthash "headless" reason answer))
    (if (and visible state (not reason) (not (plist-get state :dead))) t :false)))

(defun romacs-browser-wait-answer-object (page state head note told before fields)
  "PAGE's answer from STATE, HEAD, NOTE, TOLD events, BEFORE head and FIELDS."
  (let* ((note (or note (and (plist-get state :dead) (romacs-browser-settle-note '(:gone dead) 'done))))
         (answer (romacs-browser-settle-page-object page state head note)))
    (let* ((buffer (romacs-browser-page-buffer page))
           (window (and buffer (get-buffer-window buffer 'visible))))
      (puthash "shown" (romacs-browser-wait-shown window state answer) answer))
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
    (when told (romacs-browser-settle-add-events answer told))
    answer))

;;;; State, events and reads

(defun romacs-browser-wait-state (page)
  "PAGE's state, or nil once the browser forgot it."
  (ignore-errors (romacs-browser-page-state page)))

(defun romacs-browser-wait-tell (page key value &optional line)
  "Have the answer a watch waits on PAGE for tell VALUE among its KEY
\(:questions, :opened, :downloads, :mailto); when none waits, the page's next
answer tells LINE (VALUE when nil) as what came after its last."
  (let ((watch (romacs-browser-wait-owner page)))
    (if watch
        (romacs-browser-wait-put watch key (append (plist-get (cdr watch) key) (list value))
                                 :untold (cons (or line value) (plist-get (cdr watch) :untold)))
      (romacs-browser-wait-later page (gethash page romacs-browser-wait--last) (or line value)))))

(defun romacs-browser-wait-later (page label line)
  "Keep LINE from PAGE for the answer after LABEL."
  (let ((late (append (gethash page romacs-browser-wait--late)
                      (list (romacs-browser-settle-late-line label line)))))
    (puthash page (last late romacs-browser-settle-late-limit) romacs-browser-wait--late)))

(defun romacs-browser-wait-take-late (page)
  "The lines PAGE's next answer tells as `earlier', now told."
  (prog1 (gethash page romacs-browser-wait--late) (remhash page romacs-browser-wait--late)))

(defun romacs-browser-wait-opened-object (opened)
  "The page OPENED, (PAGE . URL), as an answer tells it: its id, and its
URL and title as its state says them, else the URL it opened at."
  (let ((state (romacs-browser-wait-state (car opened))))
    (romacs-rpc-object "page" (car opened)
                       "url" (romacs-browser-settle-clip-url
                              (if (member (plist-get state :url) '(nil "" "about:blank")) (cdr opened) (plist-get state :url)))
                       "title" (or (plist-get state :title) ""))))

(defun romacs-browser-wait-head (page &optional timeout focus)
  "PAGE's document head (`romacs-browser-read-head'), with the line of
the element that has the focus when FOCUS, in TIMEOUT seconds at most
\(`romacs-browser-settle-head-seconds' when nil), or nil when PAGE is
gone, dead, held by a question it asks the user, or slow."
  (let ((state (romacs-browser-wait-state page)))
    (and state (not (plist-get state :dead))
         (ignore-errors (romacs-browser-read-head page (or timeout romacs-browser-settle-head-seconds) focus)))))

(defun romacs-browser-wait-question-note (page)
  "Name PAGE's question when the user has to answer it."
  (unless (gethash page romacs-browser-wait--opened)
    (require 'romacs-browser-dialogs)
    (let ((name (romacs-browser-settle-question-name (romacs-browser-dialogs-pending page))))
      (if name (concat romacs-browser-settle-asking ": " name) romacs-browser-settle-asking))))

(defun romacs-browser-wait-attempt (function page &rest arguments)
  "Read PAGE with FUNCTION and ARGUMENTS.  Retry only self-answered questions."
  (condition-case err (apply function page arguments)
    (romacs-browser-asking
     (if-let* ((note (romacs-browser-wait-question-note page))) (cons 'asked note) 'timeout))
    (error (if (equal err '(error "Timed out waiting for the browser")) 'timeout (cons 'failed err)))))

;;;; Polling and publishing

(defun romacs-browser-wait-reply (watch state head read note)
  "Publish the final STATE, HEAD, READ and NOTE of WATCH with its events."
  (let* ((page (car watch))
         (w (cdr watch))
         (state (cond ((eq (plist-get w :gone) 'closed) nil)
                      ((and (plist-get state :error) (or (plist-get w :downloaded) (plist-get w :gone)))
                       (plist-put (copy-sequence state) :error nil))
                      (t state)))
         (interrupted (and (plist-get w :interrupted) (not (or (plist-get w :questions) (plist-get w :asked)))
                           (romacs-browser-settle-stopped-note nil (plist-get w :interrupted) nil 'interrupted)))
         (notes (delq nil (list (unless (and interrupted (equal note romacs-browser-settle-unreadable)) note)
                                interrupted (plist-get w :note))))
         (answer (romacs-browser-wait-answer-object
                  page state head (and notes (string-join notes ". ")) nil
                  (plist-get w :before) (romacs-browser-settle-mark-focus (plist-get w :fields) (plist-get head :focus)))))
    (when read (romacs-browser-settle-with-read answer read))
    (romacs-browser-settle-add-events
     answer (list :questions (plist-get w :questions) :downloads (plist-get w :downloads)
                  :mailto (plist-get w :mailto)
                  :opened (mapcar #'romacs-browser-wait-opened-object (plist-get w :opened))
                  :focus (and (plist-get w :press) (plist-get head :focus))))
    (when (and (memq watch romacs-browser-wait--watches) (romacs-browser-wait-wanted watch))
      (when-let* ((earlier (romacs-browser-wait-take-late page)))
        (puthash "earlier" (string-join earlier "\n") answer))
      (unless (romacs-browser-settle-terminal w state)
        (puthash page (plist-get w :label) romacs-browser-wait--last))
      (romacs-browser-wait-put watch :untold nil))
    answer))

(defun romacs-browser-wait-next-check (watch at)
  "Have WATCH's wait look again at AT, a `float-time'; nil."
  (romacs-browser-wait-put watch :deadline at)
  (when (fboundp 'romacs-mcp-deferred-retime) (romacs-mcp-deferred-retime at))
  nil)

(defun romacs-browser-wait-answer (watch)
  "Drive WATCH to its next deadline or final answer."
  (let ((page (car watch)) head read began)
    (catch 'answer
      (while (memq watch romacs-browser-wait--watches)
        (let* ((w (cdr watch))
               (state (romacs-browser-wait-state page))
               (ended (and state (eq (plist-get w :kind) 'session) (romacs-browser-load-ended page state)))
               (now (float-time)))
          (pcase (romacs-browser-settle-decision w state ended head read now began)
            ('(early) (throw 'answer nil))
            ((and step (or '(reset) '(resume) `(load ,_)))
             (romacs-browser-wait-put watch :look-at nil :last-head nil :settle-by nil :looked nil)
             (setq head nil read nil began nil)
             (when (eq (car step) 'resume)
               (romacs-browser-wait-start watch (plist-get w :retry)))
             (when (cdr step) (throw 'answer (romacs-browser-wait-next-check watch (cadr step)))))
            (`(begin ,by) (romacs-browser-wait-put watch :settle-by by :looked (or (plist-get state :navigations) 0)))
            (`(head ,timeout)
             (setq began now
                   head (romacs-browser-wait-attempt #'romacs-browser-read-head page timeout
                                                     (or (plist-get w :press) (plist-get w :fields)))))
            (`(read ,options)
             (setq read (romacs-browser-wait-attempt #'romacs-browser-read page options romacs-browser-settle-read-seconds)))
            (`(retry ,at . ,last)
             (romacs-browser-wait-put watch :look-at at :last-head (car last))
             (throw 'answer (romacs-browser-wait-next-check watch at)))
            (`(finish ,final ,result ,note)
             (throw 'answer (list (romacs-browser-wait-reply watch state final result note))))))))))

;;;; Watch queue and admission

(defun romacs-browser-wait-check-move (url go state)
  "Refuse a move to URL, or GO in history, which a page's STATE cannot make."
  (cond ((and url go) (user-error "Give url or go, not both"))
        ((and (not url) (not (member go romacs-browser-settle-moves)))
         (user-error "Give url, or go: %s" (string-join romacs-browser-settle-moves ", ")))
        ((and state (equal go "back") (not (plist-get state :can-go-back))) (user-error "There is no page to go back to"))
        ((and state (equal go "forward") (not (plist-get state :can-go-forward))) (user-error "There is no page to go forward to"))))

(defun romacs-browser-wait-after-acts (pages end poll &optional cleanup closing caller)
  "Defer POLL with CLEANUP behind CALLER's earlier acts on PAGES.
END includes the wait.  With nil END run immediately if possible.
CLOSING allows a single dead page whose buffer can still be closed."
  (let* ((caller (and (bound-and-true-p romacs-mcp-serving) caller))
         (ahead (and caller (cl-loop for w in romacs-browser-wait--watches
                                     when (and (memq (car w) pages) (equal (plist-get (cdr w) :caller) caller))
                                     collect w)))
         (by (or end (+ (float-time) romacs-browser-settle-load-seconds))))
    (if (not (or ahead end)) (car (funcall poll))
      (romacs-mcp-defer
       (lambda ()
         ;; A timer's with-local-quit would turn quit into a pending poll and repeat its effects.
         (condition-case nil
             (progn
               (when ahead
                 (when (>= (float-time) by) (user-error "Timed out waiting for an earlier browser_act"))
                 (dolist (page pages)
                   (when-let* ((gone (romacs-browser-settle-terminal nil (romacs-browser-wait-state page))))
                     (unless (and closing (eq gone 'dead))
                       (user-error "Page %s closed or died while waiting for browser_act" page))))
                 (unless (cl-some (lambda (w) (plist-get (cdr w) :caller)) ahead) (setq ahead nil)))
               (unless ahead (funcall poll)))
           (quit (user-error "Browser call interrupted"))))
       (if ahead by (float-time)) cleanup))))

(defun romacs-browser-wait-owner (page)
  "The oldest watch on PAGE, once its turn has begun."
  (let ((watch (assq page romacs-browser-wait--watches)))
    (unless (functionp (plist-get (cdr watch) :run)) watch)))

(defun romacs-browser-wait-put (watch &rest pairs)
  "Update WATCH with PAIRS, keeping events received across waits."
  (while pairs (setcdr watch (plist-put (cdr watch) (pop pairs) (pop pairs)))))

(defun romacs-browser-wait-watch (page kind start &rest more)
  "Join PAGE's line as KIND with START seconds to start a load.
MORE holds the request and its events.  A queued :run is a function,
then performing or withdrawn while on the stack, then nil."
  (let* ((now (float-time))
         (wanted (and (fboundp 'romacs-mcp-call-wanted-function) (romacs-mcp-call-wanted-function)))
         (watch (cons page (append (list :kind kind :until (+ now romacs-browser-settle-load-seconds)
                                         :until-start (+ now (or start romacs-browser-settle-load-seconds)))
                                   more (list :since now :wanted wanted)))))
    (when-let* ((first (assq page romacs-browser-wait--watches)))
      (romacs-browser-wait-put watch :queue-by (+ now 30) :behind (plist-get (cdr first) :label)))
    (setq romacs-browser-wait--watches (nconc romacs-browser-wait--watches (list watch)))
    watch))

(defun romacs-browser-wait-unwatch (watch)
  "Release WATCH and wake the next turn.  A performer releases itself."
  (if (memq (plist-get (cdr watch) :run) '(performing withdrawn))
      (romacs-browser-wait-put watch :run 'withdrawn)
    (let ((first (eq watch (assq (car watch) romacs-browser-wait--watches))))
      (when (and first (not (eq (plist-get (cdr watch) :gone) 'closed)))
        (dolist (line (reverse (plist-get (cdr watch) :untold)))
          (romacs-browser-wait-later (car watch) (plist-get (cdr watch) :label) line)))
      (setq romacs-browser-wait--watches (delq watch romacs-browser-wait--watches))
      (when (or (plist-get (cdr watch) :caller) (and first (assq (car watch) romacs-browser-wait--watches)))
        (romacs-browser-wait-put watch :caller nil)
        (when (fboundp 'romacs-mcp-deferred-wake) (romacs-mcp-deferred-wake))))))

(defun romacs-browser-wait-wanted (watch)
  "Whether WATCH can still act for its original caller."
  (let ((wanted (plist-get (cdr watch) :wanted)))
    (and (not (eq (plist-get (cdr watch) :run) 'withdrawn))
         (or (not wanted) (funcall wanted)))))

(defun romacs-browser-wait-step-page (watch)
  "Page of WATCH, stopping before another input if it lost its caller or page."
  (let ((page (car watch)))
    (unless (romacs-browser-wait-wanted watch) (throw 'stopped 'withdrawn))
    (when (romacs-browser-settle-terminal (cdr watch) (romacs-browser-wait-state page))
      (throw 'stopped 'gone))
    page))

(defun romacs-browser-wait-start (watch run)
  "Give WATCH its turn.  Only the turn running RUN may release it now."
  (let ((inhibit-quit t))
    (romacs-browser-wait-put watch :run 'performing :until-start nil :note "No input was sent")
    (unwind-protect
        (catch 'stopped
          (let ((inhibit-quit nil))
            (romacs-browser-wait-step-page watch)
            (funcall run watch))
          ;; Only a refused first call may be replayed, and then only once.
          (let ((w (cdr watch)))
            (romacs-browser-wait-put watch :retry (and (eq (plist-get w :input) 'refused)
                                                       (not (plist-get w :retry)) run)
                                     :until (+ (float-time) romacs-browser-settle-load-seconds))))
      (let ((wanted (romacs-browser-wait-wanted watch)))
        (romacs-browser-wait-put watch :run nil)
        (unless wanted (romacs-browser-wait-unwatch watch))))))

(defun romacs-browser-wait-refused (page state note)
  "Answer a request refused on PAGE with STATE and NOTE, taking no events."
  (list (romacs-browser-wait-answer-object page state nil (concat note "; nothing was done") nil nil nil)))

(defun romacs-browser-wait-advance (watch)
  "Start WATCH once at the front of its page's line, then await its answer."
  (let* ((page (car watch))
         (w (cdr watch))
         (by (plist-get w :queue-by))
         (run (plist-get w :run))
         (state (and run (romacs-browser-wait-state page)))
         (first (and run (assq page romacs-browser-wait--watches))))
    (cond
     ((and run (romacs-browser-settle-terminal nil state))
      (romacs-browser-wait-refused page state (if state "The page died" "The page closed")))
     ((and run by (>= (float-time) by))
      (romacs-browser-wait-refused page state
                                   (format "Page %s is busy with %s" page
                                           (if (eq watch first) (plist-get w :behind)
                                             (plist-get (cdr first) :label)))))
     ((and run (not (eq watch first)))
      (romacs-browser-wait-next-check watch by))
     (t
      (when run (romacs-browser-wait-start watch run))
      (romacs-browser-wait-answer watch)))))

(defun romacs-browser-wait-poll (watch)
  "Advance WATCH, answering even if the user quits the wait."
  (condition-case nil (romacs-browser-wait-advance watch)
    (quit
     (let ((state (romacs-browser-wait-state (car watch))))
       (if (functionp (plist-get (cdr watch) :run))
           (romacs-browser-wait-refused (car watch) state "The user quit the wait (C-g)")
         (list (romacs-browser-wait-reply watch state nil nil "The user quit the wait (C-g)")))))))

(defun romacs-browser-wait-run (watch &optional display)
  "Run DISPLAY for a new page under WATCH, deferring an MCP act from the start."
  ;; A page can ask inside the first input.  Its prompt must be able to
  ;; admit another request, so release MCP admission before that input.
  (let ((later (and (bound-and-true-p romacs-mcp-serving) (eq (plist-get (cdr watch) :kind) 'act))) deferred)
    (unwind-protect
        (let ((now (unless later
                     (let ((inhibit-quit nil))
                       (when display (funcall display))
                       (romacs-browser-wait-poll watch)))))
          (if now (car now)
            (setq deferred (romacs-mcp-defer
                            (lambda () (romacs-browser-wait-poll watch))
                            (if later (float-time) (plist-get (cdr watch) :deadline))
                            (lambda () (romacs-browser-wait-unwatch watch))))))
      (unless deferred (romacs-browser-wait-unwatch watch)))))

(defun romacs-browser-wait-admit (page kind run &rest more)
  "Register PAGE's KIND and MORE before RUN can wait or receive an event."
  (let ((inhibit-quit t))
    (romacs-browser-wait-run
     (apply #'romacs-browser-wait-watch page kind nil :run run :claim-mail t more))))

(defun romacs-browser-wait-move (watch target go preview)
  "Move WATCH's page to TARGET or by GO, reloading an unchanged PREVIEW."
  (let* ((page (car watch))
         (before (romacs-browser-wait-head page))
         (state (romacs-browser-wait-state (romacs-browser-wait-step-page watch)))
         (previous (plist-get state :url))
         (reload (and preview (not (plist-get state :error)) (equal target previous))))
    (romacs-browser-wait-check-move target go state)
    (romacs-browser-wait-put watch :since (float-time) :before before :note nil
                             :new-document (or reload (equal go "reload")
                                               (romacs-browser-settle-new-document-p target previous)))
    (if (and target (not reload))
        (romacs-browser-navigate page target)
      (romacs-browser--go page (if reload 'reload (intern go))))))

(provide 'romacs-browser-wait)
;;; romacs-browser-wait.el ends here
