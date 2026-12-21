;;; romacs-agent-diagnose.el --- What an agent's failed Lisp likely means -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Agents write Elisp from GNU habits.  When an agent's romacs_eval
;; fails, its answer is the error's message and then the error as data,
;; one JSON line (`romacs-agent-diagnose-text'): the error's symbol and
;; data, the failing form or evaluated call preview, the frames from the
;; signal out to the call
;; (each function and its arguments, printed short, a secret's redacted),
;; and, when the error matches a pattern agents fall into
;; (`romacs-agent-diagnose-patterns'), its likely cause, the next step
;; the Romacs way, and the `romacs-dev-guide' query that says more.
;; Between the specialized patterns and the name guesses comes what the
;; image itself knows of the error (`romacs-debug-explain').
;;
;; The frames and that explanation are kept as the signal is made,
;; before anything unwinds (`romacs-agent-diagnose-call'), and only of a
;; signal no handler of the agent's own code takes.  Lexical frames
;; have no locals here.  romacs_debug_inspect, the busy
;; evaluator's stack, is answered by the relay and the VM, not here.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-absent)
(require 'romacs-agent-budget)
(require 'romacs-debug-explain)

(defconst romacs-agent-diagnose--frame-limit 12
  "The frames an error's data shows, innermost first.")

(defconst romacs-agent-diagnose--bytes 8192
  "The most bytes a diagnosis's JSON line takes: past them, its outer
frames go first, then all of them.")

(defconst romacs-agent-diagnose--answer-bytes 131072
  "The most bytes an answer may take as JSON, as `romacs-mcp--output-limit'
sends one: a message that leaves no room for its diagnosis goes alone.")

(defconst romacs-agent-diagnose--envelope-bytes 3072
  "Bytes an answer's JSON-RPC envelope may take beside its text: the
wrapper and a request id of up to 1024 bytes (`romacs-mcp--id-limit').")

(defconst romacs-agent-diagnose--waits
  '(sleep-for sit-for accept-process-output call-process call-process-region
    process-file romacs--call-process-run)
  "The functions a call waits in synchronously, holding the main VM.")

(defconst romacs-agent-diagnose--secret
  "auth-source\\|password\\|passwd\\|secret\\|token\\|api[_-]?key\\|credential"
  "What makes a printed argument a secret, redacted, in any case.")

(defconst romacs-agent-diagnose--explanation-chars 400
  "The most characters an explanation's :cause or :next keeps, so a
diagnosis keeps its frames within `romacs-agent-diagnose--bytes'.")

(defvar romacs-agent-diagnose--frames nil
  "The frames of the last signal that left the agent's code, as
`romacs-agent-diagnose--frames-of' prints them.")

(defvar romacs-agent-diagnose--explanation nil
  "What the image knew of the last signal that left the agent's code,
as `romacs-agent-diagnose--explain' keeps it: nil, or a plist of :cause,
:next and :guide strings.")

(defun romacs-agent-diagnose--secret-p (text)
  "Whether TEXT reads as a secret (`romacs-agent-diagnose--secret')."
  (let ((case-fold-search t)) (string-match-p romacs-agent-diagnose--secret text)))

(defun romacs-agent-diagnose--print (value)
  "VALUE printed short, a long string cut before it is printed, or
redacted when it reads as a secret."
  (let* ((print-length 6) (print-level 3) (print-escape-newlines t)
         (value (if (and (stringp value) (> (length value) 100)) (substring value 0 100) value))
         (text (truncate-string-to-width (prin1-to-string value) 100 nil nil "...")))
    (if (romacs-agent-diagnose--secret-p text) "<redacted>" text)))

(defun romacs-agent-diagnose--print-all (values)
  "VALUES each printed (`romacs-agent-diagnose--print'), and a value that
follows a key that reads as a secret, a symbol (:token SECRET) or a
string (\"token\" SECRET), redacted."
  (let ((secret nil))
    (mapcar (lambda (value)
              (prog1 (if secret "<redacted>" (romacs-agent-diagnose--print value))
                (setq secret (and (or (symbolp value) (stringp value))
                                  (romacs-agent-diagnose--secret-p (format "%s" value))))))
            values)))

(defun romacs-agent-diagnose--frames-of (frames)
  "FRAMES (`backtrace-frames') from the signal out to the agent's code's
call, each (:fn FUNCTION :args ARGUMENTS :evald BOOL) printed: the
recorder's frame dropped, and the evaluation's own
\(`romacs-mcp-eval-string', the budget's) cut.  A function whose name
reads as a secret has its arguments redacted."
  (cl-loop for (evald function arguments) in (cdr frames)
           for name = (if (symbolp function) function (romacs-agent-diagnose--print function))
           until (memq name '(romacs-mcp-eval-string romacs-agent-diagnose--run))
           collect (list :fn name
                         :args (if (romacs-agent-diagnose--secret-p (format "%s" name)) (list "<redacted>")
                                 (append (romacs-agent-diagnose--print-all (seq-take arguments 6))
                                         (when (nthcdr 6 arguments) (list "..."))))
                         :evald (and evald t))
           into kept
           finally return (seq-take (if (eq (plist-get (car (last kept)) :fn) 'eval) (butlast kept) kept)
                                    romacs-agent-diagnose--frame-limit)))

(defun romacs-agent-diagnose--frame-parts (frame)
  "Decode FRAME into (FUNCTION ARGS EVALD).
Accepts internal (:fn FUNCTION :args ARGS :evald BOOL) plists and public
\(FUNCTION . ARGS) pairs, whose printed arguments are treated as evaluated."
  (if (and (eq (car frame) :fn) (plist-member frame :args))
      (list (plist-get frame :fn) (plist-get frame :args) (and (plist-get frame :evald) t))
    (list (car frame) (cdr frame) t)))

(defun romacs-agent-diagnose--clip (text limit)
  "Bound TEXT for transport, rejecting sensitive content before clipping."
  (when (and (stringp text) (not (romacs-agent-diagnose--secret-p text)))
    (truncate-string-to-width text limit nil nil "...")))

(defun romacs-agent-diagnose--explain (err frames)
  "Explain ERR in its first named frame, stopping at the evaluator.
Retain a safe :cause even when an optional :next or :guide is rejected."
  (when-let* (((memq 'error (get (car err) 'error-conditions)))
              (tail (cl-member-if-not (lambda (f) (eq (cadr f) 'signal)) (cdr frames)))
              (frame (car tail))
              (caller (cadr tail))
              (said (if (or (not (symbolp (cadr frame)))
                            (memq (cadr frame) '(romacs-mcp-eval-string romacs-agent-diagnose--run)))
                        (romacs-debug-explain err)
                      (romacs-debug-explain-context
                       err (cadr frame) (and (car frame) (nth 2 frame))
                       (cadr caller) (and (car caller) (nth 2 caller)))))
              (limit romacs-agent-diagnose--explanation-chars)
              (cause (romacs-agent-diagnose--clip (plist-get said :cause) limit))
              ((or (null (plist-get said :next)) (stringp (plist-get said :next)))))
    (list :cause cause
          :site (romacs-agent-diagnose--clip (plist-get said :site) limit)
          :next (romacs-agent-diagnose--clip (plist-get said :next) limit)
          :guide (romacs-agent-diagnose--clip (plist-get said :guide) 96))))

(defun romacs-agent-diagnose--record (err)
  "Keep the frames of the signal ERR being made (`romacs-agent-diagnose--frames')
and what the image knows of it (`romacs-agent-diagnose--explanation'):
none when they cannot be read, as the signal must go on as it was."
  (let ((frames (ignore-errors (backtrace-frames #'romacs-agent-diagnose--record))))
    (setq romacs-agent-diagnose--frames (ignore-errors (romacs-agent-diagnose--frames-of frames))
          romacs-agent-diagnose--explanation
          (ignore-errors (romacs-agent-diagnose--explain err frames)))))

(defun romacs-agent-diagnose--run (run)
  "Call RUN, keeping the frames of a signal that leaves it."
  (handler-bind (((error quit) #'romacs-agent-diagnose--record))
    (funcall run)))

;;; The patterns

(defun romacs-agent-diagnose--deadline (err frames)
  "A call past its budget: a synchronous wait on its stack held the main
VM, or, with none there, the work itself took that long."
  (when (eq (car err) 'romacs-agent-deadline)
    (if-let* ((wait (cl-find-if (lambda (frame) (memq (car frame) romacs-agent-diagnose--waits))
                                frames)))
        (list :cause (format "a synchronous wait in `%s' held the main VM past budgetMs" (car wait))
              :next "start a timer (run-at-time), a process sentinel or a worker VM (isolate-spawn), \
return at once, and read its result in a later call"
              :guide "sleep-for")
      (list :cause "the code computed past budgetMs on the main VM, with no wait on its stack"
            :next "run the work in a worker VM (isolate-spawn), or in chunks from timers (run-at-time), \
and read its result in a later call; or give it a larger budgetMs"
            :guide "isolate-spawn"))))

(defun romacs-agent-diagnose--absent (err _frames)
  "A GNU primitive Romacs leaves out by design (`romacs-absent-functions')."
  (when-let* (((memq 'void-function (get (car err) 'error-conditions)))
              (instead (alist-get (cadr err) romacs-absent-functions)))
    (list :cause (format "`%s' is absent from Romacs by design" (cadr err))
          :next instead :guide (symbol-name (cadr err)))))

(defun romacs-agent-diagnose--argument (string)
  "STRING as a step's argument: printed when short and no secret, else
a placeholder, so a step never echoes more than it shows."
  (let ((shown (romacs-agent-diagnose--print string)))
    (if (or (> (length string) 80) (equal shown "<redacted>")) "ID-OR-TITLE" shown)))

(defun romacs-agent-diagnose--session-type (err _frames)
  "A session's id or title given where its record is wanted."
  (when (and (eq (car err) 'wrong-type-argument) (eq (cadr err) 'romacs-agent)
             (stringp (nth 2 err)))
    (list :cause "a session's id or title was given where its record (a `romacs-agent') is wanted"
          :next (let ((name (romacs-agent-diagnose--argument (nth 2 err))))
                  (format "(romacs-agent-find %s) gives the record; (romacs-agent-info %s) the session as a plist"
                          name name))
          :guide "romacs-agent-find")))

(defun romacs-agent-diagnose--agent-internal (err _frames)
  "Point a missing session reader at the public API."
  (when (and (eq (car err) 'void-function) (symbolp (cadr err))
             (string-prefix-p "romacs-agent-" (symbol-name (cadr err))))
    (let ((loaded (featurep 'romacs-agent-api)))
      (list :cause (format "`%s' is no function here.%s" (cadr err)
                           (if loaded "" " The public session API library is not loaded."))
            :next (concat (unless loaded "For session queries, (require 'romacs-agent-api) first. ")
                          "For session metadata check whether (romacs-agent-info SESSION) is available.")
            :guide "romacs-agent-info"))))

(defun romacs-agent-diagnose--explained (_err _frames)
  "What the image knew of the signal as it was made
\(`romacs-agent-diagnose--explanation'): a fact, ahead of name guesses."
  romacs-agent-diagnose--explanation)

(defun romacs-agent-diagnose--library (symbol)
  "The library whose name is the longest `-' prefix of SYMBOL's that
names one, when it is not loaded (no feature, no `load-history' entry),
else nil."
  (let ((parts (split-string (symbol-name symbol) "-" t)) found)
    (while (and parts (not found))
      (let ((name (string-join parts "-")))
        (when (locate-library name)
          (setq found (if (or (featurep (intern name))
                              (load-history-filename-element (load-history-regexp name)))
                          'loaded name))))
      (setq parts (butlast parts)))
    (and (stringp found) found)))

(defun romacs-agent-diagnose--unloaded (err _frames)
  "A function of a library not loaded yet: a missing `require'."
  (when-let* (((memq (car err) '(void-function invalid-function)))
              ((symbolp (cadr err)))
              ((cadr err))
              (library (romacs-agent-diagnose--library (cadr err))))
    (list :cause (format "`%s' is likely defined by the library %s, which is not loaded" (cadr err) library)
          :next (format "(require '%s) first" library)
          :guide (symbol-name (cadr err)))))

(defun romacs-agent-diagnose--not-a-function (err _frames)
  "A macro or a non-function called as a function."
  (when (and (eq (car err) 'invalid-function) (null (cadr err)))
    (list :cause "something called is not a function: a macro given to funcall, apply or mapcar, \
or a list or number first in a call"
          :next "write a macro as a form, (MACRO ...), or wrap it in a lambda; check the car of the failing form")))

(defvar romacs-agent-diagnose-patterns
  '(romacs-agent-diagnose--deadline romacs-agent-diagnose--absent romacs-agent-diagnose--session-type
    romacs-agent-diagnose--explained romacs-agent-diagnose--agent-internal
    romacs-agent-diagnose--unloaded romacs-agent-diagnose--not-a-function)
  "Functions that say what an agent's failed Lisp likely means, the first
to answer wins: each called with the error (SYMBOL . DATA) and its frames
\((FUNCTION . PRINTED-ARGUMENTS) ..., innermost first), returning nil or a
plist of :cause, :next (the Romacs way) and :guide (a `romacs-dev-guide'
query).")

;;; The diagnosis

(defun romacs-agent-diagnose--form (err frames)
  "The failing form or evaluated call preview of ERR, printed: the call
of a missing function, else the innermost call on FRAMES but `signal'.
Evaluated frames print as `fn(args)' so evaluated argument values are
distinguished from unevaluated forms `(fn args)'."
  (when (and (eq (car err) 'wrong-type-argument) (eq (cadr err) 'sequencep)
             (eq (car (romacs-agent-diagnose--frame-parts (car frames))) 'romacs--concat-list)
             (eq (car (romacs-agent-diagnose--frame-parts (cadr frames))) 'mapconcat))
    ;; Preview the public call while preserving the complete frame list.
    (setq frames (cdr frames)))
  (cond
   ((and (eq (car err) 'void-variable) (symbolp (cadr err)))
    (romacs-agent-diagnose--print (cadr err)))
   ((and (memq (car err) '(void-function romacs-absent-by-design)) (cadr err) (symbolp (cadr err)))
    (format "(%s ...)" (cadr err)))
   (t
    (when-let* ((parts (cl-loop for frame in frames
                                for parts = (romacs-agent-diagnose--frame-parts frame)
                                unless (eq (car parts) 'signal) return parts)))
      (pcase-let ((`(,fn ,args ,evald) parts))
        (if evald
            (format "%s(%s)" fn (string-join args " "))
          (format "(%s)" (string-join (cons (format "%s" fn) args) " "))))))))

(defun romacs-agent-diagnose (err &optional frames)
  "What ERR, an error (SYMBOL . DATA) an agent's Lisp failed with, likely
means, as a plist: :error, :data, :form, :frames, :cause, :next, :guide.
FRAMES are its frames, (FUNCTION . PRINTED-ARGUMENTS) innermost first
\(or internal captured frame plists); :data and :form are printed short,
a secret's redacted.  Evaluated frame previews in :form print as
`fn(args)' rather than runnable Lisp `(fn args)'.  :cause, :next and
:guide come from the first of `romacs-agent-diagnose-patterns' that
knows ERR, nil when none does: a call past its budget (a synchronous
wait, or work), a GNU primitive absent by design, a session's id or
title passed where its record is wanted, an agent internal that is not
there, what the image knew as the signal was made, a missing `require',
a macro called as a function."
  (let* ((pairs (mapcar (lambda (frame)
                          (pcase-let ((`(,fn ,args ,_) (romacs-agent-diagnose--frame-parts frame)))
                            (cons fn args)))
                        frames))
         (found (cl-some (lambda (pattern) (funcall pattern err pairs)) romacs-agent-diagnose-patterns)))
    (list :error (car err) :data (romacs-agent-diagnose--print-all (cdr err))
          :form (or (romacs-agent-diagnose--form err frames) (plist-get found :site)) :frames pairs
          :cause (plist-get found :cause) :next (plist-get found :next) :guide (plist-get found :guide))))

(defun romacs-agent-diagnose--json (err found frames)
  "The diagnosis FOUND of ERR (`romacs-agent-diagnose'), with FRAMES, as
one line of JSON text, its Unicode decoded."
  (let ((guide (plist-get found :guide)))
    (decode-coding-string
     (json-serialize
      (list :error (symbol-name (car err)) :data (vconcat (plist-get found :data))
            :failingForm (or (plist-get found :form) :null)
            :frames (vconcat (mapcar (lambda (frame) (list :fn (format "%s" (car frame)) :args (vconcat (cdr frame))))
                                     frames))
            :locals "unavailable: lexical frames carry none"
            :likelyCause (or (plist-get found :cause) :null)
            :nextStep (or (plist-get found :next) :null)
            :devGuideQuery (if guide (format "(romacs-dev-guide %S)" guide) :null))
      :null-object :null :false-object :false)
     'utf-8)))

(defun romacs-agent-diagnose-text (err frames)
  "ERR's message, then its diagnosis (`romacs-agent-diagnose' of ERR
and FRAMES) as one line of JSON, as a failed romacs_eval answers.  The
line keeps within `romacs-agent-diagnose--bytes', its outer frames
dropped first; a message too long to leave room for it goes alone."
  (let* ((found (romacs-agent-diagnose err frames))
         (said (error-message-string err))
         (frames (plist-get found :frames))
         (line (romacs-agent-diagnose--json err found frames)))
    (while (and frames (> (string-bytes line) romacs-agent-diagnose--bytes))
      (setq frames (butlast frames) line (romacs-agent-diagnose--json err found frames)))
    (let ((text (concat said "\n" line)))
      (if (and (<= (string-bytes line) romacs-agent-diagnose--bytes)
               (< (+ (string-bytes (json-serialize text)) romacs-agent-diagnose--envelope-bytes)
                  romacs-agent-diagnose--answer-bytes))
          text
        said))))

(defun romacs-agent-diagnose-call (arguments run)
  "Call RUN within the budget ARGUMENTS give (`romacs-agent-budget-call'),
as romacs_eval runs an agent's code, and return its value.  An error that
leaves it is signalled again as an `error' whose message is its
diagnosis (`romacs-agent-diagnose-text'); a quit and a `user-error' go
on as they are."
  (let ((romacs-agent-diagnose--frames nil) (romacs-agent-diagnose--explanation nil))
    (condition-case err
        (romacs-agent-budget-call arguments (lambda () (romacs-agent-diagnose--run run)))
      (user-error (signal (car err) (cdr err)))
      ;; A diagnosis that fails to be made never hides the error.
      (error (signal 'error (list (or (ignore-errors (romacs-agent-diagnose-text err romacs-agent-diagnose--frames))
                                      (error-message-string err))))))))

(provide 'romacs-agent-diagnose)
;;; romacs-agent-diagnose.el ends here
