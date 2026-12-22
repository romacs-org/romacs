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
;; is a hint: the work may already be skipped when nothing changed.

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

(defconst romacs-lint-reach--deferrals
  '(run-with-timer run-at-time run-with-idle-timer isolate-spawn set-process-sentinel
    set-process-filter make-process make-network-process add-hook remove-hook file-notify-add-watch)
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
           (or (romacs-lint-reach--finds-p test (car form)) (romacs-lint-reach--finds-p test (cdr form))))))

(defun romacs-lint-reach--line-walk-p (test)
  "Does loop TEST move by lines for as long as they match, with no bound?"
  (cl-flet ((uses (heads) (romacs-lint-reach--finds-p (lambda (form) (memq (car-safe form) heads)) test)))
    (and (uses '(forward-line)) (uses '(looking-at looking-at-p)) (not (uses '(< <= > >=))))))

(defun romacs-lint-reach--buffer-cost (form)
  "How FORM walks the whole buffer, or nil."
  (pcase form
    (`(,(or 'buffer-substring 'buffer-substring-no-properties 'font-lock-ensure) . ,(pred romacs-lint-reach--whole-p))
     '(buffer . "takes the whole buffer"))
    ('(buffer-string) '(buffer . "copies the whole buffer"))
    ('(font-lock-ensure) '(buffer . "fontifies the whole buffer"))
    (`(overlays-in . ,(pred romacs-lint-reach--whole-p)) '(buffer . "visits every overlay in the buffer"))
    (`(,(or 'syntax-ppss 'syntax-propertize) (point-max)) '(buffer . "parses to the end of the buffer"))
    (`(while ,(pred romacs-lint-reach--line-walk-p) . ,_) '(buffer . "walks lines with no bound"))))

(defun romacs-lint-reach--cost (form)
  "What calling FORM costs, as (KIND . WORDS), or nil."
  (let ((declared (get (car form) 'romacs-lint-cost)))
    ;; Destination 0 starts the process without waiting.
    (and declared (not (and (memq (car form) '(call-process process-file)) (eq (nth 3 form) 0)))
         declared)))

;;;; What one form reaches

(defun romacs-lint-reach--function (form)
  "The function FORM names or is, as a symbol or a list of body forms."
  (pcase form
    (`(,(or 'quote 'function) ,(and name (pred symbolp) (pred identity))) name)
    ((or `(lambda ,_ . ,body) `(function (lambda ,_ . ,body))) body)
    (`(apply-partially ,function . ,_) (romacs-lint-reach--function function))))

(defun romacs-lint-reach--entry (form)
  "When FORM has a function run often, as (WHEN . FUNCTION), or nil."
  (pcase form
    (`(add-hook (quote ,hook) ,function . ,_)
     (when-let* ((when (get hook 'romacs-lint-hot)))
       (cons when (romacs-lint-reach--function function))))
    (`(jit-lock-register ,function . ,_) (cons "on every redisplay" (romacs-lint-reach--function function)))
    (`(set-process-filter ,_ ,function) (cons "on every chunk of output" (romacs-lint-reach--function function)))
    (`(,(or 'make-process 'make-network-process) . ,options)
     (cons "on every chunk of output" (romacs-lint-reach--function (plist-get options :filter))))
    (`(,(or 'run-with-timer 'run-at-time 'run-with-idle-timer) ,_ ,(and repeat (guard repeat) (guard (not (eq repeat 0)))) ,function . ,_)
     (cons "on a repeating timer" (romacs-lint-reach--function function)))))

(defun romacs-lint-reach--bindings (form visit own-text)
  "Scan the values bound by `let'-like FORM, then its body, as OWN-TEXT says."
  (dolist (binding (and (proper-list-p (cadr form)) (cadr form)))
    (when (and (consp binding) (proper-list-p binding))
      (romacs-lint-reach--scan (car (last binding)) visit own-text)))
  (dolist (term (cddr form)) (romacs-lint-reach--scan term visit own-text)))

(defun romacs-lint-reach--own-text-p (form)
  "Does FORM work on text it made or narrowed to, small by its own choice?"
  (or (memq (car form) '(with-temp-buffer with-work-buffer with-output-to-string))
      (and (eq (car form) 'save-restriction) (eq (car-safe (cadr form)) 'narrow-to-region))))

(defun romacs-lint-reach--scan (form visit &optional own-text)
  "Pass VISIT each call FORM makes when it runs, and whether in OWN-TEXT."
  (when (and (consp form) (proper-list-p form))
    (pcase (car form)
      ((or 'quote '\` 'declare 'interactive) nil)
      ('function (if (consp (cadr form)) (romacs-lint-reach--scan (cadr form) visit own-text)
                   (funcall visit (list (cadr form)) own-text)))
      ('lambda (dolist (term (cddr form)) (romacs-lint-reach--scan term visit own-text)))
      ((or 'let 'let* 'when-let* 'if-let* 'and-let* 'when-let 'if-let 'pcase-let 'pcase-let*)
       (romacs-lint-reach--bindings form visit own-text))
      ((or 'cond 'pcase 'condition-case)
       (dolist (clause (cdr form))
         (if (consp (car-safe clause))
             (dolist (term clause) (romacs-lint-reach--scan term visit own-text))
           (romacs-lint-reach--scan clause visit own-text)
           (when (proper-list-p clause)
             (dolist (term (cdr-safe clause)) (romacs-lint-reach--scan term visit own-text))))))
      (head
       (when (symbolp head) (funcall visit form own-text))
       (let ((own-text (or own-text (romacs-lint-reach--own-text-p form))))
         (dolist (term (if (symbolp head) (cdr form) form))
           (unless (and (memq head romacs-lint-reach--deferrals) (romacs-lint-reach--function term))
             (romacs-lint-reach--scan term visit own-text))))))))

(defun romacs-lint-reach--facts (body own)
  "What BODY, a list of forms, calls in OWN and costs itself.
Return (CALLEES . COSTS), each cost (KIND WORDS . FUNCTION), in source order."
  (let (callees costs)
    (dolist (form body)
      (romacs-lint-reach--scan
       form (lambda (call own-text)
              (if (gethash (car call) own)
                  (cl-pushnew (car call) callees)
                (when-let* ((cost (or (romacs-lint-reach--cost call)
                                      (and (not own-text) (romacs-lint-reach--buffer-cost call)))))
                  (cl-pushnew (cons (car cost) (cons (cdr cost) (car call))) costs :test #'equal))))))
    (cons (nreverse callees) (nreverse costs))))

;;;; The way from an entry to a cost

(defconst romacs-lint-reach--depth 4
  "How many calls to follow.  Farther work is mostly behind a guard.")

(defun romacs-lint-reach--ways (start facts kinds)
  "The nearest cost of each kind reached from START through FACTS.
START is (CALLEES . COSTS) and KINDS the kinds of cost to report, nil for all.
Each way is (COST . NAMES), NAMES the calls that lead to it, outermost first."
  (let ((seen (make-hash-table :test #'eq)) (level (list (cons start nil))) ways)
    (while level
      (let (next)
        (pcase-dolist (`((,callees . ,costs) . ,names) level)
          (dolist (cost costs)
            (when (or (null kinds) (memq (car cost) kinds))
              (push (cons cost (reverse names)) ways)))
          (dolist (callee callees)
            (unless (gethash callee seen)
              (puthash callee t seen)
              (when-let* ((found (gethash callee facts))) (push (cons found (cons callee names)) next)))))
        (setq level (and (<= (length (cdar next)) romacs-lint-reach--depth) (nreverse next)))))
    (cl-delete-duplicates (nreverse ways) :key #'caar :from-end t)))

(defun romacs-lint-reach--message (when way fix)
  "Say that WAY is taken WHEN, and FIX."
  (pcase-let ((`((,_ ,words . ,function) . ,names) way))
    (format "%s, %s`%s' %s; fix: %s" when
            (if names (concat (mapconcat (lambda (name) (format "`%s'" name)) names " calls ") " reaches ") "")
            function words fix)))

(defconst romacs-lint-reach--often-fix
  "skip it when nothing it depends on changed, limit it to the change or the visible text, or put it off to a one-shot idle timer")

(defconst romacs-lint-reach--item-fix
  "do it once for the whole collection, before or after the loop")

;;;; Entries of a file

(defun romacs-lint-reach--loop-body (form)
  "What FORM, a loop over a collection, runs for each item, or nil."
  (and (memq (car form) romacs-lint-reach--loops)
       (pcase form
         (`(,(or 'dolist 'pcase-dolist 'seq-doseq) (,_ ,items . ,_) . ,body)
          (and (not (eq (car-safe items) 'quote)) body))
         (`(cl-loop . ,body) (cddr (memq 'in body)))
         (`(,_ ,function . ,_)
          (let ((function (romacs-lint-reach--function function)))
            (if (listp function) function (list (list function))))))))

(defun romacs-lint-reach--once-p (function own)
  "Does FUNCTION, by its body in OWN, take itself off a hook as it runs?"
  (romacs-lint-reach--finds-p
   (lambda (form) (and (eq (car-safe form) 'remove-hook) (proper-list-p form)
                       (eq (romacs-lint-reach--function (nth 2 form)) function)))
   (cdr (gethash function own))))

(defun romacs-lint-reach--repeats-p (way own)
  "Does WAY do the same work for every item, going by the definitions in OWN?"
  (or (eq (caar way) 'process)
      (cl-some (lambda (name) (null (car (gethash name own)))) (cdr way))))

(defun romacs-lint-reach--check-call (call facts own emit)
  "Report through EMIT what CALL has run often and cannot afford.
FACTS and OWN describe the file's functions."
  (cl-flet ((report (rule when body kinds fix)
              (dolist (way (romacs-lint-reach--ways (romacs-lint-reach--facts body own) facts kinds))
                (when (or (equal rule "hot-path") (romacs-lint-reach--repeats-p way own))
                  (funcall emit rule "hint" (or (cadr way) (cddar way)) (romacs-lint-reach--message when way fix))))))
    (pcase (romacs-lint-reach--entry call)
      (`(,when . ,(and function (guard function) (guard (not (romacs-lint-reach--once-p function own)))))
       (report "hot-path" when (if (listp function) function (list (list function)))
               (and (equal when "on a repeating timer") '(process wait write file))
               romacs-lint-reach--often-fix)))
    (when-let* ((body (romacs-lint-reach--loop-body call)))
      (report "per-item" (format "for each item of `%s'" (car call)) body '(process write) romacs-lint-reach--item-fix))))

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

(defun romacs-lint-reach-check (entries emit)
  "Report expensive work behind the hot entry points of a file.
ENTRIES are its top-level forms, each (LINE . FORM).  Call EMIT with a line,
a rule, a level, a function and a message for each finding, once each."
  (let* ((own (romacs-lint-reach--definitions entries))
         (facts (make-hash-table :test #'eq))
         (seen (make-hash-table :test #'equal)))
    (maphash (lambda (name definition)
               (puthash name (romacs-lint-reach--facts (cdr definition) own) facts))
             own)
    (pcase-dolist (`(,line . ,form) entries)
      (cl-flet ((once (rule level name message)
                  (unless (gethash (cons rule message) seen)
                    (puthash (cons rule message) t seen)
                    (funcall emit line rule level name message))))
        (dolist (term (or (and (proper-list-p form) (cddr (romacs-lint-reach--definition form))) (list form)))
          (romacs-lint-reach--scan
           term (lambda (call _) (romacs-lint-reach--check-call call facts own #'once))))))))

(defun romacs-lint-reach-findings (entries)
  "The findings of `romacs-lint-reach-check' in ENTRIES, each (LINE LEVEL TEXT)."
  (let (findings)
    (romacs-lint-reach-check
     entries (lambda (line rule level _name message)
               (push (list line (intern level) (format "[%s] %s" rule message)) findings)))
    (nreverse findings)))

(provide 'romacs-lint-reach)
;;; romacs-lint-reach.el ends here
