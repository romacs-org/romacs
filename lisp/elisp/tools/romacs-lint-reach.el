;;; romacs-lint-reach.el --- Expensive work behind hot entry points  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A loop shows its own cost.  A hook hides it: the function on
;; `post-command-hook' looks cheap, and a helper two calls down starts a
;; process or walks the buffer.  Follow calls through one file, from what runs
;; often to what costs much, and report the way between them.
;;
;; Entry points are functions on hooks that run for a key, an edit or a
;; redisplay, process filters, repeating timers, and the body of a loop over
;; items.  A one-shot timer, a sentinel and a worker end the walk, as does a
;; function that takes itself off its hook: they are how such work is put off.
;; What decides whether to do so still runs each time.
;; Writing a file for each item is ordinary.  Saving everything again for each,
;; through a function that takes no argument, is not.
;;
;; What a function costs is on its symbol, so an owner declares its own:
;;
;;   (put 'my-client-call 'romacs-lint-cost '(wait . "waits for the helper"))
;;
;; and so is when a hook runs, for one of its own that runs often:
;;
;;   (put 'my-client-event-functions 'romacs-lint-hot "on every event")
;;
;; That is also how a cost crosses from one file to another.
;;
;; The walk reads source without expanding it and sees no guard, so a finding
;; is a hint: the work may already be skipped when nothing changed.  It has a
;; walker of its own because `romacs-lint--walk' stops at a macro it does not
;; know, and most bodies are inside one.
;;
;; Not seen: a hook named by a variable or set with `setq-local', a filter
;; added with `add-function', and a `while' loop over items.  A local function
;; named like one of the file's is taken for it.  Copying a buffer's text is not
;; listed: in the tree it was only ever done to small buffers.

;;; Code:

