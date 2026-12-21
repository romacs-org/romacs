;;; romacs-debug-explain.el --- Explain errors from the signaling image -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Read the signaling image without loading the library under inspection.
;; Keep only the explanation after the stack and buffers unwind.

;;; Code:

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
              :next (or advice (format "Check the spelling of %s in add-hook and whether its library is loaded." name))
              :guide hook))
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
    (list :cause (format "%s was narrowed to %d through %d, with point at %d."
                         (romacs-debug-explain--buffer) (point-min) (point-max) (point))
          :next "Check the search direction and limit. Confirm that the intended text lies inside the restriction.")))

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

(defun romacs-debug-explain--matches-p (definition pair arity args count)
  "Check compiled PAIR against DEFINITION's ARITY and ARGS for COUNT."
  (and (closurep definition)
       (or (equal pair arity)
           (and (eq (cdr arity) 'many) (< count (car pair)) (= (car pair) (car arity))
                (eq (car (last args 2)) '&rest)
                (= (cdr pair) (- (length args) 2 (if (memq '&optional args) 1 0)))))))

(defun romacs-debug-explain--arity (target count callee)
  "Explain TARGET and COUNT, checking CALLEE against a compiled arity pair.
The pair counts non-rest parameters even for an &rest definition."
  (when (natnump count)
    (let* ((pair (and (consp target) (natnump (car target)) (natnump (cdr target))
                      (<= (car target) (cdr target)) target))
           (function (if pair callee target))
           (name (if (subrp function) (subr-name function) (romacs-debug-explain--name function)))
           (definition (if (and name (symbolp function)) (symbol-function function) function))
           (arity (and (or (closurep definition) (subrp definition))
                       (romacs-call-arity definition)))
           (args (and arity (romacs-call-parameters definition 16))))
      (cond ((and arity (or (null pair)
                            (and name (symbolp callee)
                                 (romacs-debug-explain--matches-p definition pair arity args count))))
             (romacs-debug-explain--count
              arity count (concat (if (symbolp function) "the current definition of " "")
                                  (romacs-debug-explain--signature name args)) name))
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
  "Return the buffer operand of CALLEE from evaluated ARGS, if known."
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
                 ((bufferp object) object))))))))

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
  (let* ((edit (romacs-debug-explain--edit-p callee))
         (output (memq callee '(princ prin1 print write-char terpri)))
         (stream (and output (or (if (eq callee 'terpri) (car args) (cadr args))
                                 standard-output)))
         (buffer (cond (edit (romacs-debug-explain--target callee args))
                       ((markerp stream) (marker-buffer stream))
                       (output stream)
                       (t (current-buffer)))))
    (when (buffer-live-p buffer)
      (list :cause
            (concat "text-read-only was signaled in "
                    (with-current-buffer buffer (romacs-debug-explain--buffer))
                    (if callee (romacs-debug-explain--requested callee args buffer)
                      (format " with point at %d" (point)))
                    ".")
            :next "Inspect the read-only property at the edit position and choose a writable region."))))

(defun romacs-debug-explain--summary (definition)
  "Read a short first line stored on DEFINITION without running Lisp."
  (when-let* (((closurep definition))
              (doc (romacs--closure-document definition))
              ((stringp doc))
              (line (substring-no-properties doc 0 (min 121 (length doc))))
              (summary (substring line 0 (string-search "\n" line)))
              ((< 0 (length summary) 121))
              ((not (string-match-p "[[:cntrl:]]" summary))))
    summary))

(defun romacs-debug-explain--nil-call (callee arguments)
  "Identify explicit nil arguments by position in CALLEE's current signature."
  (let* ((name (unless (memq callee '(apply funcall))
                 (romacs-debug-explain--name callee)))
         (definition (and name (symbol-function callee)))
         (params (romacs-call-parameters definition 16))
         (summary (romacs-debug-explain--summary definition))
         names)
    (while (and params (consp arguments) (not (eq (car params) '&rest)))
      (unless (eq (car params) '&optional)
        (when (null (pop arguments))
          (when-let* ((param (romacs-debug-explain--name (car params))))
            (push param names))))
      (setq params (cdr params)))
    (list :cause (concat "The function to call was nil."
                         (when (and names (< (apply #'+ (mapcar #'length names)) 160))
                           (format " Nil arguments to %s by current signature: %s." name
                                   (mapconcat #'identity (nreverse names) ", "))))
          :next (cond
                 (summary (format "Check callback arguments. %s documents: %s" name summary))
                 (name (format "Check %s's docstring for required callbacks and inspect function lookups." name))
                 (t "Check which callback or function lookup returned nil."))
          :guide name)))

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
                         "Check (current-buffer) at the write and select the intended writable buffer."
                       "Check the write target and select the intended writable buffer."))))
      ('(text-read-only) (romacs-debug-explain--text callee arguments))
      (`(args-out-of-range ,buffer ,start ,end)
       (romacs-debug-explain--range buffer start end))
      (`(args-out-of-range ,start ,end)
       (if (eq callee 'narrow-to-region)
           (romacs-debug-explain--range (current-buffer) start end t)
         (romacs-debug-explain--range (romacs-debug-explain--target callee arguments) start end)))
      (`(wrong-number-of-arguments ,target ,count)
       (romacs-debug-explain--arity target count callee))
      ('(void-function nil) (romacs-debug-explain--nil-call callee arguments))
      (`(wrong-type-argument ,predicate ,value)
       (when-let* ((test (romacs-debug-explain--name predicate))
                   (name (romacs-debug-explain--name callee)))
         (list :cause (format "In %s, the %s check failed for a value of type %s."
                              name test (type-of value))
               :next (format "Inspect the arguments to %s and check which value should satisfy %s." name test)
               :guide name)))
      (`(void-function ,symbol) (romacs-debug-explain--function symbol callee arguments))
      (`(search-failed . ,_) (romacs-debug-explain--search callee))
      (`(void-variable ,symbol) (romacs-debug-explain--variable symbol)))))

(provide 'romacs-debug-explain)
;;; romacs-debug-explain.el ends here
