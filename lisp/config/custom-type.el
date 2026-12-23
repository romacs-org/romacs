;;; custom-type.el --- Match and read values of a `defcustom' :type  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; A `:type' is a schema.  `custom-type-match-p' says whether a value
;; fits one, `custom-type-mismatch' says why it does not, and
;; `custom-type-read' reads one in the minibuffer.  Nothing here makes a
;; buffer or keeps state.
;;
;; `widget-convert' resolves a type as written into its full form.  What
;; a type does is in its properties, inherited by name (widget.el):
;;
;;   :convert-widget  FUNCTION of the type, which returns it with its
;;                    members resolved.  Each type inherited from runs its own.
;;   :match           FUNCTION of the type and a value: does it fit?
;;   :match-inline    FUNCTION of the type and a list.  A type with :inline
;;                    takes elements off the front of the list around it
;;                    and returns (TAKEN . REST), or nil when it cannot.
;;   :prompt-value    FUNCTION of the type, a prompt, the current value and
;;                    whether there is none: read a value.
;;   :secret          Non-nil for a string that is a password: it is read
;;                    unseen, and the current one is not offered.
;;   :noun            What a value is called when one does not fit.
;;   :mismatch        FUNCTION of the type and a value that does not fit: why.
;;
;; These are GNU's names, less :noun and :mismatch, so a package's own
;; `:match' or `define-widget' works.  Types resolve anew on each use:
;; some `:convert-widget' functions read variables, and a recursive type
;; (`lazy') has no finite full form.

;;; Code:

