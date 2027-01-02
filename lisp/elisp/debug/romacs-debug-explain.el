;;; romacs-debug-explain.el --- Explain errors from the signaling image -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Read the signaling image without loading the library under inspection.
;; Keep only the explanation after the stack and buffers unwind.

;;; Code:

(require 'romacs-absent)
(require 'romacs-call)

(defun romacs-debug-explain--name (symbol)
  "Return a short single-line name for SYMBOL, if available."
  (when (and symbol (symbolp symbol))
    (let ((name (symbol-name symbol)))
      (and (< 0 (length name) 97) (not (string-match-p "[[:cntrl:]]" name)) name))))

(defun romacs-debug-explain--member-p (symbol value)
  "Check SYMBOL against the first 32 entries of VALUE."
  (let ((left 32))
    (while (and (consp value) (> left 0) (not (eq symbol (car value))))
      (setq value (cdr value) left (1- left)))
    (and (> left 0) (consp value) (eq symbol (car value)))))

(defun romacs-debug-explain--hook-typo (name)
  "Suggest a uniquely defined adjacent transposition of hook callback NAME.
Only probe existing symbols. Never scan or populate the obarray."
  (when (<= 4 (length name) 48)
    (let ((i 1) match)
      (while (and (< i (length name)) (not (eq match t)))
        (let* ((a (aref name (1- i))) (b (aref name i))
               (other (and (/= a b)
                           (intern-soft (concat (substring name 0 (1- i))
                                                (string b a) (substring name (1+ i))))))
               (definition (and other (symbol-function other))))
          (when (or (closurep definition) (subrp definition))
            (setq match (if match t other))))
        (setq i (1+ i)))
      (and match (not (eq match t)) (symbol-name match)))))

(defun romacs-debug-explain--hook (symbol callee arguments)
  "Find a hook passed to CALLEE that actually lists missing SYMBOL."
  (when (memq callee '(run-hooks run-hook-with-args run-hook-with-args-until-success
                       run-hook-with-args-until-failure run-hook-wrapped))
    (let ((left (if (eq callee 'run-hooks) 8 1)) found)
      (while (and (not found) (> left 0) (consp arguments))
        (let* ((hook (pop arguments))
               (name (romacs-debug-explain--name hook))
               (value (and name (boundp hook) (symbol-value hook))))
          (when (or (eq value symbol) (romacs-debug-explain--member-p symbol value)
                    (and (romacs-debug-explain--member-p t value)
                         (default-boundp hook)
                         (romacs-debug-explain--member-p symbol (default-value hook))))
            (setq found name)))
        (setq left (1- left)))
      found)))

(defun romacs-debug-explain--function (symbol callee arguments)
  "Explain missing SYMBOL from CALLEE, ARGUMENTS and the current image."
  (when-let* ((name (romacs-debug-explain--name symbol))
              ((not (fboundp symbol))))
    (let* ((hook (romacs-debug-explain--hook symbol callee arguments))
           (variable (boundp symbol))
           (hint (romacs-call-hint symbol))
           (advice (and hint (< 0 (length hint) 401) (concat "Owner hint (unverified): " (substring-no-properties hint)))))
      (cond
       (hook
        (list :cause (format "Hook %s lists %s, which has no function definition." hook name)
              :next (or advice
                        (when-let* ((candidate (romacs-debug-explain--hook-typo name)))
                          (format "Did you mean %s? Check the callback registered by add-hook." candidate))
                        (format "Check the spelling of %s in add-hook and whether its library is loaded." name))
              :guide (symbol-name callee)))
       ((and (eq symbol (car arguments))
             (memq callee '(mapcar mapc mapcan mapconcat maphash apply funcall)))
        (list :cause (format "%s received %s as its callback, but that symbol has no function definition."
                             callee name)
              :next (or advice
                        (if variable
                            (format "If the variable %s holds the callback, pass its value without quoting its name." name)
                          "Check the callback name and whether its defining library is loaded."))
              :guide (symbol-name callee)))
       ((or variable advice)
        (list :cause (format (if variable
                                 "`%s' is bound as a variable here but has no function definition."
                               "`%s' has no function definition in this image.") name)
              :next (or advice (format "Read %s without parentheses, or use funcall if it holds a function." name))))))))

(defun romacs-debug-explain--search (callee)
  "Report the restriction active during a failed search by CALLEE."
  (when (and (memq callee '(search-forward search-backward
                            re-search-forward re-search-backward))
             (buffer-narrowed-p))
    (list :cause (format "%s was narrowed to %d through %d, with point at %d (full bounds 1 to %d)."
                         (romacs-debug-explain--buffer) (point-min) (point-max) (point) (1+ (buffer-size)))
          :next "Check direction and limit. To restart within the restriction, use (goto-char (point-min)) for forward searches. For the whole buffer, use (save-restriction (widen) (goto-char (point-min)) ...) for forward searches, or start at (point-max) for backward searches.")))

(defun romacs-debug-explain--variable (symbol)
  "Explain the binding of SYMBOL in the current buffer."
  (when-let* ((name (romacs-debug-explain--name symbol))
              ((not (boundp symbol))))
    (let ((local (local-variable-p symbol))
          (default (default-boundp symbol))
          (function (fboundp symbol)))
      (list :cause (concat (if local
                               (format "`%s' has a void buffer-local binding. Its default is %s."
                                       name (if default "bound" "unbound"))
                             (format "`%s' is unbound here." name))
                           (when function " Its function cell is defined."))
            :next (cond ((and local default)
                         "Check the local binding. Use default-value if you meant the default.")
                        (function (format "If you meant the function, use #'%s. Otherwise bind the variable first." name))
                        (local "Initialize the buffer-local binding before reading it.")
                        (t "Check where this variable should be bound before it is read."))))))

(defun romacs-debug-explain--signature (name args)
  "Render NAME with ARGS when all names fit on a short line."
  (let ((names (mapcar #'romacs-debug-explain--name args)))
    (cond ((and names (not (memq nil names)) (< (apply #'+ (mapcar #'length names)) 160))
           (format "(%s %s)" (or name "lambda") (mapconcat #'identity names " ")))
          (name (format "`%s'" name))
          (t "the closure"))))

(defun romacs-debug-explain--count (arity count &optional subject guide)
  "Explain COUNT outside ARITY, naming SUBJECT and optional GUIDE query."
  (when (and arity (not (eq (cdr arity) 'unevalled))
             (not (romacs-call-takes-p arity count)))
    (list :guide guide :cause (format "Got %d argument%s, expected %s%s." count (if (= count 1) "" "s")
                         (romacs-call-range arity)
                         (if subject (concat " for " subject) ""))
          :next (if (< count (car arity))
                    "Check the required parameters in the loaded definition before supplying missing arguments."
                  "Check the call for extra arguments."))))

(defun romacs-debug-explain--resolve (symbol)
  "Return (TARGET . DEFINITION) for a loaded binding of SYMBOL."
  (let* ((binding (romacs-call-binding symbol))
         (definition (cdr binding)))
    (and definition (not (autoloadp definition))
         (cons (car (last (car binding))) definition))))

(defun romacs-debug-explain--alias (name target)
  "Describe TARGET when the invoked NAME is an alias of it."
  (let ((target-name (romacs-debug-explain--name target)))
    (if (and target-name (not (equal target-name name)))
        (format ", an alias of `%s'" target-name)
      "")))

(defun romacs-debug-explain--matches-p (definition pair arity args count)
  "Check compiled PAIR against DEFINITION's ARITY and ARGS for COUNT."
  (and (closurep definition)
       (or (equal pair arity)
           (and (eq (cdr arity) 'many) (< count (car pair)) (= (car pair) (car arity))
                (eq (car (last args 2)) '&rest)
                (= (cdr pair) (- (length args) 2 (if (memq '&optional args) 1 0)))))))

(defun romacs-debug-explain--arity (target count callee)
  "Explain TARGET and COUNT, checking CALLEE against a compiled arity pair.
The pair counts non-rest parameters even for an &rest definition.  A
symbol is explained by the invoked name through its current alias chain."
  (when (natnump count)
    (let* ((pair (and (consp target) (natnump (car target)) (natnump (cdr target))
                      (<= (car target) (cdr target)) target))
           (function (if pair callee target))
           (name (if (subrp function) (subr-name function) (romacs-debug-explain--name function)))
           (resolved (if (symbolp function)
                         (and name (romacs-debug-explain--resolve function))
                       (cons nil function)))
           (definition (cdr resolved))
           (arity (and (or (closurep definition) (subrp definition))
                       (romacs-call-arity definition)))
           (args (and arity (romacs-call-parameters definition 16))))
      (cond ((and arity (or (null pair)
                            (and name (symbolp callee)
                                 (romacs-debug-explain--matches-p definition pair arity args count))))
             (romacs-debug-explain--count
              arity count (concat (if (symbolp function) "the current definition of " "")
                                  (romacs-debug-explain--signature name args)
                                  (romacs-debug-explain--alias name (car resolved)))
              name))
            (pair
             (romacs-debug-explain--count
              (if (< count (car pair)) (cons (car pair) 'many) pair) count))))))

(defun romacs-debug-explain--buffer ()
  "Describe the signaling buffer before it can be killed."
  (let ((name (buffer-name)))
    (format "%s (%s)" (if (and (<= (length name) 96)
                               (not (string-match-p "[[:cntrl:]]" name)))
                          (substring-no-properties name)
                        "The buffer")
            (or (romacs-debug-explain--name major-mode) "unknown mode"))))

(defconst romacs-debug-explain--property-edits
  '(put-text-property set-text-properties add-text-properties
    remove-text-properties remove-list-of-text-properties)
  "Region edits whose optional object may be a buffer or a string.")

(defun romacs-debug-explain--edit-p (callee)
  "Whether CALLEE edits a region given by its first two arguments."
  (or (memq callee '(delete-region delete-and-extract-region))
      (memq callee romacs-debug-explain--property-edits)))

(defun romacs-debug-explain--target (callee args)
  "Return the buffer or string operand of CALLEE from evaluated ARGS, if known."
  (pcase callee
    ((or 'delete-region 'delete-and-extract-region 'buffer-substring 'buffer-substring-no-properties)
     (current-buffer))
    ('insert-buffer-substring
     (when (or (bufferp (car args)) (stringp (car args)))
       (get-buffer (car args))))
    ((guard (memq callee romacs-debug-explain--property-edits))
     (let ((tail (nthcdr (if (eq callee 'put-text-property) 3 2) args)))
       (when (consp tail)
         (let ((object (cadr tail)))
           (cond ((null object) (current-buffer))
                 ((or (bufferp object) (stringp object)) object))))))))

(defun romacs-debug-explain--edit-range (target start end)
  "Report bounds for a buffer or string TARGET given START and END."
  (if (not (stringp target))
      (romacs-debug-explain--range target start end)
    (let ((size (length target)))
      (when (and (integerp start) (integerp end)
                 (not (and (<= 0 start size) (<= 0 end size))))
        (list :cause (format "String property range %d to %d exceeds bounds 0 to %d." start end size)
              :next "Use zero-based endpoints from 0 through (length string).")))))

(defun romacs-debug-explain--position (value)
  "Return VALUE as a position without printing marker contents."
  (if (markerp value) (marker-position value) (and (integerp value) value)))

(defun romacs-debug-explain--range (buffer start end &optional full)
  "Explain START and END outside BUFFER's accessible or FULL bounds."
  (when-let* (((buffer-live-p buffer))
              (from (romacs-debug-explain--position start))
              (to (romacs-debug-explain--position end)))
    (with-current-buffer buffer
      (let ((low (if full 1 (point-min)))
            (high (if full (1+ (buffer-size)) (point-max))))
        (unless (and (<= low from high) (<= low to high))
          (list :cause (format "%s: requested %d to %d, %s %d to %d%s."
                               (romacs-debug-explain--buffer) from to
                               (if full "full bounds" "allowed positions") low high
                               (if (and (not full) (buffer-narrowed-p))
                                   (format " (narrowed from 1 to %d)" (1+ (buffer-size))) ""))
                :next (if full "Check the requested restriction against the full buffer bounds."
                        "Check both endpoints against (point-min) and (point-max) in the named buffer.")))))))

(defun romacs-debug-explain--requested (callee args buffer)
  "Describe the region requested by CALLEE with ARGS targeting BUFFER."
  (when-let* (((romacs-debug-explain--edit-p callee))
              ((eq buffer (romacs-debug-explain--target callee args)))
              (from (romacs-debug-explain--position (car args)))
              (to (romacs-debug-explain--position (cadr args))))
    (format ", requested %d to %d" from to)))

(defun romacs-debug-explain--text (callee args)
  "Describe the requested edit in CALLEE without inferring it from point."
  (let* ((callee (or (car (romacs-debug-explain--resolve callee)) callee))
         (edit (romacs-debug-explain--edit-p callee))
         (output (memq callee '(princ prin1 print write-char terpri)))
         (stream (and output (or (if (eq callee 'terpri) (car args) (cadr args))
                                 standard-output)))
         (buffer (cond (edit (romacs-debug-explain--target callee args))
                       ((markerp stream) (marker-buffer stream))
                       (output stream)
                       ((memq callee '(nil insert insert-and-inherit insert-char self-insert-command
                                       insert-before-markers insert-before-markers-and-inherit erase-buffer))
                        (current-buffer)))))
    (when (buffer-live-p buffer)
      (list :cause
            (concat "text-read-only was signaled in "
                    (with-current-buffer buffer (romacs-debug-explain--buffer))
                    (cond (edit (romacs-debug-explain--requested callee args buffer))
                          ((not (or output (eq callee 'erase-buffer))) (format " with point at %d" (point))))
                    ".")
            :next (concat (unless (eq buffer (current-buffer))
                            "The target differs from (current-buffer). ")
                          "Inspect the read-only property and choose a writable region. "
                          "For an authorized update, bind inhibit-read-only only around that edit.")))))

(defun romacs-debug-explain--summary (definition)
  "Read a short first line stored on DEFINITION without running Lisp.
Only a string documentation slot counts; nothing is looked up elsewhere."
  (when-let* (((closurep definition))
              (doc (romacs--closure-document definition))
              ((stringp doc))
              (line (substring-no-properties doc 0 (min 121 (length doc))))
              (summary (substring line 0 (string-search "\n" line)))
              ((< 0 (length summary) 121))
              ((not (string-match-p "[[:cntrl:]]" summary))))
    summary))

(defun romacs-debug-explain--nil-arguments (params arguments)
  "Return (POSITION . PARAM) for each nil in ARGUMENTS named by PARAMS.
Positions count from 1 and stop at &rest."
  (let ((position 0) found)
    (while (and params (consp arguments) (not (eq (car params) '&rest)))
      (unless (eq (car params) '&optional)
        (setq position (1+ position))
        (when-let* (((null (pop arguments)))
                    (param (romacs-debug-explain--name (car params))))
          (push (cons position param) found)))
      (setq params (cdr params)))
    (nreverse found)))

(defun romacs-debug-explain--nil-list (nils format-string)
  "Join NILS with FORMAT-STRING given POSITION and PARAM, or nil if long."
  (let ((text (mapconcat (lambda (nil-arg) (format format-string (car nil-arg) (cdr nil-arg)))
                         nils ", ")))
    (and nils (< (length text) 160) text)))

(defun romacs-debug-explain--nil-next (name nils documented)
  "Suggest where NAME's nil function came from given its NILS.
DOCUMENTED is (TARGET . SUMMARY) when the definition has a docstring."
  (let ((positions (romacs-debug-explain--nil-list nils "argument %d (%s)")))
    (concat
     (cond (positions
            (format "Check whether %s to %s supplies the callback. Trace the function value before calling it."
                    positions name))
           (name (format "Check the function values %s looks up, such as a missing plist-get key." name))
           (t "Check which callback or function lookup returned nil."))
     (when documented
       (format " %s documents: %s" (car documented) (cdr documented))))))

(defun romacs-debug-explain--nil-call (callee arguments)
  "Explain calling nil inside CALLEE given its evaluated ARGUMENTS.
Name nil arguments by position in CALLEE's current signature, read
through its alias chain."
  (let* ((name (unless (memq callee '(apply funcall))
                 (romacs-debug-explain--name callee)))
         (resolved (and name (romacs-debug-explain--resolve callee)))
         (definition (cdr resolved))
         (nils (romacs-debug-explain--nil-arguments
                (romacs-call-parameters definition 16) arguments))
         (names (romacs-debug-explain--nil-list nils "%2$s"))
         (owner (romacs-debug-explain--name (car resolved)))
         (summary (and owner (romacs-debug-explain--summary definition))))
    (list :cause (concat "The function to call was nil."
                         (when names
                           (format " Nil arguments to %s by current signature: %s." name names)))
          :next (romacs-debug-explain--nil-next
                 name nils (and summary (cons owner summary)))
          :guide name)))

(defun romacs-debug-explain--type (callee args predicate value)
  "Match VALUE only for calls that check their operands directly."
  (when-let* ((test (romacs-debug-explain--name predicate))
              (name (romacs-debug-explain--name callee)))
    (let ((pos (and (memq callee '(substring substring-no-properties aref aset car cdr 1+ 1- + - * /))
                    (null (nthcdr 16 args)) (memq value args))))
      (list :cause (format "In %s, the %s check failed for %s%s."
                           name test (if value (format "a value of type %s" (type-of value)) "nil")
                           (if (and pos (not (memq value (cdr pos))))
                               (format " (matches argument %d)" (1+ (- (length args) (length pos)))) ""))
            :next (cond
                   ((and (eq callee 'concat) (eq predicate 'characterp))
                    "Check the elements inside each sequence passed to concat. Each must be a character.")
                   (value (format "Check which value in %s should satisfy %s." name test))
                   (t (format "Check for a literal nil in the call to %s, then trace any variable or lookup supplying nil." name)))
            :guide name))))

(defun romacs-debug-explain (err &optional callee arguments)
  "Explain ERR in its signaling buffer, given CALLEE and evaluated ARGUMENTS.
Return :cause, :next and optional :guide strings in a plist, or nil."
  (ignore-errors
    (pcase err
      (`(buffer-read-only ,buffer)
       (when (and (buffer-live-p buffer) (buffer-local-value 'buffer-read-only buffer))
         (list :cause (format "%s had buffer-read-only enabled%s."
                              (with-current-buffer buffer (romacs-debug-explain--buffer))
                              (or (romacs-debug-explain--requested callee arguments buffer) ""))
               :next (if (eq buffer (current-buffer))
                         "Verify (current-buffer) and why it is protected. For an authorized update, bind inhibit-read-only only around that edit."
                       "The explicit target differs from (current-buffer). Verify it first. For an authorized update, bind inhibit-read-only only around that edit."))))
      ('(text-read-only) (romacs-debug-explain--text callee arguments))
      (`(args-out-of-range ,buffer ,start ,end)
       (romacs-debug-explain--range buffer start end))
      (`(args-out-of-range ,start ,end)
       (if (eq callee 'narrow-to-region)
           (romacs-debug-explain--range (current-buffer) start end t)
         (romacs-debug-explain--edit-range (romacs-debug-explain--target callee arguments) start end)))
      (`(wrong-number-of-arguments ,target ,count)
       (romacs-debug-explain--arity target count callee))
      ('(void-function nil) (romacs-debug-explain--nil-call callee arguments))
      (`(wrong-type-argument ,predicate ,value)
       (romacs-debug-explain--type callee arguments predicate value))
      (`(void-function ,symbol) (romacs-debug-explain--function symbol callee arguments))
      (`(search-failed . ,_) (romacs-debug-explain--search callee))
      (`(void-variable ,symbol) (romacs-debug-explain--variable symbol)))))

(defun romacs-debug-explain--simple-p (value)
  "Whether VALUE is atomic or a literal in the enclosing expression."
  (or (atom value) (memq (car value) '(quote function))))

(defun romacs-debug-explain--simple-args-p (args)
  "Accept a few simple operands without nested calls."
  (and (null (nthcdr 8 args))
       (cl-every (lambda (arg)
                   (or (romacs-debug-explain--simple-p arg)
                       (pcase arg
                         (`(plist-get ,(pred symbolp) ,(pred keywordp)) t))))
                 args)))

(defun romacs-debug-explain--expression (form)
  "Return (EXPRESSION . BINDINGS) for a single call under simple wrappers.
Decline when an initializer or earlier call could explain the failure."
  (let ((depth 4) bindings)
    (while (and (> depth 0) (memq (car-safe form) '(progn let let*)))
      (setq depth (1- depth))
      (let* ((binding (not (eq (car form) 'progn)))
             (vars (and binding (cadr form)))
             (body (if binding (cddr form) (cdr form))))
        (when (and (eq (car-safe (car body)) 'setq)
                   (memq (nth 2 (car body)) '(nil t)) (null (nthcdr 3 (car body))))
          (setq body (cdr body)))
        (setq bindings (and binding (null (cdddr form)) vars)
              form (and (null (cdr body)) (null (nthcdr 8 vars))
                   (cl-every (lambda (var)
                               (or (symbolp var)
                                   (romacs-debug-explain--simple-p (cadr var))
                                   (and (eq (car-safe (cadr var)) 'list)
                                        (romacs-debug-explain--simple-args-p (cdadr var)))))
                             vars)
                   (car body)))))
    (cons form bindings)))

(defun romacs-debug-explain--literal-state (bindings var key kind)
  "Describe KEY in a short literal plist or alist of KIND bound to VAR."
  (pcase bindings
    (`((,name (quote ,items)))
     (when (and (eq name var) (listp items) (null (nthcdr 32 items))
                (proper-list-p items))
       (pcase kind
         ('plist
          (when (zerop (% (length items) 2))
            (cond ((not (plist-member items key)) " The literal plist omits this key.")
                  ((null (plist-get items key)) " The literal plist explicitly sets this key to nil."))))
         ('alist
          (let ((entry (assq key items)))
            (cond ((not entry) " The literal alist omits this key. Supply it or use alist-get with a suitable default.")
                  ((null (cdr entry)) " The literal alist stores nil for this key. Check that value before use.")))))))))

(defun romacs-debug-explain--lookup (form bindings)
  "Describe the callback operand of FORM and its BINDINGS without evaluation."
  (when (and (memq (car-safe form) '(funcall apply))
             (romacs-debug-explain--simple-args-p (cddr form)))
    (pcase (cadr form)
      (`(plist-get ,var ,key)
       (when-let* (((keywordp key))
                   (field (romacs-debug-explain--name key))
                   (source (romacs-debug-explain--name var)))
         (list :cause "The function to call was nil."
               :site (format "%s via (plist-get %s %s)" (car form) source field)
               :next (format "Check %s in %s.%s The %s callback lookup must return a function."
                             field source (or (romacs-debug-explain--literal-state bindings var key 'plist) "")
                             (car form))
               :guide "plist-get")))
      ((and (pred symbolp) var)
       (when-let* ((name (romacs-debug-explain--name var)))
         (list :cause "The function to call was nil."
               :site (format "%s via %s" (car form) name)
               :next (format "The enclosing form references %s as a callback. Check its binding at the call." name)))))))

(defun romacs-debug-explain--argument-lookup (callee args context hint)
  "Relate one nil argument of CALLEE to a simple lookup in CONTEXT.
Keep HINT's diagnosis.  A nil argument need not be the callback."
  (let ((form (car context)))
    (when (and callee (eq (car-safe form) callee)
               (romacs-debug-explain--simple-args-p (cdr form))
               (null (nthcdr 8 args)) (= (length args) (length (cdr form)))
               (= (cl-count nil args) 1))
      (let* ((pos (cl-position nil args))
             (operand (nth (1+ pos) form)))
        (pcase operand
          (`(plist-get ,var ,key)
           (when-let* (((keywordp key))
                       (field (romacs-debug-explain--name key))
                       (source (romacs-debug-explain--name var))
                       (name (romacs-debug-explain--name callee)))
             (plist-put hint :next
                        (format "Argument %d to %s came from (plist-get %s %s).%s Check whether it supplies the callback."
                                (1+ pos) name source field
                                (or (romacs-debug-explain--literal-state (cdr context) var key 'plist) ""))))))))))

(defun romacs-debug-explain--apply-source (err callee args apply-args)
  "Locate the failing value of ERR among CALLEE's ARGS in APPLY-ARGS.
Decline unless apply spread exactly ARGS and the value occurs once.
apply-partially's closure always calls apply with one list."
  (pcase-let* ((`(wrong-type-argument ,_ ,value) err)
               (fixed (butlast (cdr apply-args)))
               (spread (car (last apply-args)))
               (combined (and (proper-list-p spread) (null (nthcdr 16 spread))
                              (append fixed spread))))
    (when-let* ((value) ((eq (car apply-args) callee))
                (name (romacs-debug-explain--name callee))
                ((= (length combined) (length args)))
                ((cl-every #'eq combined args))
                ((= 1 (cl-count value args :test #'eq))))
      (let ((pos (1+ (cl-position value args :test #'eq))))
        (if (<= pos (length fixed))
            (format "Argument %d to %s was fixed argument %d to apply. Check that apply operand." pos name pos)
          (concat (format "Argument %d to %s came from element %d of apply's final list."
                          pos name (- pos (length fixed)))
                  (unless fixed
                    " If apply-partially built that list, its fixed arguments come first; a lambda can place a mapped element elsewhere.")))))))

(defun romacs-debug-explain--caller (err callee callee-args caller args guide)
  "Describe CALLER's contract if ARGS and the verified arity GUIDE identify CALLEE.
CALLEE-ARGS are CALLEE's own evaluated arguments."
  (cond
   ((and (eq caller 'apply) (eq (car err) 'wrong-type-argument))
    (romacs-debug-explain--apply-source err callee callee-args args))
   ((and (eq (car err) 'wrong-number-of-arguments)
         (not (and guide (equal guide (romacs-debug-explain--name callee))
                   (or (not (subrp (cadr err)))
                       (eq (cadr err) (symbol-function callee))))))
    nil)
   ((and (eq (car err) 'wrong-number-of-arguments)
         (romacs-debug-explain--name callee)
         (memq caller '(mapcar mapc mapcan mapconcat))
         (eq (car args) callee) (eq (nth 2 err) 1))
    (format "%s passes one argument per element. Adapt %s with a one-argument lambda or use a unary callback."
            caller callee))
   ((and (eq (car err) 'wrong-number-of-arguments)
         (romacs-debug-explain--name callee))
    (when-let* ((hook (romacs-debug-explain--hook callee caller args)))
      (format "Check the callback signature for %s. %s supplied %d argument%s."
              hook caller (nth 2 err) (if (eq (nth 2 err) 1) "" "s"))))))

(defun romacs-debug-explain--nil-input (callee form bindings)
  "Recognize a single lookup feeding nil to CALLEE in FORM with BINDINGS."
  (when (and (eq (car-safe form) callee) (consp (cdr form)) (null (cddr form)))
    (let ((input (cadr form)))
      (when (and (memq (car-safe input) '(cdr cdr-safe))
                 (consp (cdr input)) (null (cddr input)))
        (setq input (cadr input)))
      (when (and (memq (car-safe input) '(assq assoc alist-get plist-get gethash))
                 (null (nthcdr 6 input))
                 (cl-every #'romacs-debug-explain--simple-p (cdr input)))
        (let* ((operand (if (eq (car input) 'plist-get) (nth 2 input) (cadr input)))
               (key (pcase operand
                      ((pred keywordp) (romacs-debug-explain--name operand))
                      (`(quote ,symbol) (romacs-debug-explain--name symbol)))))
          (format "Check the key%s used by %s before calling %s.%s"
                  (if key (format " `%s'" key) "") (car input) callee
                  (or (and key (consp operand) (eq (car input) 'assq) (symbolp (nth 2 input))
                           (romacs-debug-explain--literal-state
                            bindings (nth 2 input) (cadadr input) 'alist))
                      " Distinguish a missing entry from a stored nil.")))))))

(defun romacs-debug-explain--mapconcat (args value)
  "Identify VALUE among the callback results or separator in join ARGS."
  (let* ((results (car args))
         (short (null (nthcdr 16 results)))
         (separator (and (cdr results) (eq value (cadr args))))
         (index (and short (cl-position value results :test #'eq)))
         (where (cond
                 ((and separator short (not index)) "argument 3 (separator)")
                 ((and index (not separator)) (format "the callback result at index %d" index)))))
    (list :cause (format "In mapconcat, %s failed the sequencep check (%s)."
                         (or where "a callback result or separator") (if value (type-of value) "nil"))
          :next (if where
                    (if (and index (numberp value))
                        (format "Convert %s to a string. Use number-to-string for numbers or format for mixed values."
                                where)
                      (format "Use a sequence of characters for %s in mapconcat." where))
                  "Check the mapconcat callback results and the separator. Each must be a sequence of characters.")
          :guide "mapconcat")))

(defun romacs-debug-explain-context (err callee args caller caller-args)
  "Explain ERR in CALLEE with evaluated ARGS.
CALLER and CALLER-ARGS describe the immediate calling frame."
  (let* ((evalp (eq callee 'eval))
         (hint (romacs-debug-explain err (unless evalp callee) (unless evalp args))))
    (or (and hint
             (ignore-errors
               (cond
                ((and evalp (equal err '(void-function nil)))
                 (let ((context (romacs-debug-explain--expression (car args))))
                   (romacs-debug-explain--lookup (car context) (cdr context))))
                ((and (eq caller 'eval) (equal err '(void-function nil)))
                 (romacs-debug-explain--argument-lookup
                  callee args (romacs-debug-explain--expression (car caller-args)) hint))
                ((and (eq caller 'mapconcat) (eq callee 'romacs--concat-list)
                      (eq (car err) 'wrong-type-argument) (eq (cadr err) 'sequencep))
                 (romacs-debug-explain--mapconcat args (nth 2 err)))
                (t
                 (when-let* ((next
                              (if (and (eq caller 'eval) (eq (car err) 'wrong-type-argument)
                                       (null (nth 2 err)) (equal args '(nil)))
                                  (let ((context (romacs-debug-explain--expression (car caller-args))))
                                    (romacs-debug-explain--nil-input callee (car context) (cdr context)))
                                (romacs-debug-explain--caller err callee args caller caller-args (plist-get hint :guide)))))
                   (plist-put hint :next next))))))
        hint)))

(defun romacs-debug-explain-absent (err &optional _frames)
  "Explain ERR when it names a primitive Romacs leaves out by design.
Reads `romacs-absent-functions' without loading any library."
  (when-let* (((memq 'void-function (get (car-safe err) 'error-conditions)))
              (instead (alist-get (cadr err) romacs-absent-functions)))
    (list :cause (format "`%s' is absent from Romacs by design" (cadr err))
          :next instead :guide (symbol-name (cadr err)))))

(defun romacs-debug-explain--library (symbol)
  "Longest `-' prefix of SYMBOL naming an unloaded library, else nil.
Checks `locate-library', `featurep', and `load-history' without loading."
  (let ((parts (split-string (symbol-name symbol) "-" t)) found)
    (while (and parts (not found))
      (let* ((name (mapconcat #'identity parts "-"))
             (feature (intern-soft name)))
        (when (locate-library name)
          (setq found (if (or (and feature (featurep feature))
                              (load-history-filename-element (load-history-regexp name)))
                          'loaded name))))
      (setq parts (butlast parts)))
    (and (stringp found) found)))

(defun romacs-debug-explain-unloaded (err &optional _frames)
  "Explain ERR when its missing function belongs to an unloaded library.
Checks `locate-library', `featurep', and `load-history' without loading."
  (when-let* (((memq (car-safe err) '(void-function invalid-function)))
              ((symbolp (cadr err)))
              ((cadr err))
              (library (romacs-debug-explain--library (cadr err))))
    (list :cause (format "`%s' is likely defined by the library %s, which is not loaded" (cadr err) library)
          :next (format "(require '%s) first" library)
          :guide (symbol-name (cadr err)))))

(defun romacs-debug-explain-not-a-function (err &optional _frames)
  "Explain ERR when a macro or non-function was called as a function."
  (when (and (eq (car-safe err) 'invalid-function) (null (cadr err)))
    (list :cause "something called is not a function: a macro given to funcall, apply or mapcar, \
or a list or number first in a call"
          :next "write a macro as a form, (MACRO ...), or wrap it in a lambda; check the car of the failing form")))

(provide 'romacs-debug-explain)
;;; romacs-debug-explain.el ends here
