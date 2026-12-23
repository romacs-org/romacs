;;; custom-type-tests.el --- Matching and reading values of a `:type' -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'custom-type)
(require 'cus-edit)

(defun custom-type-tests--check (rows)
  "Check ROWS, each (TYPE FITTING NOT-FITTING), two lists of values."
  (pcase-dolist (`(,type ,yes ,no) rows)
    (dolist (value yes)
      (ert-info ((format "%S takes %S" type value))
        (should (custom-type-match-p type value))
        (should-not (custom-type-mismatch type value))))
    (dolist (value no)
      (ert-info ((format "%S refuses %S" type value))
        (should-not (custom-type-match-p type value))
        (should (stringp (custom-type-mismatch type value)))))))

(ert-deftest custom-type-matches-simple-types ()
  (custom-type-tests--check
   '((nil (1 "a" nil) ())
     (sexp (1 nil (a . b)) ())
     (integer (0 -3) (1.0 "1" nil))
     (natnum (0 3) (-3 1.0))
     (number (1 2.5) ("1" nil))
     (float (2.5) (2 nil))
     (string ("" "a") (a nil 1))
     (regexp ("a+") ("[" nil 1))
     (symbol (a nil :k) ("a" 1))
     (variable (load-path) ("load-path"))
     (function (car (lambda (x) x)) (custom-type-tests--no-such 1 nil))
     (character (?a) (-1 "a"))
     (boolean (t nil) (1 a))
     (file ("/no/such") (nil a))
     ((file :must-match t) ("/") ("/no/such" nil))
     (directory ("/") (nil))
     (key ("C-c a") ("C-c  zz" nil 1))
     (key-sequence ("a" [f1]) (a nil))
     (face (default) (custom-type-tests--no-such 1))
     (color ("#fff" "#112233") ("#ff" nil "#zzz"))
     (coding-system (utf-8 nil) ("utf-8"))
     ((const a) (a) (b nil))
     ((const :value 3) (3) (4))
     ((other x) (x 1 nil) ())
     ((restricted-sexp :match-alternatives (stringp 'nil 't)) ("a" nil t) (a 1)))))

(ert-deftest custom-type-matches-composite-types ()
  (custom-type-tests--check
   '(((choice (const nil) integer) (nil 1) ("a" t))
     ((radio string (repeat string)) ("a" ("a" "b") nil) (1 (1)))
     ((repeat integer) (nil (1 2)) ((1 a) 1 (1 . 2)))
     ((list integer string) ((1 "a")) ((1) (1 "a" 2) ("a" 1) (1 . "a") 1))
     ((list integer symbol) ((1 a) (1)) (nil))
     ((group (const a) (repeat :inline t integer)) ((a) (a 1 2)) ((a 1 b) (1)))
     ((vector integer (repeat :inline t string)) ([1] [1 "a" "b"]) ([] [1 2] (1)))
     ((cons symbol integer) ((a . 1)) ((a 1) (a) nil a))
     ((set (const a) (const b) integer) (nil (b a) (3 a)) ((a a) (c) a (a . b)))
     ((set :greedy t (const a)) ((a)) ((a c)))
     ((plist :key-type symbol :value-type integer) (nil (:a 1 :b 2)) ((:a) (:a x)))
     ((plist :options ((:a string)) :value-type integer) ((:a "x" :b 1) (:b 1 :a "x")) ((:b "x")))
     ((alist :key-type string :value-type integer) (nil (("a" . 1))) ((("a" . "b")) ((a . 1)) (("a" . 1) 2)))
     ((alist :options (a (b string)) :key-type string :value-type integer)
      (((a . 1) (b . "x") ("c" . 2)) (("c" . 2) (a . 1))) (((a . "x")) ((d . 1))))
     ((list (choice (const :inline t (a b)) (const c))) ((a b) (c)) ((a) (a b c)))
     ((list (option (const a)) integer) ((a 1) (1)) ((a) (a a 1)))
     ((single-or-list symbol (repeat integer)) (a (a) (a (1 2))) (1 (a 1)))
     (list (nil) ((1) a))
     (hook (nil car (car cdr)) ((1) "a"))
     (buffer-predicate (t "x" (or (major-mode . a) (not "b"))) ((or 1) 3)))))

(ert-deftest custom-type-a-repeat-of-what-may-be-empty-ends ()
  (should (custom-type-match-p '(repeat (set :inline t (const a))) '(a a)))
  (should-not (custom-type-match-p '(repeat (set :inline t (const a))) '(a b))))

