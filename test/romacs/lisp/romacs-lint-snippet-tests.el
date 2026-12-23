;;; romacs-lint-snippet-tests.el --- Check agent drafts without running them -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:
(require 'ert)
(require 'cl-lib)
(require 'romacs-lint-snippet)

(defun romacs-lint-snippet-tests--rules (code)
  "Return the rule names reported for CODE."
  (mapcar (lambda (item) (plist-get item :rule))
          (plist-get (romacs-lint-code code) :findings)))

(ert-deftest romacs-lint-snippet-conditionals ()
  (should (equal (romacs-lint-snippet-tests--rules "(when x (unless y (car)))") '("arity")))
  (should-not (romacs-lint-snippet-tests--rules
               "(unless (not (fboundp 'draft-extension)) (draft-extension))"))
  (should-not (member "arity" (romacs-lint-snippet-tests--rules
                               "(defmacro when (&rest xs) nil) (when x (car))"))))

(ert-deftest romacs-lint-snippet-process-buffer ()
  (dolist (code '("(with-current-buffer (process-buffer proc) (insert text))"
                  "(when (process-buffer p) (run-at-time 1 nil (lambda () (kill-buffer (process-buffer p)))))"
                  "(and proc (with-current-buffer (process-buffer proc) t))"
                  "(when (buffer-name (process-buffer p)) (finish))"
                  "(unless (buffer-live-p (process-buffer p)) (kill-buffer (process-buffer p)))"
                  "(when (buffer-live-p (process-buffer q)) (set-buffer (process-buffer p)))"))
    (should (member "process-buffer" (romacs-lint-snippet-tests--rules code))))
  (dolist (code '("(let ((b (process-buffer p))) (when (buffer-live-p b) (kill-buffer b)))"
                  "(when (buffer-live-p (process-buffer p)) (with-current-buffer (process-buffer p) t))"
                  "(and (process-buffer p) (buffer-name (process-buffer p)))"
                  "(defun process-buffer (x) x) (kill-buffer (process-buffer p))"
                  "(defmacro with-current-buffer (x) x) (with-current-buffer (process-buffer p))"
                  "'(kill-buffer (process-buffer p))"))
    (should-not (member "process-buffer" (romacs-lint-snippet-tests--rules code)))))

(ert-deftest romacs-lint-snippet-image-precedence ()
  (dolist (case '(("when" "(when t)" macro)
                  ("trial-score" "(declare-function trial-score \"trial\" (xs cutoff)) (trial-score xs)" missing)))
    (pcase-let* ((`(,name ,code ,worker) case)
                 (report (romacs-lint-sources (list (cons nil code)) nil
                                              (list (list name '(2 . 2) worker)))))
      (should (equal (mapcar (lambda (item) (plist-get item :rule))
                             (plist-get report :findings))
                     '("image-drift" "arity"))))))

(ert-deftest romacs-lint-snippet-image-unknown ()
  (let* ((name (symbol-name (gensym "lint-image-uninterned-")))
         (report (romacs-lint-sources
                  '((nil . "(cl-defgeneric seq-filter (pred seq))")) nil
                  (list '("seq-filter" (2 . 2) (2 . 2)) (list name 'missing 'missing))))
         (item (aref (plist-get report :findings) 0)))
    (should (equal "unknown" (plist-get item :source)))
    (should (equal "image" (plist-get item :rule)))
    (should-not (intern-soft name))))

(ert-deftest romacs-lint-snippet-worker-definition ()
  (let ((prefix "(defun draft-score (x) x) "))
    (dolist (call '("(isolate-spawn 'draft-score 1)" "(isolate-spawn #'draft-score 1)"))
      (should (member "worker-definition" (romacs-lint-snippet-tests--rules (concat prefix call)))))
    (dolist (call '("(isolate-spawn 'draft-score 1 :require '(scores))"
                    "(isolate-spawn 'car xs)" "(isolate-spawn '(lambda (x) x) 1)"))
      (should-not (member "worker-definition" (romacs-lint-snippet-tests--rules (concat prefix call)))))))

(ert-deftest romacs-lint-snippet-worker-boundary ()
  (dolist (code '("(isolate-spawn (lambda (x) x) 1)"
                  "(defun score (x) (isolate-spawn #'(lambda () x)))"))
    (should (member "worker-closure" (romacs-lint-snippet-tests--rules code))))
  (should (member "immediate-await" (romacs-lint-snippet-tests--rules
                                     "(isolate-await (isolate-spawn 'car xs))")))
  (dolist (code '("(isolate-spawn '(lambda (x) x) 1)"
                  "(isolate-spawn #'car xs)"
                  "(mapcar (lambda (x) x) xs)"
                  "'(isolate-spawn (lambda () 1))"
                  "(defun isolate-spawn (f) (funcall f)) (isolate-spawn (lambda () 1))"
                  "(isolate-on-done job (lambda (done) (isolate-await done)))"))
    (should-not (cl-intersection '("worker-closure" "immediate-await")
                                 (romacs-lint-snippet-tests--rules code) :test #'equal))))

(ert-deftest romacs-lint-snippet-batch-worker ()
  (require 'romacs-agent-budget)
  (let* ((command "(list (expand-file-name invocation-name invocation-directory)
                         \"-Q\" \"--batch\" \"--eval\" code)")
         (call (format "(make-process :name \"job\" :command %s)" command)))
    (should (member "batch-worker" (romacs-lint-snippet-tests--rules call)))
    (should (member "batch-worker" (romacs-lint-snippet-tests--rules
                                    "(make-process :command (list exe \"-Q\" \"--batch\" \"--eval\" expr))")))
    (dolist (code (list "(make-process :command (list exe \"--batch\" \"--eval\" code))"
                        "(make-process :command (list \"other\" \"--batch\" \"--eval\" code))"
                        "(make-process :command (list invocation-name \"--batch\" \"-l\" file))"
                        "(make-process :command (list invocation-name \"--eval\" code))"
                        (concat "'" call)
                        (concat "(defun make-process (&rest args) args)" call)))
      (should-not (member "batch-worker" (romacs-lint-snippet-tests--rules code))))))

(ert-deftest romacs-lint-snippet-session-discovery ()
  (require 'romacs-agent-api)
  (dolist (name '(romacs-session-metadata romacs-agent--require-session-record))
    (should (string-match-p "romacs-agent-list :parent ID :ids-only t"
                            (romacs-lint-snippet--missing name))))
  (should-not (string-match-p "ids-only" (romacs-lint-snippet--missing 'other-session)))
  (should-not (romacs-lint-snippet-tests--rules
               "(defun romacs-session-metadata (id) id) (romacs-session-metadata 1)")))

(ert-deftest romacs-lint-snippet-agent-advice ()
  (require 'romacs-agent-budget)
  (dolist (pair '(("(make-thread (lambda () 1))" . "isolate-spawn")
                  ("(romacs-worker-submit task)" . "isolate-spawn")
                  ("(romacs-async thunk)" . "isolate-on-done")
                  ("(thread-join job)" . "isolate-on-done")
                  ("(shell-command-to-string cmd)" . "make-process")
                  ("(accept-process-output p)" . "sentinel")))
    (should (seq-some (lambda (item) (string-search (cdr pair) (plist-get item :message)))
                      (plist-get (romacs-lint-code (car pair)) :findings)))))

(ert-deftest romacs-lint-snippet-calls ()
  (let ((items (plist-get (romacs-lint-code "; draft\n(car)\n(buffer-read-only)") :findings)))
    (should (equal (plist-get (aref items 0) :rule) "arity"))
    (should (= (plist-get (aref items 0) :line) 2))
    (should (equal (plist-get (aref items 1) :rule) "variable-as-function")))
  (should (equal (romacs-lint-snippet-tests--rules "(romacs-lint-no-such-call)") '("undefined")))
  (should-not (romacs-lint-snippet-tests--rules
               "(if (fboundp 'romacs-lint-no-such-call) (romacs-lint-no-such-call))"))
  (should-not (romacs-lint-snippet-tests--rules "'((car) (romacs-lint-no-such-call))"))
  (should (equal (romacs-lint-snippet-tests--rules
                  "(draft 1) (defun draft (a b) (+ a b))") '("arity"))))

(ert-deftest romacs-lint-snippet-repair ()
  (let* ((print-level 1) (print-length 1)
         (report (romacs-lint-code "(romacs-lint-code)\n; comment\n(car"))
         (items (plist-get report :findings)))
    (should (equal "read" (plist-get (aref items 0) :rule)))
    (should (= 3 (plist-get (aref items 0) :line)))
    (should (string-search "(romacs-lint-code code)" (plist-get (aref items 1) :message)))))

(ert-deftest romacs-lint-snippet-owner ()
  (let* ((name 'romacs-lint-snippet-tests--owner)
         (old (get name 'romacs-lint-hint))
         (code "(romacs-lint-snippet-tests--owner 1)"))
    (cl-letf (((symbol-function name) #'identity))
      (unwind-protect
          (progn
            (should-not (romacs-lint-snippet-tests--rules code))
            (put name 'romacs-lint-hint "Use the native index")
            (should (equal (romacs-lint-snippet-tests--rules code) '("owner-hint")))
            (should (string-match-p "native index" (json-serialize (romacs-lint-code code))))
            (put name 'romacs-lint-hint (make-string 500 ?x))
            (let ((items (plist-get (romacs-lint-code code) :findings)))
              (should (string-suffix-p (make-string 500 ?x) (plist-get (aref items 0) :message))))
            (should-not (romacs-lint-snippet-tests--rules
                         (concat "(defun romacs-lint-snippet-tests--owner (x) x)" code))))
        (put name 'romacs-lint-hint old)))))

(defvar romacs-lint-snippet-tests--ran nil)
(defmacro romacs-lint-snippet-tests--macro ()
  (setq romacs-lint-snippet-tests--ran t))

(ert-deftest romacs-lint-snippet-no-execution ()
  (let ((romacs-lint-snippet-tests--ran nil))
    (should (equal (romacs-lint-snippet-tests--rules
                    "(setq romacs-lint-snippet-tests--ran t)
                     (defun romacs-lint-never-defined () nil)
                     (romacs-lint-snippet-tests--macro)") '("unexpanded")))
    (should-not romacs-lint-snippet-tests--ran)
    (should-not (fboundp 'romacs-lint-never-defined))))

(ert-deftest romacs-lint-snippet-worker ()
  (let* ((body "(let ((n 0)) (while xs (setq n (+ n (car xs)) xs (cdr xs))) n)")
         (code (concat "(defun tally (xs) " body ")"))
         (items (plist-get (romacs-lint-code code) :findings)))
    (should (equal (mapcar (lambda (item) (plist-get item :rule)) items) '("worker-candidate")))
    (dolist (word '("measure" "batch" "isolate-spawn" "explicit" "isolate-on-done" "VM2-ISOLATE"))
      (should (string-search word (plist-get (aref items 0) :message))))
    (dolist (state '("fill-column" "(current-buffer)" "(when xs (point))"))
      (should-not (member "worker-candidate" (romacs-lint-snippet-tests--rules
                                             (concat "(defun draft (xs) " state " " body ")")))))))

(ert-deftest romacs-lint-snippet-worker-quiet ()
  (dolist (code '("(defun tiny (x)
                    (or (stringp x) (symbolp x) (floatp x) (integerp x)
                        (and (consp x) (eq (car x) (cdr x)))))"
                  "(defun romacs-fontify--span-index (spans stride pos)
                    (let ((low 0) (high (/ (length spans) stride)))
                      (while (< low high)
                        (let ((mid (/ (+ low high) 2)))
                          (if (<= (aref spans (1+ (* stride mid))) pos)
                              (setq low (1+ mid)) (setq high mid))))
                      (* stride low)))"
                  "(defun draft (xs) (lambda () (while xs (setq xs (cdr xs)))))"
                  "(defun draft (xs) #'(lambda () (while xs (setq xs (cdr xs)))))"
                  "(defun draft (xs) (let ((xs '(1 2))) (while xs (setq xs (cdr xs)))))"
                  "(defun draft (xs ys) (while xs (setq ys (cdr ys))))"))
    (should-not (member "worker-candidate" (romacs-lint-snippet-tests--rules code)))))

(ert-deftest romacs-lint-snippet-data ()
  (dolist (code '("(alist-get 'a '((a . 1)))" "(let ((x '(1 . 2))) (car x))"
                  "; #1\n(+ #16rff 1)" "\"#42\""))
    (should-not (romacs-lint-snippet-tests--rules code)))
  (should (equal (romacs-lint-snippet-tests--rules "(lambda (x) (car))") '("arity")))
  (should (equal (romacs-lint-snippet-tests--rules
                  "(defun draft (x) (declare (indent 1)) (car))") '("arity"))))

(ert-deftest romacs-lint-snippet-malformed ()
  ;; One is marked, and what is around it is checked.
  (dolist (code '("(defun . 1)" "(defun draft . 1)" "(defun draft (x) . 1) (draft)" "(defun draft)"))
    (should (equal (romacs-lint-snippet-tests--rules (concat code " (car)")) '("malformed" "arity"))))
  (dolist (code '("(setq 1 2)" "(let ((1 2)) 3)" "(let* ((1 2)) 3)" "#'(lambda (1) 2)"))
    (should (equal (romacs-lint-snippet-tests--rules (concat code " (car)"))
                   '("malformed" "arity")))))

(ert-deftest romacs-lint-snippet-reader ()
  (dolist (code '("#1=(x . #1#)" "#1#" "?\\N{BULLET}" "\"\\N{BULLET}\""))
    (should-error (romacs-lint-code code) :type 'user-error))
  (should-not (romacs-lint-snippet-tests--rules
               "; #1= \\N{BULLET}\n(defun draft () \"#1=(x . #1#) \\\\N{NAME}\" nil)"))
  (should (equal (romacs-lint-snippet-tests--rules "(car") '("read"))))

(ert-deftest romacs-lint-snippet-large ()
  (let* ((name (make-string 500 ?x))
         (code (concat ";" (make-string 3000 ?λ) "\n"
                       (mapconcat #'identity (make-list 80 "(car)") "\n")
                       "\n(" name ")\n"
                       (mapconcat #'identity (make-list 60 "(progn ") "")
                       "(car)" (make-string 60 ?\))))
         (report (romacs-lint-code code))
         (items (plist-get report :findings)))
    (should (eq :false (plist-get report :truncated)))
    (should (= 82 (length items)))
    (should (equal name (plist-get (aref items 80) :symbol)))
    (should (= 83 (plist-get (aref items 81) :line)))))

(ert-deftest romacs-lint-snippet-invalid-utf8 ()
  (let* ((raw (decode-coding-string (unibyte-string 40 97 255 41) 'utf-8))
         (report (romacs-lint-sources (list (cons "bad.el" raw) '("good.el" . "(car)"))))
         (items (plist-get report :findings)))
    (should (equal '("read" "arity") (mapcar (lambda (x) (plist-get x :rule)) items)))
    (should (equal "bad.el" (plist-get (aref items 0) :file)))
    (should (stringp (json-serialize report)))))

(ert-deftest romacs-lint-snippet-macro-namespace ()
  (let* ((report (romacs-lint-code "(defmacro draft-m (x) x)
(let ((draft-m (car))) draft-m)
(draft-m (car))"))
         (items (plist-get report :findings)))
    (should (equal (mapcar (lambda (item) (plist-get item :rule)) items)
                   '("unexpanded" "arity" "unexpanded")))
    (should (equal "car" (plist-get (aref items 1) :symbol)))
    (should (= 2 (plist-get (aref items 1) :line)))))

(ert-deftest romacs-lint-snippet-sources ()
  (let* ((romacs-lint-snippet-tests--ran nil)
         (report (romacs-lint-sources
                  '(("a.el" . "(draft 1)\n(draft)\n(list (draft-m (car)))\n(")
                    ("b.el" . "(defun draft (x) x)
                               (defmacro draft-m (x) (setq romacs-lint-snippet-tests--ran t))")
                    (nil . "(car)"))))
         (items (plist-get report :findings)))
    (should (equal (mapcar (lambda (item) (plist-get item :rule)) items)
                   '("read" "arity" "unexpanded" "unexpanded" "arity")))
    (should (equal (mapcar (lambda (item) (plist-get item :file)) items)
                   '("a.el" "a.el" "a.el" "b.el" nil)))
    (should (= 4 (plist-get (aref items 0) :line)))
    (should (= 2 (plist-get (aref items 1) :line)))
    (should-not romacs-lint-snippet-tests--ran)
    (should-not (fboundp 'draft-m)))
  (dolist (bad '(42 ((1 . "x")) (("a.el" . 1)) (nil)))
    (should-error (romacs-lint-sources bad) :type 'user-error)))

(ert-deftest romacs-lint-snippet-context ()
  (let* ((api '(("dep.el" . "(car) (defsubst lint-dep (x) x) (cl-defun lint-key (&key y) y)
                   (cl-defstruct (lint-row (:constructor lint-build) (:copier nil)) value)")))
         (code "(lint-dep) (lint-key :y 1) (lint-row-value) (lint-build)
                (make-lint-row) (copy-lint-row) (lint-row) (lint-row-typo)")
         (items (plist-get (romacs-lint-sources (list (cons "a.el" code)) api) :findings)))
    (should (equal (mapcar (lambda (x) (plist-get x :rule)) items)
                   '("arity" "arity" "undefined" "undefined" "undefined" "undefined")))
    (should (equal (mapcar (lambda (x) (plist-get x :symbol)) items)
                   '("lint-dep" "lint-row-value" "make-lint-row" "copy-lint-row" "lint-row" "lint-row-typo")))
    (should-not (fboundp 'lint-build))
    (should-error (romacs-lint-sources nil '(("broken.el" . "(car"))) :type 'user-error)))

(ert-deftest romacs-lint-snippet-group ()
  (let* ((code "(lint-absent)\n(car) (lint-absent) (car)\n(lint-absent)")
         (sources (list (cons "one" code) (cons "two" code)))
         (items (plist-get (romacs-lint-sources sources) :findings)))
    (should (= 6 (length items)))
    (should (equal [1 2 3] (plist-get (aref items 0) :lines)))
    (should (equal "two" (plist-get (aref items 3) :file)))
    (should (= 5 (length (plist-get (romacs-lint-code code) :findings))))))

(ert-deftest romacs-lint-snippet-dispatch-arity ()
  (let ((context '(("api.el" . "(cl-defgeneric lint-close (conn))
                       (cl-defmethod lint-close ((conn t) &optional cleanup) cleanup)"))))
    (should (equal [] (plist-get (romacs-lint-sources '(("caller.el" . "(lint-close c t)"))
                                                     context)
                                 :findings)))))

(ert-deftest romacs-lint-snippet-separate-namespaces ()
  (let* ((input '(("caller.el" . "(buffer-read-only)")))
         (items (plist-get (romacs-lint-sources input) :findings)))
    (should (equal "warning" (plist-get (aref items 0) :level)))
    (should (equal [] (plist-get (romacs-lint-sources input '(("api.el" . "(defun buffer-read-only () t)")))
                                 :findings)))))

(ert-deftest romacs-lint-snippet-context-advice ()
  (let* ((api '(("dep.el" . "(defun lint-deprecated (x) x)")))
         (caller '(("use.el" . "(lint-deprecated 1)")))
         (before (symbol-plist 'lint-deprecated)))
    (unwind-protect
        (progn
          (put 'lint-deprecated 'romacs-lint-hint "Prefer lint-new.")
          (put 'lint-deprecated 'byte-obsolete-info '(lint-new nil "1"))
          (should (equal '("obsolete" "owner-hint")
                         (mapcar (lambda (item) (plist-get item :rule))
                                 (plist-get (romacs-lint-sources caller api) :findings))))
          (should (equal [] (plist-get (romacs-lint-sources (append caller api)) :findings))))
      (setplist 'lint-deprecated before))))

(ert-deftest romacs-lint-snippet-context-precedence ()
  (let ((fn '(("f.el" . "(defun lint-collision (x y) x) (lint-collision 1)")))
        (macro (list (cons "m.el" nil))))
    (let* ((draft '(("f.el" . "(defun lint-collision (x y) x) (lint-collision 1) (mapcar #'lint-collision xs)")))
           (context '(("old.el" . "(defalias 'lint-collision #'identity)")))
           (items (plist-get (romacs-lint-sources draft context) :findings))
           (rules (mapcar (lambda (item) (plist-get item :rule)) items)))
      (should (member "arity" rules))
      (should (member "callback-arity" rules)))
    (dolist (head '(defmacro cl-defmacro))
      (setcdr (car macro) (format "(%s lint-collision (x) x) (lint-collision 1)" head))
      (let ((items (plist-get (romacs-lint-sources fn macro) :findings)))
        (should (equal '("arity") (mapcar (lambda (item) (plist-get item :rule)) items))))
      (should (seq-some (lambda (x) (equal (plist-get x :symbol) "lint-collision"))
                        (plist-get (romacs-lint-sources macro fn) :findings))))))

(ert-deftest romacs-lint-snippet-typed-struct ()
  (let ((api '(("dep.el" . "(cl-defstruct (lint-box (:type list) :named (:constructor)) id)
                              (cl-defstruct (lint-pair (:type list) (:constructor pair (x))) x)")))
        (calls '(("use.el" . "(lint-box-id x) (make-lint-box) (lint-box-p x)
                                (lint-pair-x x) (pair 1) (lint-pair-p x)"))))
    (should (equal '("lint-pair-p")
                   (mapcar (lambda (x) (plist-get x :symbol))
                           (plist-get (romacs-lint-sources calls api) :findings))))))

(ert-deftest romacs-lint-snippet-method-options ()
  (should (equal '("arity") (romacs-lint-snippet-tests--rules
                             "(cl-defgeneric lint-g (x) (declare (indent 1)) \"Doc\" (:method (x) (car)))"))))

;;;; Places

(defun romacs-lint-snippet-tests--places (text)
  "Each finding `romacs-lint-places' gives in TEXT, as (RULE LINE MARKED-TEXT)."
  (mapcar (lambda (item)
            (list (plist-get item :rule) (plist-get item :line)
                  (when-let* ((beg (plist-get item :beg))) (substring text (1- beg) (1- (plist-get item :end))))))
          (romacs-lint-places "draft.el" text)))

(ert-deftest romacs-lint-snippet-marks-the-call ()
  "A finding is at the call it is about, not at its definition."
  (dolist (case '(("(defun f (x)\n  \"Doc car.\"\n  ;; (car x x)\n  (car x)\n  (car x x))" "arity" 5 "car")
                  ("(defun f (x)\n  (g x)\n  (g))\n(defun g (x) x)" "arity" 3 "g")
                  ("(defun f (x)\n  (when x\n    `(a ,(car x x))\n    (cdr)))" "arity" 4 "cdr")
                  ("(progn\n (defun f ()\n  (cons 1)))" "arity" 3 "cons")
                  ("(defun f ()\n  \"é漢字\"\n  (no-such-lint-call))" "undefined" 3 "no-such-lint-call")
                  ("(defun f (xs)\n  (mapc\n   #'no-such-lint-name xs))" "undefined" 3 "no-such-lint-name")))
    (should (member (cdr case) (romacs-lint-snippet-tests--places (car case))))))

(ert-deftest romacs-lint-snippet-places-each-occurrence ()
  (let ((text "(defun f ()\n  (no-such-lint-call)\n  (no-such-lint-call))"))
    (should (equal '(("undefined" 2 "no-such-lint-call") ("undefined" 3 "no-such-lint-call"))
                   (romacs-lint-snippet-tests--places text)))
    (let ((found (plist-get (romacs-lint-sources (list (cons "draft.el" text))) :findings)))
      (should (= 1 (length found)))
      (should (equal [2 3] (plist-get (aref found 0) :lines)))
      (should-not (plist-member (aref found 0) :beg)))))

(ert-deftest romacs-lint-snippet-whole-form-finding-has-no-place ()
  "What is about a whole definition does not borrow the last call's place."
  (pcase-dolist (`(,rule ,_ ,marked)
                 (romacs-lint-snippet-tests--places
                  "(defvar xs nil)\n(defun f (ys)\n  (car ys)\n  (let ((xs nil))\n    (while ys (push (pop ys) xs))\n    xs))"))
    (should-not (and (equal rule "special-accumulator") marked))))

(ert-deftest romacs-lint-snippet-broken-form-hides-only-itself ()
  "What does not read costs its own form's findings, not the rest's."
  (dolist (broken '("(defun f (x)\n  (when x (car x))" "(defun f (x) (car x)))" "(defun f () #1=(a))"
                    "(defun f () \"\\N{LATIN SMALL LETTER A}\")"))
    (let ((found (romacs-lint-snippet-tests--places
                  (concat "(defun a () (g 1))\n" broken "\n\n(defun g (x) x)\n(defun b () (g))\n"))))
      (should (= 1 (cl-count "read" found :key #'car :test #'equal)))
      (should (member (list "arity" (+ 5 (cl-count ?\n broken)) "g") found))
      ;; `g' is defined after the broken form.
      (should-not (cl-find "undefined" found :key #'car :test #'equal)))))

(ert-deftest romacs-lint-snippet-unsupported-syntax-keeps-places ()
  "A label made invalid does not move what follows, nor is it an error."
  (let ((text ";; #1234=\n(defvar a '#12=(b))\n(car 1 2)"))
    (should (equal '("hint" "error")
                   (mapcar (lambda (item) (plist-get item :level)) (romacs-lint-places "draft.el" text))))
    (should (equal '(("read" 2 "(") ("arity" 3 "car")) (romacs-lint-snippet-tests--places text)))))

(ert-deftest romacs-lint-snippet-tells-what-may-be-a-macro ()
  (let ((found (romacs-lint-places "draft.el" "(no-such-lint-with (car db 3) (list (cdr)))\n(car)")))
    (should (equal '((no-such-lint-with) (no-such-lint-with) nil)
                   (cl-loop for item in found when (equal (plist-get item :rule) "arity")
                            collect (plist-get item :unknown))))))

(ert-deftest romacs-lint-read-placed-reads-the-same-forms ()
  "Reading with places gives what `read' gives, and each place is its name's."
  (let* ((text "(a (b . c) #'d '(e) `(f ,g ,@(h)) [i (j)] \"k\" ?l #s(m n) (\"o\" p) (nil . q) () \\r\\ s)")
         (places (make-hash-table :test #'eq))
         (form (with-temp-buffer
                 (insert text) (goto-char (point-min))
                 (funcall (romacs-lint-read-placed places) (current-buffer)))))
    (should (equal form (read text)))
    ;; `g' follows a comma, `p' a string: only the comma is a prefix.
    (should (equal '("a" "b" "d" "e" "f" "g" "h")
                   (let (names)
                     (maphash (lambda (_ place)
                                (let ((name (substring text (1- (car place)) (1- (cdr place)))))
                                  (when (string-match-p "\\`[a-hp]\\'" name) (push name names))))
                              places)
                     (sort (delete-dups names) #'string<))))))

(provide 'romacs-lint-snippet-tests)
;;; romacs-lint-snippet-tests.el ends here
