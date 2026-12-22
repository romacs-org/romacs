;;; romacs-agent-diagnose-tests.el --- What an agent's failed Lisp likely means -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A failed romacs_eval answers its message, then the error as data: its
;; symbol, data, failing form and frames, and for the patterns agents fall
;; into, the likely cause, next step and dev guide query; an ordinary
;; error gets none of those, and a user-error or quit goes on as it was.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-mcp)

;; Loading romacs-agent installs romacs-agent-tools: the endpoint's
;; registrations are left as they were.
(let ((romacs-mcp-call-function romacs-mcp-call-function)
      (romacs-mcp-tools (copy-alist romacs-mcp-tools)))
  (require 'romacs-agent)
  (require 'romacs-agent-tools))
(require 'romacs-agent-diagnose)

(defun romacs-agent-diagnose-tests--eval (code &optional budget)
  "Call romacs_eval on CODE, within BUDGET milliseconds, as a client
would: (TEXT FAILED DIAGNOSIS), DIAGNOSIS its second line parsed."
  (let ((romacs-mcp--active (list :peer nil :message nil :quit nil))
        (romacs-mcp-tools (copy-alist romacs-mcp-tools)))
    (cl-letf (((symbol-function 'run-at-time) #'ignore))
      (romacs-mcp-register-tool "romacs_eval" "Diagnosed."
                                (romacs-mcp--schema '(("code" . "string") ("budgetMs" . "integer")) '("code"))
                                #'romacs-agent-tools--eval))
    (let* ((result (romacs-mcp--call
                    (romacs-mcp--object "name" "romacs_eval"
                                        "arguments" (romacs-mcp--object "code" code "budgetMs" (or budget 0)))
                    t))
           (text (gethash "text" (aref (gethash "content" result) 0)))
           (lines (split-string text "\n")))
      (list text (eq (gethash "isError" result) t)
            (and (cdr lines) (json-parse-string (cadr lines) :object-type 'plist :array-type 'list
                                                :null-object nil))))))

(ert-deftest romacs-agent-diagnose-an-error-as-data ()
  "The error's symbol, data, form and frames, innermost first, without
the evaluation's own; type errors use the failed check and the actual value's type."
  (pcase-let ((`(,text ,failed ,data)
               (romacs-agent-diagnose-tests--eval
                "(defun romacs-agent-diagnose-tests--inner (x) (let ((y (* x 2))) (car y)))
                 (romacs-agent-diagnose-tests--inner 3)")))
    (should failed)
    (should (string-prefix-p "Wrong type argument: listp, 6\n{" text))
    (should (equal (plist-get data :error) "wrong-type-argument"))
    (should (equal (plist-get data :data) '("listp" "6")))
    (should (equal (plist-get data :failingForm) "car(6)"))
    (let ((frames (plist-get data :frames)))
      (should (equal (car frames) '(:fn "car" :args ("6"))))
      (should (equal (cadr frames) '(:fn "romacs-agent-diagnose-tests--inner" :args ("3"))))
      (should-not (cl-find-if (lambda (frame) (member (plist-get frame :fn) '("eval" "romacs-mcp-eval-string")))
                              frames)))
    (should (string-prefix-p "unavailable" (plist-get data :locals)))
    (should (string-match-p "listp.*integer" (plist-get data :likelyCause)))
    (should (string-match-p "car" (plist-get data :nextStep)))
    (should (equal (plist-get data :devGuideQuery) "(romacs-dev-guide \"car\")"))))

(ert-deftest romacs-agent-diagnose-plain-errors-get-no-cause ()
  "A plain `error' gives its form and no cause; an error the agent's own
code caught leaves no frames behind."
  (pcase-let ((`(,text ,failed ,data)
               (romacs-agent-diagnose-tests--eval "(ignore-errors (car 1)) (error \"Plain failure\")")))
    (should failed)
    (should (string-prefix-p "Plain failure\n" text))
    (should (equal (plist-get data :error) "error"))
    (should (equal (plist-get data :failingForm) "error(\"Plain failure\")"))
    (should-not (member "car" (mapcar (lambda (frame) (plist-get frame :fn)) (plist-get data :frames))))
    (should-not (plist-get data :likelyCause)))
  (should-not (plist-get (romacs-agent-diagnose '(arith-error)) :cause)))

(ert-deftest romacs-agent-diagnose-user-error-and-success-stay ()
  "A user-error's text is its message alone; a value is a value."
  (should (equal (romacs-agent-diagnose-tests--eval "(user-error \"Mine\")") '("Mine" t nil)))
  (should (equal (romacs-agent-diagnose-tests--eval "(+ 1 2)") '("3" nil nil))))

(ert-deftest romacs-agent-diagnose-a-synchronous-wait ()
  "A wait past budgetMs: the deadline's message, the wait named."
  (pcase-let ((`(,text ,failed ,data) (romacs-agent-diagnose-tests--eval "(sleep-for 0.5) 'slept" 100)))
    (should failed)
    (should (string-prefix-p "Deadline: the call ran past its budgetMs" text))
    (should (equal (plist-get data :error) "romacs-agent-deadline"))
    (should (string-match-p "synchronous wait in `sleep-for'" (plist-get data :likelyCause)))
    (should (string-match-p "run-at-time" (plist-get data :nextStep)))
    (should (equal (plist-get data :devGuideQuery) "(romacs-dev-guide \"sleep-for\")"))))

(ert-deftest romacs-agent-diagnose-work-past-its-budget ()
  "Work past budgetMs with no wait on its stack is said as work."
  (pcase-let ((`(,_ ,failed ,data) (romacs-agent-diagnose-tests--eval "(while t (+ 1 1))" 20)))
    (should failed)
    (should (equal (plist-get data :error) "romacs-agent-deadline"))
    (should (string-match-p "computed past budgetMs" (plist-get data :likelyCause)))
    (should-not (string-match-p "synchronous wait" (plist-get data :likelyCause)))
    (should (string-match-p "isolate-spawn" (plist-get data :nextStep)))
    (should (equal (plist-get data :devGuideQuery) "(romacs-dev-guide \"isolate-spawn\")"))))

(ert-deftest romacs-agent-diagnose-a-subprocess-past-its-budget ()
  "A synchronous subprocess past budgetMs is said as a wait in it."
  (skip-unless (executable-find "sleep"))
  (pcase-let ((`(,_ ,failed ,data)
               (romacs-agent-diagnose-tests--eval
                ;; Time to start it on a busy machine, within the budget.
                (format "(call-process %S nil nil nil \"2\")" (executable-find "sleep")) 500)))
    (should failed)
    (should (equal (plist-get data :error) "romacs-agent-deadline"))
    (should (string-match-p "synchronous wait in `\\(?:romacs--\\)?call-process" (plist-get data :likelyCause)))))

(ert-deftest romacs-agent-diagnose-absent-by-design ()
  "A GNU primitive left out by design, live or as GNU's void-function."
  (pcase-let ((`(,_ ,failed ,data) (romacs-agent-diagnose-tests--eval "(make-byte-code 0 \"\" [] 0)")))
    (should failed)
    (should (equal (plist-get data :failingForm) "(make-byte-code ...)"))
    (should (string-match-p "absent from Romacs by design" (plist-get data :likelyCause)))
    (should (string-match-p "make-interpreted-closure" (plist-get data :nextStep)))
    (should (equal (plist-get data :devGuideQuery) "(romacs-dev-guide \"make-byte-code\")")))
  (let ((found (romacs-agent-diagnose '(void-function make-terminal-frame))))
    (should (string-match-p "absent from Romacs by design" (plist-get found :cause)))
    (should (string-match-p "make-frame" (plist-get found :next)))))

(ert-deftest romacs-agent-diagnose-a-title-for-a-session ()
  "A session's title given to its struct's accessor: find it first."
  (pcase-let ((`(,_ ,failed ,data) (romacs-agent-diagnose-tests--eval "(romacs-agent-title \"Fix the build\")")))
    (should failed)
    (should (string-match-p "id or title was given where its record" (plist-get data :likelyCause)))
    (should (string-match-p "(romacs-agent-find \"Fix the build\")" (plist-get data :nextStep)))
    (should (equal (plist-get data :devGuideQuery) "(romacs-dev-guide \"romacs-agent-find\")"))))

(ert-deftest romacs-agent-diagnose-an-agent-internal ()
  "A session reader that never existed: the public API instead."
  (pcase-let ((`(,_ ,_ ,data) (romacs-agent-diagnose-tests--eval "(romacs-agent-native-id \"x\")")))
    (should (string-match-p "`romacs-agent-native-id' is no function here" (plist-get data :likelyCause)))
    (should (string-match-p "romacs-agent-info SESSION" (plist-get data :nextStep)))
    (should (equal (plist-get data :devGuideQuery) "(romacs-dev-guide \"romacs-agent-info\")"))))

(ert-deftest romacs-agent-diagnose-a-missing-require ()
  "A function of a library on the load path but not loaded."
  (let* ((dir (make-temp-file "romacs-diagnose-" t))
         (load-path (cons dir load-path)))
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "romacs-diagnose-probe.el" dir)
            (insert "(provide 'romacs-diagnose-probe)\n"))
          (let ((found (romacs-agent-diagnose '(void-function romacs-diagnose-probe-run))))
            (should (string-match-p "library romacs-diagnose-probe, which is not loaded" (plist-get found :cause)))
            (should (equal (plist-get found :next) "(require 'romacs-diagnose-probe) first"))))
      (delete-directory dir t)))
  ;; A loaded library that provides no feature is no missing require.
  (dolist (missing '(subr-no-such-function bindings-no-such-function window-no-such-function))
    (should-not (plist-get (romacs-agent-diagnose (list 'void-function missing)) :cause))))

(ert-deftest romacs-agent-diagnose-a-macro-as-a-function ()
  "A macro given to funcall."
  (pcase-let ((`(,_ ,failed ,data) (romacs-agent-diagnose-tests--eval "(funcall 'when t 1)")))
    (should failed)
    (should (equal (plist-get data :error) "invalid-function"))
    (should (string-match-p "macro given to funcall" (plist-get data :likelyCause)))))

(ert-deftest romacs-agent-diagnose-secrets-are-redacted ()
  "An argument that reads as a secret is not shown."
  (pcase-let ((`(,_ ,_ ,data)
               (romacs-agent-diagnose-tests--eval "(car (list :password \"hunter2\"))
                                                   (string-to-number '(:token \"abc\"))")))
    (should (member "<redacted>" (plist-get (car (plist-get data :frames)) :args)))
    (should-not (string-match-p "abc" (format "%S" data))))
  ;; A function whose name reads as a secret shows none of its arguments.
  (pcase-let ((`(,text ,_ ,data)
               (romacs-agent-diagnose-tests--eval
                "(defun romacs-agent-diagnose-tests--password-check (pw) (ignore pw) (car 1))
                 (romacs-agent-diagnose-tests--password-check \"hunter2\")")))
    (should (equal (plist-get (cadr (plist-get data :frames)) :args) '("<redacted>")))
    (should-not (string-match-p "hunter2" text))))

(ert-deftest romacs-agent-diagnose-long-arguments-are-cut ()
  "A long string argument is cut before it is printed."
  (pcase-let ((`(,_ ,_ ,data) (romacs-agent-diagnose-tests--eval "(car (make-string 100000 ?x))")))
    (should (<= (length (car (plist-get (car (plist-get data :frames)) :args))) 100))))

(ert-deftest romacs-agent-diagnose-secrets-after-their-keys ()
  "A value after a key that reads as a secret is redacted, in frames and
data, and a step never echoes a secret it names."
  (pcase-let ((`(,_ ,_ ,data)
               (romacs-agent-diagnose-tests--eval
                "(defun romacs-agent-diagnose-tests--login (&rest _) (car 1))
                 (romacs-agent-diagnose-tests--login :token \"secret-123\")")))
    (should (equal (plist-get (cadr (plist-get data :frames)) :args) '("<redacted>" "<redacted>")))
    (should-not (string-match-p "secret-123" (format "%S" data))))
  (should (equal (romacs-agent-diagnose--print-all '(:user "me" :password "p" 3)) '(":user" "\"me\"" "<redacted>" "<redacted>" "3")))
  (pcase-let ((`(,_ ,_ ,data) (romacs-agent-diagnose-tests--eval "(romacs-agent-title \"password-hunter2\")")))
    (should (string-match-p "(romacs-agent-find ID-OR-TITLE)" (plist-get data :nextStep)))
    (should-not (string-match-p "hunter2" (format "%S" data)))))

(ert-deftest romacs-agent-diagnose-secrets-by-string-key-and-environment ()
  "A value after a string key that reads as a secret, and a KEY=VALUE
environment string whose KEY does, are redacted in frames and form."
  (pcase-let ((`(,text ,_ ,data)
               (romacs-agent-diagnose-tests--eval
                "(defun romacs-agent-diagnose-tests--stash (&rest _) (car 1))
                 (romacs-agent-diagnose-tests--stash \"token\" \"T27-CANARY\" \"OPENAI_API_KEY=T27-ENV\")")))
    (should (equal (plist-get (cadr (plist-get data :frames)) :args) '("<redacted>" "<redacted>" "<redacted>")))
    (should-not (string-match-p "T27-CANARY\\|T27-ENV" text)))
  (pcase-let ((`(,text ,_ ,data) (romacs-agent-diagnose-tests--eval "(puthash \"token\" \"T27-CANARY\" nil)")))
    (should (equal (plist-get data :failingForm) "puthash(<redacted> <redacted> nil)"))
    (should-not (string-match-p "T27-CANARY" (cadr (split-string text "\n")))))
  (should (equal (romacs-agent-diagnose--print-all '(("PATH=/bin" "OPENAI_API_KEY=x"))) '("<redacted>"))))

(ert-deftest romacs-agent-diagnose-keeps-its-size ()
  "A diagnosis stays a few KiB whatever its error holds, and a message
too long to leave it room goes alone."
  (pcase-let ((`(,text ,_ ,data) (romacs-agent-diagnose-tests--eval "(romacs-agent-title (make-string 50000 ?x))")))
    (should (string-match-p "ID-OR-TITLE" (plist-get data :nextStep)))
    (should (<= (string-bytes (cadr (split-string text "\n"))) romacs-agent-diagnose--bytes))
    (should (< (string-bytes text) 65536)))
  (let* ((frames (make-list 12 (cons 'f (make-list 6 (make-string 100 ?y)))))
         (text (romacs-agent-diagnose-text '(error "Wide") frames)))
    (should (<= (string-bytes (cadr (split-string text "\n"))) romacs-agent-diagnose--bytes)))
  (let ((long (make-string 130000 ?z)))
    (should (equal (romacs-agent-diagnose-text (list 'error long) nil) long))))

(ert-deftest romacs-agent-diagnose-keeps-unicode ()
  "Text outside ASCII stays itself in the diagnosis."
  (pcase-let ((`(,text ,_ ,data) (romacs-agent-diagnose-tests--eval "(error \"Γεια\")")))
    (should (string-prefix-p "Γεια\n" text))
    (should (equal (plist-get data :data) '("\"Γεια\"")))
    (should (equal (plist-get data :failingForm) "error(\"Γεια\")"))
    (should-not (string-search "\ufffd" text))))

(defmacro romacs-agent-diagnose-tests--explaining (explain &rest body)
  "Run BODY with EXPLAIN as `romacs-debug-explain', whatever is loaded."
  (declare (indent 1))
  `(cl-letf (((symbol-function 'romacs-debug-explain) ,explain)) ,@body))

(ert-deftest romacs-agent-diagnose-explains-at-the-signal ()
  "The image's explanation is asked as the signal is made, before it
unwinds, with the error and its callee, and answers the diagnosis."
  (let (seen)
    (romacs-agent-diagnose-tests--explaining
        (lambda (err &optional callee _args)
          (setq seen (list err callee
                           (and (cl-find-if (lambda (frame) (eq (cadr frame) 'romacs-agent-diagnose-tests--two))
                                            (backtrace-frames))
                                t)))
          (list :cause "`romacs-agent-diagnose-tests--two' takes 2 arguments (name count)"
                :next "call it with 2 arguments" :guide "defun"))
      (pcase-let ((`(,text ,failed ,data)
                   (romacs-agent-diagnose-tests--eval
                    "(defun romacs-agent-diagnose-tests--two (name count) (ignore count) name)
                     (romacs-agent-diagnose-tests--two 1)")))
        (should failed)
        (should (string-prefix-p "Wrong number of arguments" text))
        (should (eq (car (car seen)) 'wrong-number-of-arguments))
        (should (eq (cadr seen) 'romacs-agent-diagnose-tests--two))
        (should (nth 2 seen))
        (should (equal (plist-get data :likelyCause)
                       "`romacs-agent-diagnose-tests--two' takes 2 arguments (name count)"))
        (should (equal (plist-get data :nextStep) "call it with 2 arguments"))
        (should (equal (plist-get data :devGuideQuery) "(romacs-dev-guide \"defun\")"))))))

(ert-deftest romacs-agent-diagnose-explanation-keeps-specialized-hints ()
  "A specialized hint answers before the explanation; the explanation
answers before a guess from a name."
  (romacs-agent-diagnose-tests--explaining
      (lambda (_err &optional _callee _args) (list :cause "IMAGE-FACT" :next "IMAGE-STEP"))
    (pcase-let ((`(,_ ,_ ,data) (romacs-agent-diagnose-tests--eval "(romacs-agent-title \"Fix the build\")")))
      (should (string-match-p "id or title was given" (plist-get data :likelyCause))))
    (pcase-let ((`(,_ ,_ ,data) (romacs-agent-diagnose-tests--eval "(sleep-for 0.5)" 100)))
      (should (string-match-p "synchronous wait" (plist-get data :likelyCause))))
    (pcase-let ((`(,_ ,_ ,data) (romacs-agent-diagnose-tests--eval "(funcall 'when t 1)")))
      (should (equal (plist-get data :likelyCause) "IMAGE-FACT"))
      (should (equal (plist-get data :nextStep) "IMAGE-STEP"))
      (should-not (plist-get data :devGuideQuery)))))

(ert-deftest romacs-agent-diagnose-explanation-never-hides-the-error ()
  "An explainer that fails, answers out of shape or at length leaves the
error and its diagnosis as they were, within their size."
  (dolist (explain (list (lambda (&rest _) (error "Explainer broke"))
                         (lambda (&rest _) '(:cause 3 :next "x"))
                         (lambda (&rest _) "not a plist")))
    (romacs-agent-diagnose-tests--explaining explain
      (pcase-let ((`(,text ,failed ,data) (romacs-agent-diagnose-tests--eval "(car 1)")))
        (should failed)
        (should (string-prefix-p "Wrong type argument: listp, 1\n{" text))
        (should (equal (plist-get data :failingForm) "car(1)"))
        (should-not (plist-get data :likelyCause)))))
  (romacs-agent-diagnose-tests--explaining
      (lambda (&rest _) (list :cause (make-string 50000 ?c) :next (make-string 50000 ?n)))
    (pcase-let ((`(,text ,_ ,data) (romacs-agent-diagnose-tests--eval "(car 1)")))
      (should (<= (length (plist-get data :likelyCause)) romacs-agent-diagnose--explanation-chars))
      (should (<= (string-bytes (cadr (split-string text "\n"))) romacs-agent-diagnose--bytes))
      (should (plist-get data :frames)))))

(ert-deftest romacs-agent-diagnose-direct-calls-explain-nothing ()
  "A direct diagnosis, outside a signal, asks no explainer."
  (romacs-agent-diagnose-tests--explaining (lambda (&rest _) (error "Asked"))
    (should-not (plist-get (romacs-agent-diagnose '(arith-error)) :cause))
    (should (string-prefix-p "Arithmetic error\n{" (romacs-agent-diagnose-text '(arith-error) nil)))))

(ert-deftest romacs-agent-diagnose-a-public-reader-not-loaded ()
  "A missing public session reader asks for its library, never itself."
  (let ((found (romacs-agent-diagnose '(void-function romacs-agent-info))))
    (should (string-match-p "library is not loaded" (plist-get found :cause)))
    (should (string-search "(require 'romacs-agent-api) first" (plist-get found :next)))))

(ert-deftest romacs-agent-diagnose-buffer-at-signal ()
  "A temporary buffer can die before the answer is printed."
  (let* ((code "(with-temp-buffer (rename-buffer \"*ro-test*\") (setq buffer-read-only t) (insert \"x\"))")
         (data (nth 2 (romacs-agent-diagnose-tests--eval code))))
    (should (equal (plist-get data :error) "buffer-read-only"))
    (should (string-match-p "ro-test.*buffer-read-only" (plist-get data :likelyCause)))
    (should (string-match-p "current-buffer" (plist-get data :nextStep)))))

(ert-deftest romacs-agent-diagnose-restriction-at-signal ()
  "Report accessible positions only for a buffer operation."
  (let ((form "(with-temp-buffer (insert \"abcdef\") (narrow-to-region 3 5) %s)"))
    (dolist (call '("(buffer-substring 1 4)" "(buffer-substring (copy-marker 1) 4)"
                    "(delete-region 1 4)" "(substring \"abc\" 1 4)"))
      (let ((data (nth 2 (romacs-agent-diagnose-tests--eval (format form call)))))
        (should (equal (plist-get data :error) "args-out-of-range"))
        (if (string-prefix-p "(substring" call)
            (should-not (plist-get data :likelyCause))
          (should (string-match-p "3 to 5.*narrowed from 1 to 7" (plist-get data :likelyCause))))))))

(ert-deftest romacs-agent-diagnose-nil-callback ()
  "A missing callback identifies its caller and marks abbreviated arguments."
  (let* ((code "(defun romacs-test-dispatch (callback &rest xs)
                 \"Dispatch XS through the supplied function.\" (funcall callback xs))
                (romacs-test-dispatch nil 1 2 3 4 5 6)")
         (data (nth 2 (romacs-agent-diagnose-tests--eval code))))
    (should (equal (plist-get data :error) "void-function"))
    (should (equal (plist-get data :failingForm) "romacs-test-dispatch(nil 1 2 3 4 5 ...)"))
    (should (string-search "Dispatch XS" (plist-get data :nextStep)))
    (should (string-search "current signature: callback." (plist-get data :likelyCause)))
    (should (string-search "callback" (plist-get data :nextStep)))))

(ert-deftest romacs-agent-diagnose-private-owner-hint ()
  (romacs-agent-diagnose-tests--explaining
      (lambda (&rest _) (list :cause "the token is T27-CANARY" :next "use it"))
    (pcase-let ((`(,text ,_ ,data) (romacs-agent-diagnose-tests--eval "(car 1)")))
      (should-not (plist-get data :likelyCause))
      (should-not (string-search "T27-CANARY" text)))))

(ert-deftest romacs-agent-diagnose-property-target ()
  "The same bad range can name positions in a buffer or indices in a string."
  (dolist (target '("" " \"abc\""))
    (let* ((code (format "(with-temp-buffer (put-text-property 1 15 'foo t%s))" target))
           (data (nth 2 (romacs-agent-diagnose-tests--eval code))))
      (should (equal (plist-get data :error) "args-out-of-range"))
      (if (equal target "")
          (should (string-search "positions 1 to 1" (plist-get data :likelyCause)))
        (should (equal "String property range 1 to 15 exceeds bounds 0 to 3."
                       (plist-get data :likelyCause)))))))

(ert-deftest romacs-agent-diagnose-manual-text-error ()
  "Point at signal time need not be the position of a failed edit."
  (let* ((code "(with-temp-buffer (insert \"abc\") (signal 'text-read-only nil))")
         (data (nth 2 (romacs-agent-diagnose-tests--eval code))))
    (should (string-search "point at 4" (plist-get data :likelyCause)))
    (should-not (string-search "blocked" (plist-get data :likelyCause)))))

(ert-deftest romacs-agent-diagnose-before-clipping ()
  (let ((hint (concat (make-string 355 ?a) " CANARY is my password")))
    (cl-letf (((symbol-plist 'romacs-test-private) (list 'romacs-lint-hint hint)))
      (let ((answer (romacs-agent-diagnose-tests--eval "(romacs-test-private)")))
        (should (equal (plist-get (nth 2 answer) :error) "void-function"))
        (should-not (string-search "CANARY" (car answer)))))))

(ert-deftest romacs-agent-diagnose-no-evaluator-blame ()
  (let ((data (nth 2 (romacs-agent-diagnose-tests--eval "(funcall nil 1)"))))
    (should (string-search "nil" (plist-get data :likelyCause)))
    (should-not (string-search "eval" (plist-get data :nextStep)))
    (should-not (plist-get data :devGuideQuery))))

(ert-deftest romacs-agent-diagnose-evaluated-vs-unevaluated-form ()
  "Evaluated frame previews use `fn(args)' rather than runnable Lisp `(fn args)'."
  (pcase-let ((`(,_ ,failed ,data) (romacs-agent-diagnose-tests--eval "(mapcar nil (list 1 2))")))
    (should failed)
    (should (equal (plist-get data :error) "void-function"))
    (should (equal (plist-get data :failingForm) "mapcar(nil (1 2))"))
    (should (equal (plist-get data :frames) '((:fn "mapcar" :args ("nil" "(1 2)")))))
    (should (string-search "current signature: function." (plist-get data :likelyCause))))
  (let ((direct (romacs-agent-diagnose '(void-function nil) '((mapcar "nil" "(1 2)")))))
    (should (equal (plist-get direct :form) "mapcar(nil (1 2))"))
    (should (equal (plist-get direct :frames) '((mapcar "nil" "(1 2)")))))
  (should (equal (plist-get (romacs-agent-diagnose '(error "x") '((zero-arg))) :form) "zero-arg()"))
  (let* ((unevald (romacs-agent-diagnose--frames-of
                   '((t romacs-agent-diagnose--record nil nil)
                     (nil my-special (x (list 1 2)) nil))))
         (found (romacs-agent-diagnose '(error "x") unevald)))
    (should (equal (plist-get found :form) "(my-special x (list 1 2))"))
    (should (equal (plist-get found :frames) '((my-special "x" "(list 1 2)")))))
  (let* ((unevald-zero (romacs-agent-diagnose--frames-of
                        '((t romacs-agent-diagnose--record nil nil)
                          (nil my-special nil nil))))
         (redacted (romacs-agent-diagnose--frames-of
                    '((t romacs-agent-diagnose--record nil nil)
                      (nil my-special ("token" "T27-SECRET") nil)))))
    (should (equal (plist-get (romacs-agent-diagnose '(error "x") unevald-zero) :form) "(my-special)"))
    (should (equal (plist-get (romacs-agent-diagnose '(error "x") redacted) :form)
                   "(my-special <redacted> <redacted>)"))))

(ert-deftest romacs-agent-diagnose-safe-cause-with-sensitive-doc-summary ()
  "A sensitive keyword in an optional doc summary drops :nextStep but keeps a safe :likelyCause."
  (let* ((code "(defun romacs-agent-diagnose-tests--doc-dispatch (callback input)
                 \"Read a token (T27-DOC-CANARY) through CALLBACK.\"
                 (funcall callback input))
                (romacs-agent-diagnose-tests--doc-dispatch nil \"ok\")"))
    (pcase-let ((`(,text ,failed ,data) (romacs-agent-diagnose-tests--eval code)))
      (should failed)
      (should (equal (plist-get data :error) "void-function"))
      (should (equal (plist-get data :failingForm) "romacs-agent-diagnose-tests--doc-dispatch(nil \"ok\")"))
      (should (string-search "current signature: callback." (plist-get data :likelyCause)))
      (should-not (plist-get data :nextStep))
      (should (equal (plist-get data :devGuideQuery)
                     "(romacs-dev-guide \"romacs-agent-diagnose-tests--doc-dispatch\")"))
      (should-not (string-search "T27-DOC-CANARY" text))))
  (romacs-agent-diagnose-tests--explaining
      (lambda (&rest _) '(:cause "safe" :next 3))
    (pcase-let ((`(,_ ,failed ,data) (romacs-agent-diagnose-tests--eval "(car 1)")))
      (should failed)
      (should-not (plist-get data :likelyCause)))))

(ert-deftest romacs-agent-diagnose-callback-context ()
  (dolist (case '(("(let ((cfg '(:cb identity :label nil))) (funcall (plist-get cfg :callback) nil))"
                   . ":callback in cfg")
                  ("(mapcar #'cons '(3 5))" . "mapcar passes one argument")
                  ("(mapconcat #'identity '(\"a\" 2) \",\")" . "callback result at index 1")
                  ("(mapconcat #'identity '(\"a\" \"b\") 2)" . "separator")
                  ("(let ((h (make-symbol \"trial-hook\"))) (set h '(trial-missing)) (run-hooks h))"
                   . "trial-missing")))
    (let ((data (nth 2 (romacs-agent-diagnose-tests--eval (car case)))))
      (should (string-search (cdr case) (plist-get data :nextStep)))))
  (let* ((code "(progn (funcall nil) (funcall (plist-get other :decoy)))")
         (data (nth 2 (romacs-agent-diagnose-tests--eval code))))
    (should-not (string-search "decoy" (plist-get data :nextStep)))))

(ert-deftest romacs-agent-diagnose-ambiguous-inputs ()
  (dolist (code '("(let ((cfg '(:cb identity)) (value (funcall nil))) (funcall (plist-get cfg :cb) value))"
                  "(let ((cfg '(:cb identity))) (funcall (plist-get cfg :cb) (funcall nil)))"))
    (let ((data (nth 2 (romacs-agent-diagnose-tests--eval code))))
      (should (equal (plist-get data :error) "void-function"))
      (should-not (string-search ":cb" (plist-get data :nextStep)))))
  (let ((data (nth 2 (romacs-agent-diagnose-tests--eval "(mapconcat #'identity '(2) 2)"))))
    (should (string-search "callback result at index 0" (plist-get data :nextStep)))
    (should (string-search "mapconcat" (plist-get data :devGuideQuery)))
    (should-not (string-search "argument 2" (plist-get data :likelyCause))))
  (let* ((code "(let ((counts '((a . 1)))) (1+ (cdr (assq 'b counts))))")
         (data (nth 2 (romacs-agent-diagnose-tests--eval code))))
    (should (string-search "failed for nil" (plist-get data :likelyCause)))
    (should (string-search "assq" (plist-get data :nextStep))))
  (let* ((code "(mapcar (apply-partially #'substring 1) '(\"apple\"))")
         (data (nth 2 (romacs-agent-diagnose-tests--eval code))))
    (should (string-search "matches argument 1" (plist-get data :likelyCause)))
    (should (string-search "apply-partially" (plist-get data :nextStep)))))

(ert-deftest romacs-agent-diagnose-nested-lookup ()
  (let* ((code "(let ((i nil) (counts '((1 . 2)))) (1+ (cdr (assq (1+ i) counts))))")
         (data (nth 2 (romacs-agent-diagnose-tests--eval code))))
    (should (string-search "failed for nil" (plist-get data :likelyCause)))
    (should-not (string-search "assq" (plist-get data :nextStep))))
  (let* ((code "(let ((opts '(:on-done nil))) (funcall (plist-get opts :on-done) nil 3))")
         (data (nth 2 (romacs-agent-diagnose-tests--eval code))))
    (should (equal "funcall via (plist-get opts :on-done)" (plist-get data :failingForm)))
    (should-not (plist-get data :frames))))

(ert-deftest romacs-agent-diagnose-tests-lookup-extra-operand ()
  (dolist (fn '(cdr cdr-safe))
    (let* ((code (format "(let ((counts '((a . 4))) (i nil)) (1+ (%s (assq 'a counts) (1+ i))))" fn))
           (data (nth 2 (romacs-agent-diagnose-tests--eval code))))
      (should (equal "1+(nil)" (plist-get data :failingForm)))
      (should-not (string-search "assq" (plist-get data :nextStep))))))

(ert-deftest romacs-agent-diagnose-tests-public-mapconcat ()
  (let* ((code "(mapconcat #'identity '(\"a\" 2 \"c\") \",\")")
         (data (nth 2 (romacs-agent-diagnose-tests--eval code))))
    (should (string-prefix-p "mapconcat(" (plist-get data :failingForm)))
    (should (equal "romacs--concat-list" (plist-get (car (plist-get data :frames)) :fn)))
    (should (string-search "number-to-string" (plist-get data :nextStep)))))

(ert-deftest romacs-agent-diagnose-tests-concat-element ()
  (dolist (code '("(concat nil '(nil))" "(concat '(nil) nil)"))
    (let ((data (nth 2 (romacs-agent-diagnose-tests--eval code))))
      (should (string-search "characterp" (plist-get data :likelyCause)))
      (should-not (string-search "matches argument" (plist-get data :likelyCause)))
      (should (string-search "elements inside" (plist-get data :nextStep))))))

(ert-deftest romacs-agent-diagnose-tests-literal-callback-key ()
  (dolist (case '((" '(:done nil)" . "explicitly sets")
                  (" '(:other nil)" . "omits")
                  (" (list :done nil)" . nil)))
    (let* ((code (format "(let ((opts%s)) (funcall (plist-get opts :done) nil))" (car case)))
           (next (plist-get (nth 2 (romacs-agent-diagnose-tests--eval code)) :nextStep)))
      (should (string-search ":done in opts" next))
      (if (cdr case)
          (should (string-search (cdr case) next))
        (should-not (string-search "literal plist" next))))))

(ert-deftest romacs-agent-diagnose-tests-resignalled-arity ()
  (cl-letf (((symbol-function 'trial-unary)
             (lambda (x)
               (condition-case err (apply #'cons (list x))
                 (error (signal (car err) (cdr err)))))))
    (dolist (code '("(mapcar #'trial-unary '(1))"
                    "(let ((h (make-symbol \"trial\"))) (set h '(trial-unary)) (run-hook-with-args h 1))"))
      (let ((data (nth 2 (romacs-agent-diagnose-tests--eval code))))
        (should (string-search "cons" (plist-get data :likelyCause)))
        (should (string-search "required parameters" (plist-get data :nextStep)))))))

(ert-deftest romacs-agent-diagnose-tests-literal-alist ()
  (dolist (case '(("((a . 1))" . "omits") ("((b . nil))" . "stores nil")))
    (let* ((code (format "(let ((counts '%s)) (1+ (cdr (assq 'b counts))))" (car case)))
           (next (plist-get (nth 2 (romacs-agent-diagnose-tests--eval code)) :nextStep)))
      (should (string-search (cdr case) next)))))

(ert-deftest romacs-agent-diagnose-tests-callback-key-privacy ()
  (cl-letf (((symbol-function 'trial-check)
             (lambda (_key opts) (funcall (plist-get opts :done)))))
    (let ((answer (romacs-agent-diagnose-tests--eval "(trial-check :token '(:CANARY nil))")))
      (should (equal "void-function" (plist-get (nth 2 answer) :error)))
      (should-not (string-search "CANARY" (format "%S" answer))))))

(ert-deftest romacs-agent-diagnose-tests-caller-key ()
  (let* ((code "(let ((opts '(:done nil))) (mapcar (plist-get opts :done) '(1)))")
         (next (plist-get (nth 2 (romacs-agent-diagnose-tests--eval code)) :nextStep)))
    (should (string-search "Argument 1 to mapcar came from (plist-get opts :done)" next))
    (should (string-search "explicitly sets" next)))
  (let* ((code "(1+ (plist-get 'opts :count))")
         (next (plist-get (nth 2 (romacs-agent-diagnose-tests--eval code)) :nextStep)))
    (should (string-search ":count" next))
    (should-not (string-search "opts" next))))

;;; romacs-agent-diagnose-tests.el ends here