(require 'cl-lib)

(pcase-dolist
    (`(,cost . ,functions)
     '(((process . "starts a process and waits for it")
        call-process call-process-region process-file process-lines process-lines-ignore-status
        shell-command shell-command-to-string)
       ((wait . "waits in place") accept-process-output sleep-for)
       ((wait . "asks another program for the selection and waits") gui-get-selection gui-selection-value)
       ((write . "writes a file") write-region write-file with-temp-file)
       ((file . "visits a file") find-file-noselect)
       ((file . "reads a directory") directory-files directory-files-recursively file-expand-wildcards)))
  (dolist (function functions) (put function 'romacs-lint-cost cost)))

(pcase-dolist
    (`(,when . ,hooks)
     '(("after every command" post-command-hook)
       ("before every command" pre-command-hook)
       ("on every edit" after-change-functions before-change-functions post-self-insert-hook)
       ("on every scroll" window-scroll-functions)
       ("on every redisplay" pre-redisplay-functions fontification-functions jit-lock-functions)
       ("on every window change" window-configuration-change-hook window-size-change-functions
        window-buffer-change-functions window-selection-change-functions window-state-change-functions
        window-state-change-hook buffer-list-update-hook)))
  (dolist (hook hooks) (put hook 'romacs-lint-hot when)))

(defvar romacs-lint-reach--declared (make-hash-table :test #'equal)
  "What the file being read declares itself: (NAME . PROPERTY) to its value.")

(defun romacs-lint-reach--valid-p (property value)
  "Is VALUE of the shape PROPERTY takes?"
  (pcase property
    ('romacs-lint-cost (and (memq (car-safe value) '(process wait write file buffer)) (stringp (cdr value))))
    ('romacs-lint-hot (stringp value))))

(defun romacs-lint-reach--declaration (name property)
  "PROPERTY of NAME, as the file declares it or else as the machine has it."
  (let ((value (or (gethash (cons name property) romacs-lint-reach--declared) (get name property))))
    (and (romacs-lint-reach--valid-p property value) value)))

(defconst romacs-lint-reach--deferrals
  '(run-with-timer run-at-time run-with-idle-timer isolate-spawn set-process-sentinel
    set-process-filter make-process make-network-process add-hook remove-hook file-notify-add-watch
    insert-button insert-text-button make-button make-text-button buttonize widget-create propertize
    put-text-property define-key keymap-set local-set-key global-set-key url-retrieve setq setq-local)
  "Calls that keep a function argument for later instead of calling it.")

(defconst romacs-lint-reach--loops
  '(dolist pcase-dolist seq-doseq mapc mapcar mapcan mapconcat maphash
    seq-do seq-map seq-filter seq-remove cl-remove-if cl-remove-if-not cl-loop)
  "Loops that visit every item of a collection.")

;;;; What one form costs

(defun romacs-lint-reach--whole-p (args)
  "Are ARGS the bounds of the whole buffer?"
  (and (member (car args) '((point-min) 1)) (equal (cadr args) '(point-max))))

(defun romacs-lint-reach--finds-p (test form)
  "Does TEST hold for FORM or a form inside it?"
  (or (funcall test form)
      (and (consp form) (not (eq (car form) 'quote))
           (let (found)
             (while (and (consp form) (not found))
               (setq found (romacs-lint-reach--finds-p test (pop form))))
             found))))

(defun romacs-lint-reach--line-walk-p (test)
  "Does loop TEST move by lines for as long as they match, with no bound?"
  (cl-flet ((uses (heads) (romacs-lint-reach--finds-p (lambda (form) (memq (car-safe form) heads)) test)))
    (and (uses '(forward-line)) (uses '(looking-at looking-at-p)) (not (uses '(< <= > >=))))))

(defun romacs-lint-reach--buffer-cost (form)
  "How FORM walks the whole buffer, or nil."
  (pcase form
    ((or '(font-lock-ensure) `(font-lock-ensure . ,(pred romacs-lint-reach--whole-p)))
     '(buffer . "fontifies the whole buffer"))
    (`(overlays-in . ,(pred romacs-lint-reach--whole-p)) '(buffer . "visits every overlay in the buffer"))
    (`(,(or 'syntax-ppss 'syntax-propertize) (point-max)) '(buffer . "parses to the end of the buffer"))
    (`(while ,(pred romacs-lint-reach--line-walk-p) . ,_) '(buffer . "walks lines with no bound"))))

(defun romacs-lint-reach--cost (form)
  "What calling FORM costs, as (KIND . WORDS), or nil."
  (pcase form
    ;; Destination 0 and a command ending in `&' start the process without waiting.
    ((or `(,(or 'call-process 'process-file) ,_ ,_ 0 . ,_) `(call-process-region ,_ ,_ ,_ ,_ 0 . ,_)
         `(shell-command ,(and (pred stringp) (pred (string-match-p "&[ \t]*\\'"))) . ,_))
     nil)
    (_ (romacs-lint-reach--declaration (car form) 'romacs-lint-cost))))

;;;; What one form reaches

(defun romacs-lint-reach--function (form)
  "The function FORM names or is, as a symbol or a list of body forms."
  (pcase form
    (`(,(or 'quote 'function) ,(and name (pred symbolp) (pred identity))) name)
    ((or `(,(or 'lambda 'pcase-lambda) ,_ . ,(and body (pred proper-list-p))) `(function (lambda ,_ . ,(and body (pred proper-list-p))))) body)
    (`(apply-partially ,function . ,_) (romacs-lint-reach--function function))))

(defun romacs-lint-reach--entry (form)
  "When FORM has a function run often, as (WHEN . FUNCTION), or nil."
  (pcase form
    (`(add-hook (quote ,(and hook (pred symbolp))) ,function . ,_)
     (when-let* ((when (romacs-lint-reach--declaration hook 'romacs-lint-hot)))
       (cons when (romacs-lint-reach--function function))))
    (`(jit-lock-register ,function . ,_) (cons "on every redisplay" (romacs-lint-reach--function function)))
    (`(set-process-filter ,_ ,function) (cons "on every chunk of output" (romacs-lint-reach--function function)))
    (`(,(or 'make-process 'make-network-process) . ,options)
     (cons "on every chunk of output" (romacs-lint-reach--function (plist-get options :filter))))
    (`(,(or 'run-with-timer 'run-at-time 'run-with-idle-timer) ,_ ,(and repeat (guard repeat) (guard (not (eq repeat 0)))) ,function . ,_)
     (cons "on a repeating timer" (romacs-lint-reach--function function)))))

(defun romacs-lint-reach--tail (form)
  "What follows the head of FORM, a clause or binding, or nil when malformed."
  (and (proper-list-p form) (copy-sequence (cdr form))))

(defun romacs-lint-reach--clauses (clauses)
  "CLAUSES of a `cl-loop' without the names and patterns they bind."
  (cl-loop for (word part) on (cons nil clauses)
           unless (memq word '(for as with and)) collect part))

(defun romacs-lint-reach--parts (form)
  "The forms FORM, a known macro or special form, evaluates, or t for its tail.
Binding names, patterns, conditions and handler heads are none."
  (pcase form
    (`(,(or 'let 'let* 'dlet 'letrec 'when-let* 'if-let* 'and-let* 'when-let 'if-let 'while-let 'pcase-let 'pcase-let*)
       ,(and bindings (pred proper-list-p)) . ,body)
     (append (cl-loop for binding in bindings
                      when (and (consp binding) (proper-list-p binding)) append (last binding))
             body))
    (`(,(or 'cl-destructuring-bind 'cl-multiple-value-bind 'seq-let 'with-slots 'pcase-setq) ,_ . ,rest) rest)
    (`(named-let ,_ . ,rest) (romacs-lint-reach--parts (cons 'let rest)))
    (`(cl-loop . ,clauses) (romacs-lint-reach--clauses clauses))
    (`(cond . ,clauses) (apply #'append (seq-filter #'proper-list-p clauses)))
    (`(,(or 'pcase 'pcase-exhaustive 'cl-case 'cl-ecase 'cl-typecase) ,value . ,clauses)
     (cons value (mapcan #'romacs-lint-reach--tail clauses)))
    (`(,(or 'condition-case 'condition-case-unless-debug) ,_ ,body . ,handlers)
     (cons body (mapcan #'romacs-lint-reach--tail handlers)))
    (`(,(or 'dolist 'dotimes 'pcase-dolist 'seq-doseq) (,_ . ,(and values (pred proper-list-p))) . ,body)
     (append values body))
    (`(,(or 'cl-flet 'cl-flet* 'cl-labels) ,(and bindings (pred proper-list-p)) . ,body)
     (append (mapcan (lambda (binding) (cdr (romacs-lint-reach--tail binding))) bindings) body))
    (_ t)))

(defun romacs-lint-reach--own-text-p (form)
  "Does FORM work on text it made or narrowed to, small by its own choice?"
  (or (memq (car form) '(with-temp-buffer with-work-buffer with-output-to-string))
      (and (eq (car form) 'save-restriction) (eq (car-safe (cadr form)) 'narrow-to-region))))

(defun romacs-lint-reach--scan (form visit &optional own-text deferred)
  "Pass VISIT each call FORM makes when it runs, and whether in OWN-TEXT.
With DEFERRED also those of the functions it keeps for later."
  (when (and (consp form) (proper-list-p form))
    (pcase (car form)
      ((or 'quote '\` 'declare 'interactive) nil)
      ('function (if (symbolp (cadr form)) (funcall visit (list (cadr form)) own-text)
                   (romacs-lint-reach--scan (cadr form) visit own-text deferred)))
      ('lambda (dolist (term (cddr form)) (romacs-lint-reach--scan term visit own-text deferred)))
      (head
       (when (symbolp head) (funcall visit form own-text))
       (let ((own-text (or own-text (romacs-lint-reach--own-text-p form)))
             (parts (romacs-lint-reach--parts form)))
         (dolist (term (if (listp parts) parts (if (symbolp head) (cdr form) form)))
           (unless (and (memq head romacs-lint-reach--deferrals)
                        (pcase (romacs-lint-reach--function term) ('nil nil) ((pred symbolp) t) (_ (not deferred))))
             (romacs-lint-reach--scan term visit own-text deferred))))))))

(defun romacs-lint-reach--facts (body own)
  "What BODY, a list of forms, calls in OWN and costs itself.
Return (CALLEES . COSTS), each cost (KIND WORDS . FUNCTION), in source order."
  (let (callees costs)
    (dolist (form body)
      (romacs-lint-reach--scan
       form (lambda (call own-text)
              (if (and (gethash (car call) own)
                       ;; A cost the file declares for its own function stands.
                       (not (gethash (cons (car call) 'romacs-lint-cost) romacs-lint-reach--declared)))
                  (cl-pushnew (car call) callees)
                (when-let* ((cost (or (romacs-lint-reach--cost call)
                                      (and (not own-text) (romacs-lint-reach--buffer-cost call)))))
                  (cl-pushnew (cons (car cost) (cons (cdr cost) (car call))) costs :test #'equal))))))
    (cons (nreverse callees) (nreverse costs))))

;;;; The way from an entry to a cost

(defconst romacs-lint-reach--depth 4
  "How many calls to follow.  Farther work is mostly behind a guard.")

(defun romacs-lint-reach--ways (start names facts keep)
  "The nearest cost of each kind reached from START through FACTS.
START is (CALLEES . COSTS) of the function last in NAMES, the calls so far,
innermost first.  KEEP says whether a way is one to report.
Each way is (COST . NAMES), NAMES the calls that lead to it, outermost first."
  (let ((seen (make-hash-table :test #'eq)) (level (list (cons start names))) ways)
    (while level
      (let (next)
        (pcase-dolist (`((,callees . ,costs) . ,names) level)
          (dolist (cost costs)
            (let ((way (cons cost (reverse names))))
              (when (funcall keep way) (push way ways))))
          (dolist (callee callees)
            (unless (gethash callee seen)
              (puthash callee t seen)
              (when-let* ((found (gethash callee facts))) (push (cons found (cons callee names)) next)))))
        (setq level (and (<= (length (cdar next)) romacs-lint-reach--depth) (nreverse next)))))
    (cl-delete-duplicates (nreverse ways) :key #'caar :from-end t)))

(defun romacs-lint-reach--often-fix (kind)
  "What to do about a cost of KIND that comes up often."
  (pcase kind
    ((or 'process 'wait)
     "start it without waiting and act on its answer in a sentinel or callback; a timer would only move the wait")
    ((or 'write 'file) "skip it when nothing changed; it blocks the editor for as long as the disk does")
    (_ "limit it to the change or the visible text, or skip it when nothing it depends on changed")))

(defun romacs-lint-reach--message (when way fix)
  "Say that WAY is taken WHEN, and FIX."
  (pcase-let ((`((,_ ,words . ,function) . ,names) way))
    (format "%s, %s`%s' %s; fix: %s" when
            (if names (concat (mapconcat (lambda (name) (format "`%s'" name)) names " calls ") " reaches ") "")
            function words fix)))

;;;; Entries of a file

(defun romacs-lint-reach--loop-body (form)
  "What FORM, a loop over a collection, runs for each item, or nil."
  (and (memq (car form) romacs-lint-reach--loops)
       (pcase form
         (`(,(or 'dolist 'pcase-dolist 'seq-doseq) (,_ ,items . ,_) . ,body)
          (and (not (eq (car-safe items) 'quote)) body))
         (`(cl-loop . ,body)
          (let ((clauses (cddr (member-if (lambda (word) (memq word '(in across on))) body))))
            (romacs-lint-reach--clauses (butlast clauses (length (memq 'finally clauses))))))
         (`(,_ ,function . ,_)
          (let ((function (romacs-lint-reach--function function)))
            (if (listp function) function (list (list function))))))))

(defun romacs-lint-reach--standing (function hook body)
  "What BODY, the body of FUNCTION, runs every time while HOOK holds FUNCTION.
All of it, unless it takes FUNCTION off HOOK whenever it does its work: by a
call in BODY itself, or in a guard that is all of BODY and is what is left."
  (cl-flet ((on-hook-p (head form)
              (and (eq (car-safe form) head) (proper-list-p form) (equal (cadr form) hook)
                   (eq (romacs-lint-reach--function (nth 2 form)) function))))
    (cond
     ((romacs-lint-reach--finds-p (lambda (form) (on-hook-p 'add-hook form)) body) body)
     ((cl-some (lambda (form) (on-hook-p 'remove-hook form)) body) nil)
     (t (pcase (cl-remove-if-not #'consp body)
          (`((,(and head (or 'when 'unless 'let 'let* 'when-let*)) ,guard . ,(and inner (pred proper-list-p))))
           (let ((left (romacs-lint-reach--standing function hook inner)))
             (if (eq left inner) body (cons (list head guard) left))))
          (_ body))))))

(defun romacs-lint-reach--repeats-p (way body own)
  "Does WAY from loop BODY do the same work for every item?  OWN has definitions.
A function without arguments still writes each item when BODY, or what it
calls on the way to writing a buffer, visits the item's buffer."
  (pcase (caar way)
    ((or 'process 'wait) t)
    ('write (and (cl-some (lambda (name) (null (car (gethash name own)))) (cdr way))
                 (not (romacs-lint-reach--finds-p
                       (lambda (form) (memq (car-safe form) '(with-current-buffer set-buffer with-selected-window)))
                       (cons body (unless (eq (cddar way) 'with-temp-file)
                                    (mapcar (lambda (name) (cdr (gethash name own))) (cdr way))))))))))

(defun romacs-lint-reach--check-entry (call facts own emit)
  "Report through EMIT what the function CALL has run often cannot afford."
  (pcase (romacs-lint-reach--entry call)
    (`(,when . ,(and function (guard function)))
     (let* ((timer (equal when "on a repeating timer"))
            (body (if (listp function) function (list (list function))))
            (whole (and (symbolp function) (cdr (gethash function own))))
            (standing (if (eq (car call) 'add-hook) (romacs-lint-reach--standing function (cadr call) whole) whole))
            (once (not (eq standing whole))))
       (dolist (way (romacs-lint-reach--ways (romacs-lint-reach--facts (if once standing body) own)
                                             (and once (list function)) facts
                                             (lambda (way) (not (and timer (eq (caar way) 'buffer))))))
         (funcall emit "hot-path" "hint" (or (cadr way) (cddar way))
                  (romacs-lint-reach--message when way (romacs-lint-reach--often-fix (caar way)))))))))

(defun romacs-lint-reach--check-loop (call facts own emit)
  "Report through EMIT what CALL, a loop, does again for each item."
  (when-let* ((body (romacs-lint-reach--loop-body call)))
    (dolist (way (romacs-lint-reach--ways (romacs-lint-reach--facts body own) nil facts
                                          (lambda (way) (romacs-lint-reach--repeats-p way body own))))
      (funcall emit "per-item" "hint" (or (cadr way) (cddar way))
               (romacs-lint-reach--message (format "for each item of `%s'" (car call)) way
                                           "do it once for the whole collection, before or after the loop")))))

(defun romacs-lint-reach--definition (form)
  "FORM as (NAME ARGUMENTS . BODY) when it defines a function, else nil."
  (pcase form
    (`(,(or 'defun 'cl-defun 'defsubst 'cl-defsubst 'define-inline) ,name ,arguments . ,body)
     (cons name (cons arguments body)))
    (`(cl-defmethod ,name . ,tail) (cons name (member-if #'listp tail)))
    (`(,(or 'define-minor-mode 'define-derived-mode 'define-globalized-minor-mode) ,name . ,body)
     (cons name (cons '(&optional _) body)))))

(defun romacs-lint-reach--definitions (entries)
  "Index the functions of ENTRIES, each (LINE . FORM), by name.
A value is (ARGUMENTS . BODY), the methods of one generic taken together."
  (let ((own (make-hash-table :test #'eq)))
    (pcase-dolist (`(,_ . ,form) entries own)
      (when-let* (((proper-list-p form))
                  (definition (romacs-lint-reach--definition form))
                  ((symbolp (car definition))))
        (puthash (car definition)
                 (cons (cadr definition)
                       (append (cdr (gethash (car definition) own)) (cddr definition)))
                 own)))))

(defun romacs-lint-reach--declarations (entries)
  "Index what ENTRIES declare with `put' of a cost or of when a hook runs."
  (let ((declared (make-hash-table :test #'equal)))
    (pcase-dolist (`(,_ . ,form) entries declared)
      (pcase form
        (`(put (quote ,name) (quote ,(and property (or 'romacs-lint-cost 'romacs-lint-hot)))
               ,(or `(quote ,value) (and value (pred stringp))))
         (puthash (cons name property) value declared))))))

(defun romacs-lint-reach--check-declaration (form emit)
  "Report through EMIT when FORM declares a cost or a hot hook in a wrong shape."
  (pcase form
    (`(put (quote ,name) (quote ,(and property (or 'romacs-lint-cost 'romacs-lint-hot)))
           ,(or `(quote ,value) (and value (or (pred stringp) (pred numberp) 't))))
     (unless (romacs-lint-reach--valid-p property value)
       (funcall emit "cost-declaration" "warning" 'put
                (format "`%s' of `%s' is not read; fix: give %s" property name
                        (if (eq property 'romacs-lint-hot) "a string that says when the hook runs"
                          "(KIND . \"what it does\"), KIND one of process, wait, write, file, buffer")))))))

(defun romacs-lint-reach-check (entries emit)
  "Report expensive work behind the hot entry points of a file.
ENTRIES are its top-level forms, each (LINE . FORM).  Call EMIT with a line,
a rule, a level, a function and a message for each finding: a loop's once in
each function, a hook's once in the file."
  (let* ((romacs-lint-reach--declared (romacs-lint-reach--declarations entries))
         (own (romacs-lint-reach--definitions entries))
         (facts (make-hash-table :test #'eq))
         (seen (make-hash-table :test #'equal)))
    (maphash (lambda (name definition)
               (puthash name (romacs-lint-reach--facts (cdr definition) own) facts))
             own)
    (pcase-dolist (`(,line . ,form) entries)
      (let ((definition (and (proper-list-p form) (romacs-lint-reach--definition form))))
        (cl-flet ((once (rule level name message)
                    (let ((key (list (and (equal rule "per-item") (car definition)) message)))
                      (unless (gethash key seen)
                        (puthash key t seen)
                        (funcall emit line rule level name message)))))
          (romacs-lint-reach--check-declaration form #'once)
          (dolist (term (or (cddr definition) (list form)))
            (romacs-lint-reach--scan
             term (lambda (call _)
                    (romacs-lint-reach--check-entry call facts own #'once)
                    (romacs-lint-reach--check-loop call facts own #'once))
             nil t)))))))

(defun romacs-lint-reach-findings (entries)
  "The findings of `romacs-lint-reach-check' in ENTRIES, each (LINE LEVEL TEXT)."
  (let (findings)
    (romacs-lint-reach-check
     entries (lambda (line rule level _name message)
               (push (list line (intern level) (format "[%s] %s" rule message)) findings)))
    (nreverse findings)))

(provide 'romacs-lint-reach)
;;; romacs-lint-reach.el ends here