(require 'widget)
(eval-when-compile (require 'cl-lib))

;;; Resolving a type.

(defun custom-type--plist (spec)
  "SPEC, keywords and then members, as a fresh property list.
The members are under :args, unless SPEC gives an :args of its own."
  (let ((spec (copy-sequence spec)) (plist nil))
    (while (and (keywordp (car spec)) (cdr spec) (not (eq (car spec) :args)))
      (push (pop spec) plist)
      (push (pop spec) plist))
    (nconc (nreverse plist)
           (if (or (null spec) (and (eq (car spec) :args) (cdr spec))) spec (list :args spec)))))

(defun custom-type--convert (widget)
  "WIDGET after the :convert-widget of each type it inherits from."
  (let ((type widget))
    (while type
      (when-let* ((convert (plist-get (cdr type) :convert-widget)))
        (setq widget (funcall convert widget)))
      (setq type (get (car type) 'widget-type)))
    widget))

;;;###autoload
(defun widget-convert (type &rest args)
  "Resolve TYPE, as a `defcustom' :type gives it, into its full form.
The result is fresh: (NAME PROPERTY VALUE...), the members resolved too
and under :args.  ARGS are more properties, and then members that
replace TYPE's."
  (let* ((widget (if (symbolp type) (list type)
                   (cons (car type) (custom-type--plist (cdr type)))))
         (given (custom-type--plist args))
         (members (plist-member given :args)))
    (when members (widget-put widget :args (cadr members)))
    (setq widget (custom-type--convert widget))
    (cl-loop for (property value) on given by #'cddr
             unless (eq property :args) do (widget-put widget property value))
    widget))

;;;###autoload
(defun widgetp (widget)
  "Whether WIDGET is a type: a name `define-widget' defined, or a list led by one."
  (let ((name (if (consp widget) (car widget) widget)))
    (and (symbolp name) (get name 'widget-type) t)))

(defun widget-types-convert-widget (widget)
  "WIDGET with its members resolved, as a :convert-widget."
  (widget-put widget :args (mapcar #'widget-convert (widget-get widget :args)))
  widget)

(defun widget-value-convert-widget (widget)
  "WIDGET with its one member, if any, as its :value, as a :convert-widget."
  (when-let* ((args (widget-get widget :args)))
    (widget-put widget :value (car args))
    (widget-put widget :args nil))
  widget)

(defun custom-type--with-options (widget option rest)
  "WIDGET, a list of REST after the entries its :options name.
OPTION makes a member type of one of them; REST is the type of the others."
  (let ((options (widget-get widget :options))
        (others `(editable-list :inline t ,rest)))
    (widget-put widget :args
                (if options
                    (list `(checklist :inline t :greedy t ,@(mapcar option options)) others)
                  (list others)))
    widget))

(defun custom-type--option-types (option value-type)
  "The (KEY-TYPE VALUE-TYPE) of OPTION, one of an alist or plist type's :options.
OPTION is a key, or (KEY-OR-KEY-TYPE TYPE); VALUE-TYPE is for one with no type."
  (pcase option
    (`(,(and key (pred listp)) . ,more) (list key (car more)))
    (`(,key . ,more) (list `(const ,key) (car more)))
    (_ (list `(const ,option) value-type))))

(defun custom-type--convert-alist (widget)
  "WIDGET, an alist type, with a cons type for its members."
  (let ((value-type (widget-get widget :value-type)))
    (custom-type--with-options
     widget
     (lambda (option) `(cons ,@(custom-type--option-types option value-type)))
     `(cons ,(widget-get widget :key-type) ,value-type))))

(defun custom-type--convert-plist (widget)
  "WIDGET, a plist type, with a type for its key and value pairs."
  (let ((value-type (widget-get widget :value-type)))
    (custom-type--with-options
     widget
     (lambda (option) `(group :inline t ,@(custom-type--option-types option value-type)))
     `(group :inline t ,(widget-get widget :key-type) ,value-type))))

(defun custom-type--convert-hook (widget)
  "WIDGET, a hook type, as a list of functions, its :options first."
  (let ((options (widget-get widget :options)))
    (widget-put widget :args
                `(,@(and options
                         `((checklist :inline t
                                      ,@(mapcar (lambda (option) `(function-item ,option)) options))))
                  (editable-list :inline t function)))
    widget))

;;; Matching a value.

(defun custom-type--fits-p (widget value)
  "Whether VALUE fits WIDGET, a resolved type.
A `:match' that signals, as one may on a value it did not expect, says no."
  (when-let* ((match (widget-get widget :match)))
    (condition-case nil
        (and (funcall match widget value) t)
      (error nil))))

(defun widget-inline-p (widget &optional bubble)
  "Whether WIDGET takes elements of the list around it, not one element.
With BUBBLE, also whether one of its members does so in its place."
  (or (widget-get widget :inline)
      (and bubble
           (widget-get widget :inline-bubbles-p)
           (widget-apply widget :inline-bubbles-p))))

(defun widget-match-inline (widget vals)
  "Match WIDGET against the front of the list VALS.
Return (TAKEN . REST), the elements that fit and the ones after them, or
nil.  Past the end of VALS an element is nil, as `nth' has it."
  (cond ((widget-inline-p widget t) (widget-apply widget :match-inline vals))
        ((custom-type--fits-p widget (car vals)) (cons (list (car vals)) (cdr vals)))))

(defun custom-type--match-one-inline (widget vals)
  "Match WIDGET, of a type with no inline form of its own, against VALS's first."
  (and vals
       (custom-type--fits-p widget (car vals))
       (cons (list (car vals)) (cdr vals))))

(defun custom-type--match-item (widget value)
  "Whether VALUE is the constant WIDGET holds."
  (equal (widget-get widget :value) value))

(defun custom-type--match-item-inline (widget vals)
  "Match WIDGET, a constant list, against the front of VALS."
  (let* ((value (widget-get widget :value)) (length (proper-list-p value)))
    (and length
         (equal value (take length vals))
         (cons (take length vals) (nthcdr length vals)))))

(defun custom-type--match-alternatives (widget value)
  "Whether one of WIDGET's :match-alternatives takes VALUE.
Each is a predicate, or a quoted value to be `eq' to."
  (cl-some (lambda (alternative)
             (if (functionp alternative) (funcall alternative value)
               (and (eq (car-safe alternative) 'quote) (eq value (cadr alternative)))))
           (widget-get widget :match-alternatives)))

(defun custom-type--match-choice (widget value)
  "Whether VALUE fits one of WIDGET's members."
  (cl-some (lambda (type) (custom-type--fits-p type value)) (widget-get widget :args)))

(defun custom-type--match-choice-inline (widget vals)
  "Match the first of WIDGET's members that can be against the front of VALS."
  (cl-some (lambda (type) (widget-match-inline type vals)) (widget-get widget :args)))

(defun custom-type--choice-inline-p (widget)
  "Whether one of WIDGET's members is inline, which makes WIDGET so."
  (cl-some (lambda (type) (widget-get type :inline)) (widget-get widget :args)))

(defun custom-type--whole-p (widget value)
  "Whether WIDGET's :match-inline takes all of VALUE, a proper list."
  (and (proper-list-p value)
       (when-let* ((match (widget-apply widget :match-inline value)))
         (null (cdr match)))))

(defun widget-group-match (widget value)
  "Whether VALUE is a list whose elements fit WIDGET's members in order."
  (custom-type--whole-p widget value))

(defun widget-group-match-inline (widget vals)
  "Match WIDGET's members in order against the front of VALS."
  (let ((taken nil))
    (when (cl-every (lambda (type)
                      (when-let* ((match (widget-match-inline type vals)))
                        (push (car match) taken)
                        (setq vals (cdr match))
                        t))
                    (widget-get widget :args))
      (cons (apply #'append (nreverse taken)) vals))))

(defun widget-editable-list-match (widget value)
  "Whether VALUE is a list whose elements each fit WIDGET's one member."
  (custom-type--whole-p widget value))

(defun widget-editable-list-match-inline (widget vals)
  "Match WIDGET's one member against VALS as many times as it can be."
  (let ((type (car (widget-get widget :args))) (taken nil) match)
    (while (and vals
                (setq match (widget-match-inline type vals))
                (car match))
      (push (car match) taken)
      (setq vals (cdr match)))
    (cons (apply #'append (nreverse taken)) vals)))

(defun custom-type--match-set (widget value)
  "Whether VALUE is a list whose elements fit WIDGET's members, each once at most."
  (custom-type--whole-p widget value))

(defun custom-type--match-set-inline (widget vals)
  "Match WIDGET's members in any order, each once at most, against VALS.
Stop at the first element that fits none, or with :greedy leave it and go on."
  (let ((types (widget-get widget :args)) (greedy (widget-get widget :greedy))
        (taken nil) (left nil) (stop nil))
    (while (and vals (not stop))
      (let* ((match nil)
             (type (cl-find-if (lambda (type) (setq match (widget-match-inline type vals))) types)))
        (cond (type (push (car match) taken)
                    (setq vals (cdr match) types (remq type types)))
              (greedy (push (pop vals) left))
              (t (setq stop t)))))
    (cons (apply #'append (nreverse taken)) (nconc (nreverse left) vals))))

(defun custom-type--single-as-list (widget value)
  "VALUE as the list WIDGET, a `single-or-list', describes."
  (if (listp value) value
    (cons value (make-list (1- (length (widget-get widget :args))) nil))))

(defun custom-type--lazy-type (widget)
  "The type WIDGET, a `lazy' one, stands for, inline if WIDGET is."
  (let ((type (widget-convert (widget-get widget :type))))
    (when (widget-get widget :inline) (widget-put type :inline t))
    type))

(defun custom-type--color-p (_widget value)
  "Whether VALUE names a color, by name or as #RGB hex digits."
  (and (stringp value)
       (or (color-defined-p value)
           (string-match-p "\\`#\\(?:[[:xdigit:]]\\{3\\}\\)\\{1,4\\}\\'" value)
           (string-match-p "\\`unspecified-[fb]g\\'" value))))

;;;###autoload
(defun custom-type-match-p (type value)
  "Whether VALUE fits TYPE, a `defcustom' :type.  Any value fits a nil TYPE."
  (or (null type) (custom-type--fits-p (widget-convert type) value)))

;;; Why a value does not match.

(defun custom-type--print (value)
  "VALUE printed, cut short if it is large, text marked as a secret in stars."
  (let ((print-length 6) (print-level 3) (print-circle t) (print-secrets 'star))
    (truncate-string-to-width (prin1-to-string value) 80 nil nil t)))

(defun custom-type--label (widget)
  "What to call WIDGET among other types: its tag, constant or type name."
  (or (widget-get widget :menu-tag)
      (plist-get (cdr widget) :tag)
      (and (widget-get widget :constant) (custom-type--print (widget-get widget :value)))
      (widget-get widget :tag)
      (symbol-name (widget-type widget))))

(defun custom-type--choice-mismatch (widget value)
  "Say what VALUE could have been, WIDGET being a choice."
  (format "%s is none of: %s" (custom-type--print value)
          (mapconcat #'custom-type--label (widget-get widget :args) ", ")))

(defun custom-type--list-mismatch (widget value)
  "Say which element of VALUE does not fit WIDGET, a type of list."
  (if (not (proper-list-p value))
      (format "%s is not a list" (custom-type--print value))
    (let ((rest value) (types (widget-get widget :args)) (reason nil) (last nil))
      (while (and types (not reason))
        (let* ((type (pop types)) (match (widget-match-inline type rest)))
          (cond (match (setq last (cons type rest) rest (cdr match)))
                ((null rest) (setq reason (format "%s is too short" (custom-type--print value))))
                (t (setq reason (custom-type--reason type (car rest)))))))
      (cond (reason)
            ((and rest (widget-inline-p (car last) t)) (custom-type--reason (car last) (cdr last)))
            (t (format "%s is too long" (custom-type--print value)))))))

(defun custom-type--repeat-mismatch (widget value)
  "Say which element of VALUE does not fit WIDGET's one member."
  (if (not (proper-list-p value))
      (format "%s is not a list" (custom-type--print value))
    (let ((type (car (widget-get widget :args)))
          (rest (cdr (widget-editable-list-match-inline widget value))))
      (custom-type--reason type (if (widget-inline-p type t) rest (car rest))))))

(defun custom-type--set-mismatch (widget value)
  "Say which element of VALUE is not one of WIDGET's members, or is there twice."
  (if (not (proper-list-p value))
      (format "%s is not a list" (custom-type--print value))
    (custom-type--choice-mismatch
     widget (cadr (custom-type--match-set-inline widget value)))))

(defun custom-type--reason (widget value)
  "Why VALUE does not fit WIDGET, a resolved type."
  (cond ((not (widgetp widget)) (format "no option type is named %s" (widget-type widget)))
        ((widget-get widget :mismatch) (widget-apply widget :mismatch value))
        ((widget-get widget :type-error)
         (format "%s: %s" (custom-type--print value) (widget-get widget :type-error)))
        (t (format "%s is not %s" (custom-type--print value)
                   (or (widget-get widget :noun)
                       (format "of type %s" (widget-type widget)))))))

;;;###autoload
(defun custom-type-mismatch (type value)
  "Why VALUE does not fit TYPE, a `defcustom' :type, or nil if it does."
  (unless (custom-type-match-p type value)
    (custom-type--reason (widget-convert type) value)))

;;; Reading a value.

(defvar custom-type-history nil
  "Values read by `custom-type-read' for types with no history of their own.")

(defun custom-type--prompt (prompt &optional default)
  "PROMPT, which may end in a colon, offering DEFAULT."
  (format-prompt "%s" default (string-trim-right prompt "[: ]+")))

(defun custom-type--read-sexp (widget prompt value unbound)
  "Read Lisp for WIDGET with PROMPT, unevaluated.
Start from VALUE unless UNBOUND."
  (read-from-minibuffer (custom-type--prompt prompt)
                        (unless unbound (prin1-to-string value))
                        read-expression-map t (widget-get widget :prompt-history)))

(defun custom-type--read-string (widget prompt value unbound)
  "Read a string for WIDGET with PROMPT, starting from VALUE unless UNBOUND.
Complete it from the type's :completions if it has some.  Read a :secret
one as a password, with no VALUE and no history."
  (let ((prompt (custom-type--prompt prompt))
        (initial (and (not unbound) (stringp value) value))
        (history (widget-get widget :prompt-history)))
    (cond ((widget-get widget :secret) (read-passwd prompt))
          ((widget-get widget :completions)
           (completing-read prompt (widget-get widget :completions) nil nil initial history))
          (t (read-string prompt initial history)))))

(defun custom-type--read-name (widget prompt predicate default)
  "Read the name of a symbol PREDICATE accepts for WIDGET with PROMPT.
With no input return DEFAULT, or signal a `user-error' if that is nil."
  (let ((name (completing-read (custom-type--prompt prompt default) obarray predicate
                               nil nil (widget-get widget :prompt-history) default)))
    (when (and (string-empty-p name) (null default)) (user-error "Nothing entered"))
    name))

(defun custom-type--read-symbol (widget prompt value unbound)
  "Read a symbol for WIDGET with PROMPT, VALUE by default unless UNBOUND.
Complete among those the type's :prompt-match accepts."
  (intern (custom-type--read-name widget prompt (widget-get widget :prompt-match)
                                  (and (not unbound) (symbolp value) (symbol-name value)))))

(defun custom-type--read-function (widget prompt value unbound)
  "Read a function's name or a lambda for WIDGET with PROMPT.
VALUE is the default, unless it is nil or UNBOUND."
  (car (read-from-string
        (custom-type--read-name widget prompt #'fboundp
                                (and value (not unbound) (prin1-to-string value))))))

(defun custom-type--read-file (widget prompt value _unbound)
  "Read a file name for WIDGET with PROMPT, VALUE by default."
  (let ((default (and (stringp value) value)))
    (abbreviate-file-name
     (read-file-name (custom-type--prompt prompt default)
                     (and default (file-name-directory default)) default
                     (widget-get widget :must-match)))))

(defun custom-type--read-directory (widget prompt value _unbound)
  "Read a directory name for WIDGET with PROMPT, VALUE by default."
  (let ((default (and (stringp value) value)))
    (abbreviate-file-name
     (read-directory-name (custom-type--prompt prompt default) default default
                          (widget-get widget :must-match)))))

(defun custom-type--read-boolean (_widget prompt _value _unbound)
  "Ask with PROMPT whether the value is t."
  (y-or-n-p (concat (string-trim-right prompt "[: ]+") " true? ")))

(defun custom-type--read-character (_widget prompt _value _unbound)
  "Read one character with PROMPT."
  (read-char (custom-type--prompt prompt) t))

(defun custom-type--read-key-sequence (widget prompt value unbound)
  "Read a key sequence as `key-parse' takes it, for WIDGET with PROMPT.
Start from VALUE unless UNBOUND."
  (key-parse (custom-type--read-string
              widget prompt (and (arrayp value) (key-description value)) unbound)))

(defun custom-type--read-constant (widget _prompt _value _unbound)
  "The value WIDGET holds: there is nothing to ask."
  (widget-get widget :value))

(defun custom-type--read-lazy (widget prompt value unbound)
  "Read a value of the type WIDGET stands for, with PROMPT, VALUE and UNBOUND."
  (widget-apply (custom-type--lazy-type widget) :prompt-value prompt value unbound))

(defun custom-type--choices (types)
  "An alist of TYPES by label, one with a label taken as \"LABEL<2>\" and so on."
  (let ((choices nil))
    (dolist (type types (nreverse choices))
      (let* ((label (custom-type--label type)) (name label) (n 1))
        (while (assoc-string name choices t)
          (setq name (format "%s<%d>" label (cl-incf n))))
        (push (cons name type) choices)))))

(defun custom-type--read-choice (widget prompt value unbound)
  "Read which of WIDGET's members to use with PROMPT, and then its value.
The one VALUE fits, unless UNBOUND, is the default."
  (let* ((types (custom-type--choices (widget-get widget :args)))
         (current (and (not unbound)
                       (cl-find-if (lambda (type) (custom-type--fits-p (cdr type) value)) types)))
         (completion-ignore-case t)
         (chosen (if (cdr types)
                     (assoc (completing-read (custom-type--prompt prompt (car current))
                                             types nil t nil nil (car current))
                            types)
                   (car types))))
    (unless chosen (user-error "Nothing chosen"))
    (widget-apply (cdr chosen) :prompt-value prompt value (not (eq chosen current)))))

(defun custom-type--secret-p (widget)
  "Whether WIDGET, a resolved type, is :secret or a choice that may lead to one."
  (or (widget-get widget :secret)
      (and (eq (widget-get widget :prompt-value) #'custom-type--read-choice)
           (cl-some #'custom-type--secret-p (widget-get widget :args)))))

;;;###autoload
(defun custom-type-secret-p (type)
  "Whether a value of TYPE, a `defcustom' :type, may be a password.
It is one of a :secret type, or of a choice with such a member at any depth."
  (custom-type--secret-p (widget-convert type)))

;;;###autoload
(defun custom-type-read (type prompt &optional value unbound)
  "Read a value of TYPE, a `defcustom' :type, in the minibuffer with PROMPT.
VALUE is the current one, unless UNBOUND.  Signal a `user-error' that
says why if what is read does not fit TYPE."
  (let* ((widget (widget-convert (or type 'sexp)))
         (answer (widget-apply widget :prompt-value prompt value unbound)))
    (unless (custom-type--fits-p widget answer)
      (user-error "%s" (custom-type--reason widget answer)))
    answer))

;;; The standard types.

(define-widget 'default nil
  "The type every other inherits from.  It matches nothing itself."
  :match-inline #'custom-type--match-one-inline
  :prompt-history 'custom-type-history
  :prompt-value #'custom-type--read-sexp)

(define-widget 'item 'default
  "A constant."
  :convert-widget #'widget-value-convert-widget
  :constant t
  :match #'custom-type--match-item
  :match-inline #'custom-type--match-item-inline
  :mismatch (lambda (widget value)
              (format "%s is not %s" (custom-type--print value)
                      (custom-type--print (widget-get widget :value))))
  :prompt-value #'custom-type--read-constant)

(define-widget 'const 'item "A constant.")
(define-widget 'choice-item 'item "A constant.")
(define-widget 'function-item 'const "A constant that names a function.")
(define-widget 'variable-item 'const "A constant that names a variable.")

(define-widget 'sexp 'default
  "Any Lisp value."
  :convert-widget #'widget-value-convert-widget
  :tag "Lisp expression"
  :match #'always)

(define-widget 'other 'sexp
  "Any Lisp value, as the last member of a `choice'.
Its member is the value that choosing it gives."
  :tag "Other"
  :value 'other
  :prompt-value #'custom-type--read-constant)

(define-widget 'restricted-sexp 'sexp
  "A Lisp value that one of the type's :match-alternatives takes."
  :match #'custom-type--match-alternatives)

(define-widget 'integer 'restricted-sexp
  "An integer."
  :tag "Integer" :noun "an integer" :match-alternatives '(integerp))

(define-widget 'natnum 'restricted-sexp
  "An integer that is not negative."
  :tag "Integer (positive or zero)" :noun "a nonnegative integer" :match-alternatives '(natnump))

(define-widget 'number 'restricted-sexp
  "A number, integer or floating point."
  :tag "Number" :noun "a number" :match-alternatives '(numberp))

(define-widget 'float 'restricted-sexp
  "A floating point number."
  :tag "Floating point number" :noun "a floating point number" :match-alternatives '(floatp))

(define-widget 'function 'restricted-sexp
  "A function."
  :tag "Function" :noun "a function" :match-alternatives '(functionp)
  :prompt-value #'custom-type--read-function)

(define-widget 'key-sequence 'restricted-sexp
  "A key sequence as a string or vector.  Use `key' instead."
  :tag "Key sequence" :noun "a key sequence" :match-alternatives '(stringp vectorp)
  :prompt-value #'custom-type--read-key-sequence)

(define-widget 'toggle 'item
  "Any value, taken as true or false."
  :constant nil
  :match #'always
  :prompt-value #'custom-type--read-boolean)

(define-widget 'boolean 'toggle
  "A value that is t or nil."
  :tag "Boolean" :noun "t or nil" :mismatch nil
  :match (lambda (_widget value) (booleanp value)))

(define-widget 'editable-field 'default
  "A string."
  :convert-widget #'widget-value-convert-widget
  :noun "a string"
  :match (lambda (_widget value) (stringp value))
  :prompt-value #'custom-type--read-string)

(define-widget 'text 'editable-field "A string of several lines." :tag "Text")
(define-widget 'string 'editable-field "A string." :tag "String")

(define-widget 'regexp 'string
  "A regular expression."
  :tag "Regexp" :noun "a valid regexp"
  :match (lambda (_widget value) (and (stringp value)
                                         (progn (string-match-p value "") t))))

(define-widget 'file 'string
  "A file name, of a file that exists if :must-match is non-nil."
  :tag "File"
  :match (lambda (widget value)
           (and (stringp value)
                (or (not (widget-get widget :must-match)) (file-exists-p value))))
  :mismatch (lambda (_widget value)
              (format "%s is not %s" (custom-type--print value)
                      (if (stringp value) "a file that exists" "a file name")))
  :prompt-value #'custom-type--read-file)

(define-widget 'directory 'file
  "A directory name."
  :tag "Directory"
  :prompt-value #'custom-type--read-directory)

(define-widget 'key 'editable-field
  "A key sequence that satisfies `key-valid-p'."
  :tag "Key" :noun "a valid key"
  :match (lambda (_widget value) (key-valid-p value)))

(define-widget 'color 'editable-field
  "A color's name, or its RGB value in hex digits after a #."
  :tag "Color" :noun "a color"
  :match #'custom-type--color-p
  :completions (lambda (string predicate action)
                 (complete-with-action action (defined-colors) string predicate)))

(define-widget 'character 'editable-field
  "A character."
  :tag "Character" :noun "a character"
  :match (lambda (_widget value) (characterp value))
  :prompt-value #'custom-type--read-character)

(define-widget 'symbol 'editable-field
  "A symbol."
  :tag "Symbol" :noun "a symbol"
  :match (lambda (_widget value) (symbolp value))
  :prompt-value #'custom-type--read-symbol)

(define-widget 'variable 'symbol
  "A symbol, for one that names a variable."
  :tag "Variable" :prompt-match #'boundp)

(define-widget 'coding-system 'symbol
  "A symbol, for one that names a coding system."
  :tag "Coding system" :prompt-match #'coding-system-p)

(define-widget 'face 'symbol
  "A face."
  :tag "Face" :noun "a face" :prompt-match #'facep
  :match (lambda (_widget value) (facep value)))

;; In no-X builds, fringe.el isn't preloaded.
(autoload 'fringe-bitmap-p "fringe")

(define-widget 'fringe-bitmap 'symbol
  "A fringe bitmap."
  :tag "Fringe bitmap" :noun "a fringe bitmap" :prompt-match #'fringe-bitmap-p
  :match (lambda (_widget value)
           (or (not (boundp 'fringe-bitmaps)) (fringe-bitmap-p value))))

(define-widget 'menu-choice 'default
  "A value of one of several types."
  :convert-widget #'widget-types-convert-widget
  :tag "Choice"
  :match #'custom-type--match-choice
  :match-inline #'custom-type--match-choice-inline
  :mismatch #'custom-type--choice-mismatch
  :prompt-value #'custom-type--read-choice)

(define-widget 'choice 'menu-choice
  "A value of one of several types.
It is inline where the member that fits is."
  :inline-bubbles-p #'custom-type--choice-inline-p)

(define-widget 'radio-button-choice 'menu-choice "A value of one of several types.")
(define-widget 'radio 'radio-button-choice "A value of one of several types.")

(define-widget 'group 'default
  "A list with an element for each member type, in order."
  :convert-widget #'widget-types-convert-widget
  :match #'widget-group-match
  :match-inline #'widget-group-match-inline
  :mismatch #'custom-type--list-mismatch)

(define-widget 'list 'group
  "A list with an element for each member type, in order."
  :tag "List")

(define-widget 'vector 'group
  "A vector with an element for each member type, in order."
  :tag "Vector"
  :match (lambda (widget value)
           (and (vectorp value) (widget-group-match widget (append value nil))))
  :mismatch (lambda (widget value)
              (if (vectorp value)
                  (custom-type--list-mismatch widget (append value nil))
                (format "%s is not a vector" (custom-type--print value)))))

(define-widget 'cons 'group
  "A cons cell, with a member type for its car and one for its cdr."
  :tag "Cons-cell"
  :match (lambda (widget value)
           (and (consp value) (widget-group-match widget (list (car value) (cdr value)))))
  :mismatch (lambda (widget value)
              (if (consp value)
                  (custom-type--list-mismatch widget (list (car value) (cdr value)))
                (format "%s is not a cons cell" (custom-type--print value)))))

(define-widget 'single-or-list 'group
  "A list with an element for each member type, or the first alone."
  :match (lambda (widget value)
           (widget-group-match widget (custom-type--single-as-list widget value)))
  :mismatch (lambda (widget value)
              (custom-type--list-mismatch widget (custom-type--single-as-list widget value))))

(define-widget 'editable-list 'default
  "A list of any length whose elements are all of the one member type."
  :convert-widget #'widget-types-convert-widget
  :match #'widget-editable-list-match
  :match-inline #'widget-editable-list-match-inline
  :mismatch #'custom-type--repeat-mismatch)

(define-widget 'repeat 'editable-list
  "A list of any length whose elements are all of the one member type."
  :tag "Repeat")

(define-widget 'checklist 'default
  "A list of values of the member types, in any order, each once at most."
  :convert-widget #'widget-types-convert-widget
  :match #'custom-type--match-set
  :match-inline #'custom-type--match-set-inline
  :mismatch #'custom-type--set-mismatch)

(define-widget 'option 'checklist "A member that may be missing." :inline t)

(define-widget 'set 'checklist
  "A list of values of the member types, in any order, each once at most."
  :tag "Set")

(define-widget 'plist 'list
  "A property list.
Its keys are of :key-type and their values of :value-type, but for the
keys that :options names, which may have a type each."
  :tag "Plist"
  :key-type '(symbol :tag "Key")
  :value-type '(sexp :tag "Value")
  :convert-widget #'custom-type--convert-plist)

(define-widget 'alist 'list
  "An association list.
Its keys are of :key-type and their values of :value-type, but for the
keys that :options names, which may have a type each."
  :tag "Alist"
  :key-type '(sexp :tag "Key")
  :value-type '(sexp :tag "Value")
  :convert-widget #'custom-type--convert-alist)

(define-widget 'hook 'list
  "A hook: a function, or a list of them, those :options names first."
  :tag "Hook"
  :convert-widget #'custom-type--convert-hook
  :match (lambda (widget value)
           (or (symbolp value) (widget-group-match widget value))))

(define-widget 'lazy 'default
  "A value of the type that is its :type.
That type is resolved when a value is matched, so a type defined from
this one may name itself in its :type."
  :convert-widget #'widget-value-convert-widget
  :match (lambda (widget value)
           (custom-type--fits-p (custom-type--lazy-type widget) value))
  :match-inline (lambda (widget vals)
                  (widget-match-inline (custom-type--lazy-type widget) vals))
  :mismatch (lambda (widget value)
              (custom-type--reason (custom-type--lazy-type widget) value))
  :prompt-value #'custom-type--read-lazy)

(define-widget 'buffer-predicate 'lazy
  "A condition for `buffer-match-p'."
  :tag "Buffer predicate"
  :type '(choice (const :tag "All buffers" t)
                 (const :tag "No buffers" nil)
                 (regexp :tag "Buffer name regexp")
                 (function :tag "Predicate function")
                 (cons :tag "Derived mode"
                       (const derived-mode)
                       (choice
                        (symbol :tag "Single mode" derived-mode)
                        (repeat :tag "List of modes" (symbol derived-mode))))
                 (cons :tag "Major mode" (const major-mode) (symbol major-mode))
                 (cons :tag "Category" (const category) (symbol category))
                 (cons :tag "This command" (const this-command) (symbol this-command))
                 (cons :tag "Not"
                       (const not)
                       (list (buffer-predicate :tag "not-condition")))
                 (cons :tag "Or"
                       (const or)
                       (repeat :tag "List of or-conditions" buffer-predicate))
                 (cons :tag "And"
                       (const and)
                       (repeat :tag "List of and-conditions" buffer-predicate))))

(provide 'custom-type)
;;; custom-type.el ends here