(define-widget 'custom-type-tests--tree 'lazy
  "A leaf, or a list of trees."
  :type '(choice integer (repeat custom-type-tests--tree)))

(define-widget 'custom-type-tests--even 'integer
  "An even integer."
  :match (lambda (_widget value) (cl-evenp value)))

(define-widget 'custom-type-tests--pair 'list
  "Two of the member type."
  :convert-widget (lambda (widget)
                    (let ((type (car (widget-get widget :args))))
                      (widget-put widget :args (list type type))
                      widget)))

(ert-deftest custom-type-matches-a-package-s-own-types ()
  (custom-type-tests--check
   '((custom-type-tests--tree (1 (1 (2 (3)))) (a (1 (a))))
     ((choice custom-type-tests--even string) (2 "a") (3 a))
     ((custom-type-tests--pair string) (("a" "b")) (("a") ("a" "b" "c")))
     ;; Functions a `:match' in the wild calls.
     ((repeat :match (lambda (widget value)
                       (or (stringp value) (widget-editable-list-match widget value)))
              regexp)
      ("a" ("a" "b")) (1 (1)))
     ((group :match (lambda (widget value) (or (eq value 'all) (widget-group-match widget value)))
             integer)
      (all (1)) (some))
     ((integer :match (lambda (widget value)
                        (and (integerp value) (< value (widget-get widget :limit))))
               :limit 5)
      (4) (5))
     ((choice :convert-widget (lambda (widget)
                                (widget-put widget :args (list (widget-convert '(const a))))
                                widget))
      (a) (b)))))

(ert-deftest custom-type-a-list-of-c-doc-styles-ends ()
  "GNU's matcher never returned for a list of symbols."
  (require 'cc-vars)
  (custom-type-tests--check
   `((c-symbol-list (javadoc (javadoc) (javadoc gtkdoc)) ("javadoc" (javadoc "gtkdoc")))
     (,(custom-variable-type 'c-doc-comment-style)
      (javadoc (javadoc) ,(eval (car (get 'c-doc-comment-style 'standard-value)) t)) (("javadoc"))))))

(ert-deftest custom-type-a-validator-does-not-decide-a-match ()
  (should (custom-type-match-p '(integer :validate (lambda (widget) widget)) 1)))

(ert-deftest custom-type-convert-leaves-the-type-alone ()
  (let* ((type '(list :tag "T" (const a) (repeat string))) (copy (copy-tree type))
         (widget (widget-convert type :value 3)))
    (should (equal type copy))
    (should (widgetp widget))
    (should (equal (widget-get widget :tag) "T"))
    (should (= (widget-value widget) 3))
    (should (equal (mapcar #'widget-type (widget-get widget :args)) '(const repeat)))
    (widget-put widget :tag "U")
    (should (equal type copy))))

(ert-deftest custom-type-says-why ()
  (pcase-dolist (`(,type ,value ,reason)
                 '((integer "a" "\"a\" is not an integer")
                   (custom-type-tests--no-such 1 "no option type is named custom-type-tests--no-such")
                   ((repeat string) ("a" 3) "3 is not a string")
                   ((alist :key-type symbol :value-type integer) ((a . 1) (b . x)) "x is not an integer")
                   ((list integer string) (1 "a" b) "(1 \"a\" b) is too long")
                   ((list integer string) (1) "(1) is too short")
                   ((repeat string) "a" "\"a\" is not a list")
                   ((choice (const :tag "None" nil) (const auto) integer) x
                    "x is none of: None, auto, Integer")
                   ((set (const a) (const b)) (a c) "c is none of: a, b")
                   ((restricted-sexp :match-alternatives (stringp) :type-error "want text") 1
                    "1: want text")))
    (should (equal (custom-type-mismatch type value) reason))))

(defun custom-type-tests--read (type answer &optional value unbound)
  "What `custom-type-read' makes of TYPE when the user gives ANSWER.
Return (RESULT . INITIAL-OR-DEFAULT), what VALUE offered unless UNBOUND."
  (let (offered)
    (cl-letf (((symbol-function 'completing-read)
               (lambda (_ _ &optional _ _ initial _ default &rest _)
                 (setq offered (or initial default))
                 (if (equal answer "") (or default "") answer)))
              ((symbol-function 'read-string)
               (lambda (_ &optional initial &rest _) (setq offered initial) answer))
              ((symbol-function 'read-from-minibuffer)
               (lambda (_ &optional initial _ _ &rest _) (setq offered initial) (read answer)))
              ((symbol-function 'y-or-n-p) (lambda (_) answer)))
      (cons (custom-type-read type "Set x to value: " value unbound) offered))))

(ert-deftest custom-type-reads-a-value ()
  (should (equal (custom-type-tests--read 'integer "7" 3) '(7 . "3")))
  (should (equal (custom-type-tests--read 'integer "7" nil t) '(7)))
  (should (equal (custom-type-tests--read '(repeat string) "(\"a\")" '("b")) '(("a") . "(\"b\")")))
  (should (equal (custom-type-tests--read 'string "x" "y") '("x" . "y")))
  (should (equal (custom-type-tests--read 'symbol "x" 'y) '(x . "y")))
  (should (equal (custom-type-tests--read 'function "(lambda () 1)" 'car) '((lambda () 1) . "car")))
  (should (equal (custom-type-tests--read 'boolean t) '(t)))
  (should (equal (custom-type-tests--read 'key-sequence "C-a") '([1])))
  (should (equal (custom-type-tests--read '(choice (const :tag "None" nil) (const all)) "all" nil)
                 '(all . "None")))
  (should (equal (custom-type-tests--read '(choice (const a) (other :tag "Rest" z)) "Rest" 'a) '(z . "a")))
  (should-error (custom-type-tests--read 'integer "\"a\"") :type 'user-error))

(ert-deftest custom-type-setters-check ()
  (defcustom custom-type-tests--option 1 "." :type 'integer :group 'lisp)
  (let ((custom-type-tests--option 1) said)
    (cl-letf (((symbol-function 'warn)
               (lambda (&rest args) (setq said (apply #'format-message args)))))
      (setopt custom-type-tests--option 2)
      (should-not said)
      (setopt custom-type-tests--option "a")
      (should (string-search "\"a\" is not an integer" said)))
    (should-error (set-variable 'custom-type-tests--option 'b) :type 'user-error)
    (set-variable 'custom-type-tests--option 4)
    (should (= custom-type-tests--option 4)))
  (should-not (featurep 'wid-edit)))

(ert-deftest custom-type-reads-nil-no-value-and-an-empty-name-apart ()
  (dolist (type '(symbol variable))
    (should (equal (custom-type-tests--read type "" nil) '(nil . "nil")))
    (should (equal (custom-type-tests--read type "" 'load-path) '(load-path . "load-path")))
    (should (equal (custom-type-tests--read type "" (intern "")) (cons (intern "") "")))
    (should (equal (custom-type-tests--read type "load-path" nil t) '(load-path)))
    (should-error (custom-type-tests--read type "" nil t) :type 'user-error))
  (should-error (custom-type-tests--read 'function "" nil t) :type 'user-error)
  (should-error (custom-type-tests--read 'function "" nil) :type 'user-error)
  ;; Options that are nil unless set.
  (require 'image-converter)
  (require 'use-package-core)
  (dolist (option '(image-converter use-package-always-pin))
    (let ((type (custom-variable-type option)))
      (should (equal (custom-type-tests--read type "" nil) '(nil . "nil")))
      (should-error (custom-type-tests--read type "" nil t) :type 'user-error))))

(ert-deftest custom-type-offers-alternatives-of-one-label-apart ()
  (require 'ediff-merg)
  (let ((type (custom-variable-type 'ediff-combination-pattern)) (value ediff-combination-pattern))
    (should (= (length value) 7))
    (dolist (row `((nil ,(prin1-to-string value) ,value)
                   ("List" nil ("<" A "=" B ">"))
                   ("List<2>" ,(prin1-to-string value) ,value)))
      (let (labels first initial)
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (_ table &optional _ _ _ _ default &rest _)
                     (setq labels (all-completions "" table) first default)
                     (or (car row) default)))
                  ((symbol-function 'read-from-minibuffer)
                   (lambda (_ &optional start &rest _) (setq initial start) (nth 2 row))))
          (should (equal (custom-type-read type "Set: " value) (nth 2 row)))
          (should (equal labels '("List" "List<2>")))
          (should (equal first "List<2>"))
          (should (equal initial (nth 1 row))))))))

(defcustom custom-type-tests--number 1 "An option no text fits." :type 'integer :group 'lisp)

(defcustom custom-type-tests--numbers nil "An option no text in a list fits." :type '(repeat integer) :group 'lisp)

(defun custom-type-tests--said (function)
  "Every warning and error message that calling FUNCTION makes, as one string."
  (let ((said nil))
    (cl-letf (((symbol-function 'display-warning) (lambda (_ message &rest _) (push message said)))
              ((symbol-function 'read-multiple-choice) (lambda (prompt &rest _) (push prompt said) '(?d "discard"))))
      (condition-case failure (funcall function)
        (error (push (error-message-string failure) said))))
    (string-join said "\n")))

(ert-deftest custom-type-says-no-secret ()
  (require 'romacs-option)
  (let ((secret (propertize "hunter2" 'romacs-secret t)) (custom-type-tests--number 1) (custom-type-tests--numbers nil))
    (pcase-dolist (`(,option ,value) `((custom-type-tests--number ,secret)
                                      (custom-type-tests--number (a ,secret))
                                      (custom-type-tests--numbers (1 ,secret))))
      (dolist (set (list (lambda () (user-error "%s" (custom-type-mismatch (custom-variable-type option) value)))
                         (lambda () (custom-type-tests--reading option value))
                         (lambda () (setopt--set option value))
                         (lambda () (with-temp-buffer (setopt--set-local option value)))
                         (lambda () (let ((setopt-local-type-mismatch t)) (setopt--set-local option value)))
                         (lambda () (custom-type-tests--declared-late value))
                         (lambda () (set-variable option value))
                         (lambda () (romacs-option-set option value))))
        (let ((said (custom-type-tests--said set)))
          (ert-info ((format "%S said %s" set said))
            (should-not (string-search "hunter2" said))
            (should (string-search "*******" said))))))))

(defun custom-type-tests--reading (option value)
  "Read a value for OPTION, being given VALUE."
  (cl-letf (((symbol-function 'read-from-minibuffer) (lambda (&rest _) value)))
    (custom-type-read (custom-variable-type option) "Set: " nil t)))

(defun custom-type-tests--declared-late (value)
  "Set an option to VALUE with `setopt' before its `defcustom' runs."
  (let ((option (make-symbol "custom-type-tests--late")))
    (setopt--set option value)
    (custom-declare-variable option 1 "." :type 'integer :group 'lisp)))

(defvaralias 'custom-type-tests--password-alias 'sql-password)

(defcustom custom-type-tests--nested nil "An option with a password two choices down."
  :type '(choice (const nil) (radio :tag "Password" (integer :tag "Pin") (string :tag "Password" :secret ?*)))
  :group 'lisp)

(defun custom-type-tests--set-password (command option new)
  "Give OPTION the password NEW as COMMAND asks for it.
Return what each prompt offered."
  (let ((reads 0) (offers nil) (executing-kbd-macro t))
    (cl-letf (((symbol-function 'romacs--recursive-edit-1)
               (lambda ()
                 (push (list (buffer-string) minibuffer-default) offers)
                 (insert (cond ((= (cl-incf reads) 1) (symbol-name option))
                               (minibuffer-completion-table "Password")
                               (t new))))))
      (call-interactively command t))
    offers))

(ert-deftest custom-type-reads-the-shipped-passwords-unseen ()
  (dolist (library '(sql org-mobile canlock url-gw server)) (require library))
  (dolist (option '(sql-password org-mobile-encryption-password canlock-password canlock-password-for-verify
                                 url-gateway-telnet-password server-auth-key
                                 custom-type-tests--password-alias custom-type-tests--nested))
    (dolist (command '(customize-set-variable customize-set-value customize-save-variable set-variable))
      (ert-info ((format "%s of %s" command option))
        (let ((plist (copy-sequence (symbol-plist option))))
          (cl-progv (list option) '("old-hunter")
            (unwind-protect
                (let ((custom-type-history nil) (minibuffer-history nil) (command-history nil)
                      (set-variable-value-history nil) (print-secrets t))
                  (should-not (string-search "old-hunter" (prin1-to-string (custom-type-tests--set-password command option "new-hunter"))))
                  (should (equal-including-properties (symbol-value option) "new-hunter"))
                  (should-not (string-search "new-hunter" (prin1-to-string (list custom-type-history minibuffer-history command-history
                                                                                 set-variable-value-history)))))
              (setplist option plist))))))))

(provide 'custom-type-tests)
;;; custom-type-tests.el ends here
