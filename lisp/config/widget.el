;;; widget.el --- Option types and widgets as data  -*- lexical-binding: t; -*-
;;
;; Copyright (C) 1996-2026 Free Software Foundation, Inc.
;;
;; Author: Per Abrahamsen <abraham@dina.kvl.dk>
;; Keywords: extensions, lisp
;; URL: http://www.dina.kvl.dk/~abraham/custom/
;; Package: emacs

;; This file is part of Romacs.

;; Romacs is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; Romacs is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with Romacs.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; A `defcustom' :type names a type and describes it: (NAME [KEYWORD
;; VALUE]... MEMBER...).  `define-widget' names one, by inheritance from
;; another; the rest here reads and writes one that `widget-convert' has
;; put in its full form, (NAME PROPERTY VALUE...), as the functions a
;; type carries, its `:match' and `:convert-widget', do.
;;
;; "Widget" is GNU's word, kept because packages write it.  Nothing here
;; or in custom-type.el, which defines the standard types and matches
;; values against them, makes a user interface.

;;; Code:

(defmacro define-widget-keywords (&rest _keys)
  "Do nothing: keywords need no declaration."
  (declare (obsolete nil "27.1") (indent defun))
  nil)

(defun define-widget (name class doc &rest args)
  "Define an option type NAME, inheriting from the type CLASS.

NAME and CLASS are symbols; CLASS may be nil to inherit nothing.  DOC is
the type's documentation string.  ARGS are what follows a type's name in
a `defcustom' :type: properties, then members.  A property that ARGS
does not give is CLASS's.  Return NAME."
  (declare (doc-string 3) (indent defun))
  (unless (or (null doc) (stringp doc))
    (error "Widget documentation must be nil or a string"))
  (put name 'widget-type (cons class args))
  (put name 'widget-documentation doc)
  name)

(define-obsolete-function-alias 'widget-plist-member #'plist-member "26.1")

(defun widget-type (widget)
  "The name of WIDGET's type, a symbol."
  (car widget))

(defun widget--holder (widget property)
  "The tail of a property list that gives WIDGET's PROPERTY, or nil.
It is WIDGET's own, or that of the nearest type it inherits from."
  (let ((tail nil))
    (while (and widget (not (setq tail (plist-member (cdr widget) property))))
      (setq widget (get (car widget) 'widget-type)))
    tail))

(defun widget-get (widget property)
  "The value of PROPERTY in WIDGET, its own or inherited from its type."
  (cadr (widget--holder widget property)))

(defun widget-member (widget property)
  "Whether WIDGET has PROPERTY, its own or inherited from its type."
  (and (widget--holder widget property) t))

(defun widget-put (widget property value)
  "Set PROPERTY to VALUE in WIDGET itself, and return VALUE."
  (setcdr widget (plist-put (cdr widget) property value))
  value)

(defun widget-apply (widget property &rest args)
  "Call the function that is WIDGET's PROPERTY with WIDGET and ARGS."
  (apply (widget-get widget property) widget args))

(defun widget-value (widget)
  "The value WIDGET holds: a constant's, or the one under validation."
  (widget-get widget :value))

(provide 'widget)

;;; widget.el ends here
