;;; romacs-debug-explain.el --- Explain errors from the signaling image -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'romacs-call)

(defun romacs-debug-explain--name (symbol)
  "Return a short single-line name for SYMBOL, if available."
  (when (and symbol (symbolp symbol))
    (let ((name (symbol-name symbol)))
      (and (< 0 (length name) 97) (not (string-match-p "[[:cntrl:]]" name)) name))))

(defun romacs-debug-explain--function (symbol)
  (when-let* ((name (romacs-debug-explain--name symbol))
              ((not (fboundp symbol))))
    (let* ((variable (boundp symbol))
           (hint (romacs-call-hint symbol))
           (advice (and hint (< 0 (length hint) 401) (substring-no-properties hint))))
      (when (or variable advice)
        (list :cause (format (if variable
                                 "`%s' is bound as a variable here but has no function definition."
                               "`%s' has no function definition in this image.") name)
              :next (or advice (format "Read %s without parentheses, or use funcall if it holds a function." name)))))))

(defun romacs-debug-explain--variable (symbol)
  (when-let* ((name (romacs-debug-explain--name symbol))
              ((not (boundp symbol))))
    (let ((local (local-variable-p symbol))
          (default (default-boundp symbol))
          (function (fboundp symbol)))
      (list :cause (format "`%s' %s. Its default is %s.%s" name
                           (if local "has a void buffer-local binding" "is unbound in this buffer")
                           (if default "bound" "unbound")
                           (if function " Its function cell is defined." ""))
            :next (cond ((and local default)
                         "Check the local binding. Use default-value if you meant the default.")
                        (function (format "If you meant the function, use #'%s. Otherwise bind the variable first." name))
                        (local "Initialize the buffer-local binding before reading it.")
                        (t "Check where this variable should be bound before it is read."))))))

(defun romacs-debug-explain--signature (name args)
  (let ((names (mapcar #'romacs-debug-explain--name args)))
    (cond ((and names (not (memq nil names)) (< (apply #'+ (mapcar #'length names)) 160))
           (format "(%s %s)" (or name "lambda") (mapconcat #'identity names " ")))
          (name (format "`%s'" name))
          (t "the closure"))))

(defun romacs-debug-explain--count (arity count &optional subject)
  (when (and arity (not (eq (cdr arity) 'unevalled))
             (not (romacs-call-takes-p arity count)))
    (list :cause (format "Got %d argument%s, expected %s%s." count (if (= count 1) "" "s")
                         (romacs-call-range arity)
                         (if subject (concat " for " subject) ""))
          :next (if (< count (car arity))
                    "Check the call for missing required arguments."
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
                                  (romacs-debug-explain--signature name args))))
            (pair
             (romacs-debug-explain--count
              (if (< count (car pair)) (cons (car pair) 'many) pair) count))))))

(defun romacs-debug-explain (err &optional callee)
  "Explain ERR in its signaling buffer, using optional first frame symbol CALLEE.
Return a plist with :cause and :next strings, or nil without evidence."
  (ignore-errors
    (pcase err
      (`(buffer-read-only ,buffer)
       (when (and (eq buffer (current-buffer)) buffer-read-only)
         (list :cause "The signaling buffer had buffer-read-only enabled."
               :next "Check (current-buffer) at the write and select the intended writable buffer.")))
      (`(args-out-of-range ,start ,end)
       (when (and (memq callee '(buffer-substring buffer-substring-no-properties))
                  (integerp start) (integerp end)
                  (not (and (<= (point-min) start (point-max))
                            (<= (point-min) end (point-max)))))
         (list :cause (format "Accessible buffer positions were %d to %d%s."
                              (point-min) (point-max) (if (buffer-narrowed-p) " (narrowed)" ""))
               :next "Check both endpoints against (point-min) and (point-max) in the source buffer.")))
      (`(wrong-number-of-arguments ,target ,count)
       (romacs-debug-explain--arity target count callee))
      (`(void-function ,symbol) (romacs-debug-explain--function symbol))
      (`(void-variable ,symbol) (romacs-debug-explain--variable symbol)))))

(provide 'romacs-debug-explain)
;;; romacs-debug-explain.el ends here
