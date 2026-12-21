;;; romacs-debug-call-tests.el --- Explain calls through aliases and nil callbacks -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-debug-explain)

(defmacro romacs-debug-call-tests--with-symbols (names &rest body)
  "Bind NAMES to fresh uninterned symbols named after them around BODY."
  (declare (indent 1))
  `(let ,(mapcar (lambda (name) `(,name (make-symbol ,(symbol-name name)))) names)
     ,@body))

(defun romacs-debug-call-tests--cause (err &optional callee arguments)
  (plist-get (romacs-debug-explain err callee arguments) :cause))

(ert-deftest romacs-debug-call-alias-arity ()
  (romacs-debug-call-tests--with-symbols (target alias outer)
    (defalias target (lambda (x &optional y) (list x y)))
    (defalias alias target)
    (defalias outer alias)
    (let ((cause (romacs-debug-call-tests--cause '(wrong-number-of-arguments (1 . 2) 0) outer)))
      (should (string-search "expected 1 to 2" cause))
      (should (string-search "the current definition of (outer x &optional y)" cause))
      (should (string-search "an alias of `target'" cause)))
    (let ((cause (romacs-debug-call-tests--cause (list 'wrong-number-of-arguments outer 3))))
      (should (string-search "expected 1 to 2" cause))
      (should (string-search "(outer x &optional y)" cause)))
    (should (equal (plist-get (romacs-debug-explain (list 'wrong-number-of-arguments alias 0)) :guide)
                   "alias"))))

(ert-deftest romacs-debug-call-alias-redefinition ()
  (romacs-debug-call-tests--with-symbols (target alias)
    (defalias target (lambda (x &optional y) (list x y)))
    (defalias alias target)
    (defalias target (lambda (a b c) (list a b c)))
    (let ((cause (romacs-debug-call-tests--cause '(wrong-number-of-arguments (1 . 2) 0) alias)))
      (should (string-search "expected at least 1" cause))
      (should-not (string-search "current definition" cause)))
    (let ((cause (romacs-debug-call-tests--cause '(wrong-number-of-arguments (3 . 3) 1) alias)))
      (should (string-search "the current definition of (alias a b c)" cause)))))

(ert-deftest romacs-debug-call-alias-subr ()
  (romacs-debug-call-tests--with-symbols (alias)
    (defalias alias 'car)
    (let ((cause (romacs-debug-call-tests--cause (list 'wrong-number-of-arguments alias 2))))
      (should (string-search "expected 1 for the current definition of `alias', an alias of `car'" cause)))))

(ert-deftest romacs-debug-call-alias-cycle-and-autoload ()
  (romacs-debug-call-tests--with-symbols (first second dormant alias)
    (fset first second)
    (ignore-errors (fset second first))
    (should-not (romacs-debug-explain--resolve first))
    (should-not (romacs-debug-explain--resolve second))
    (should-not (romacs-debug-explain (list 'wrong-number-of-arguments first 1)))
    (autoload dormant "romacs-debug-call-tests-missing")
    (defalias alias dormant)
    (let ((definition (symbol-function dormant)))
      (should-not (romacs-debug-explain (list 'wrong-number-of-arguments alias 1)))
      (should-not (string-search "current definition"
                                 (romacs-debug-call-tests--cause '(wrong-number-of-arguments (1 . 1) 0) alias)))
      (should (equal "The function to call was nil."
                     (romacs-debug-call-tests--cause '(void-function nil) alias '(nil))))
      (should (eq definition (symbol-function dormant))))))

(ert-deftest romacs-debug-call-alias-limit ()
  (let* ((symbols (cl-loop repeat 20 collect (make-symbol "hop")))
         (last (car (last symbols))))
    (cl-loop for (from to) on symbols while to do (defalias from to))
    (defalias last (lambda (x) x))
    (should (romacs-debug-explain--resolve (nth 10 symbols)))
    (should-not (romacs-debug-explain--resolve (car symbols)))))

(defun romacs-debug-call-tests--undocumented (fn items)
  (mapcar fn items))

(defun romacs-debug-call-tests--documented (fn items)
  "Apply FN to each of ITEMS."
  (mapcar fn items))

(defun romacs-debug-call-tests--plain (key items)
  "Look KEY up in ITEMS."
  (funcall (alist-get key items)))

(ert-deftest romacs-debug-call-nil-arguments ()
  (let ((answer (romacs-debug-explain '(void-function nil) 'romacs-debug-call-tests--documented '(nil (1)))))
    (should (string-search "Nil arguments to romacs-debug-call-tests--documented by current signature: fn."
                           (plist-get answer :cause)))
    (should (string-search "argument 1 (fn) to romacs-debug-call-tests--documented" (plist-get answer :next)))
    (should (string-search "romacs-debug-call-tests--documented documents: Apply FN to each of ITEMS."
                           (plist-get answer :next))))
  (let ((answer (romacs-debug-explain '(void-function nil) 'romacs-debug-call-tests--plain '(nil nil))))
    (should (string-search "current signature: key, items." (plist-get answer :cause)))
    (should (string-search "argument 1 (key), argument 2 (items)" (plist-get answer :next))))
  (let ((answer (romacs-debug-explain '(void-function nil) 'romacs-debug-call-tests--plain '(a ((a))))))
    (should (equal (plist-get answer :cause) "The function to call was nil."))
    (should (string-search "plist-get key" (plist-get answer :next)))))

(ert-deftest romacs-debug-call-nil-no-phantom-docstring ()
  (let ((next (plist-get (romacs-debug-explain '(void-function nil) 'romacs-debug-call-tests--undocumented '(nil nil))
                         :next)))
    (should-not (string-search "docstring" next))
    (should-not (string-search "documents" next)))
  (romacs-debug-call-tests--with-symbols (value-only)
    (defalias value-only (lambda (fn) "only a value"))
    (should-not (string-search "documents"
                               (plist-get (romacs-debug-explain '(void-function nil) value-only '(nil)) :next)))))

(ert-deftest romacs-debug-call-nil-through-alias ()
  (romacs-debug-call-tests--with-symbols (my-map)
    (defalias my-map 'romacs-debug-call-tests--documented)
    (let ((answer (romacs-debug-explain '(void-function nil) my-map '(nil (1)))))
      (should (string-search "Nil arguments to my-map by current signature: fn." (plist-get answer :cause)))
      (should (string-search "romacs-debug-call-tests--documented documents:" (plist-get answer :next)))
      (should-not (string-search "my-map documents" (plist-get answer :next)))
      (should (equal (plist-get answer :guide) "my-map")))))

(ert-deftest romacs-debug-call-nil-real-signal ()
  (let ((err (condition-case err (mapcar nil (list 1 2)) (void-function err))))
    (should (equal err '(void-function nil)))
    (let ((answer (romacs-debug-explain err 'mapcar '(nil (1 2)))))
      (should (string-search "current signature: function." (plist-get answer :cause)))
      (should (string-search "argument 1 (function) to mapcar" (plist-get answer :next))))))

(ert-deftest romacs-debug-call-hook-spelling ()
  (cl-letf (((symbol-function 'romacs-test-done) (lambda () t)))
    (should (equal "romacs-test-done" (romacs-debug-explain--hook-typo "romacs-test-dnoe")))
    (cl-letf (((symbol-function 'romacs-test-ndoe) (lambda () t)))
      (should-not (romacs-debug-explain--hook-typo "romacs-test-dnoe")))))

;;; romacs-debug-call-tests.el ends here
