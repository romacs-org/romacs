;;; romacs-live-effects.el --- What a load leaves wrong in the session  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A plain `load' over a session leaves a keymap's holders on the old map,
;; and an option, a face or a variable on its old default.  For each kind,
;; one function notes what is there before the load, and one puts it right
;; after.

;;; Code:

(require 'cl-lib)
(require 'romacs-live-forms)

;;;; Keymaps, in place

(defun romacs-live--keymap-owned-p (var entry defined)
  "Whether load-history ENTRY's file makes the keymap VAR, not a file below it.
Its forms do when DEFINED, the variables they give a value, has VAR.
`define-derived-mode' says its mode's map too, whoever made it: that is
this file's only when no other file's entry has it."
  (or (memq var defined)
      (not (cl-some (lambda (other) (and (not (eq other entry)) (memq var (cdr other)))) load-history))))

(defun romacs-live--keymap-variables (entry record)
  "The variables whose value is a keymap list that ENTRY's file makes.
ENTRY is the file's in `load-history', RECORD its survey."
  (let ((defined (append (romacs-live-forms-valued (plist-get record :old-forms))
                         (romacs-live-forms-valued (plist-get record :forms)))))
    (delete-dups
     (cl-loop for item in (cdr entry)
              when (and (symbolp item) (boundp item) (keymapp (default-value item)) (consp (default-value item))
                        (romacs-live--keymap-owned-p item entry defined))
              collect item))))

(defun romacs-live--substitute-in (map pairs seen)
  "Make every NEW of PAIRS ((NEW . OLD) ...) held in MAP's cells OLD."
  (unless (memq map seen)
    (push map seen)
    (let ((tail map))
      (while (consp tail)
        (let ((item (car tail)))
          (cond ((char-table-p item)
                 (map-char-table (lambda (key value)
                                   (if-let* ((old (cdr (assq value pairs)))) (set-char-table-range item key old)
                                     (when (and (consp value) (keymapp value)) (setq seen (romacs-live--substitute-in value pairs seen)))))
                                 item))
                ((assq item pairs) (setcar tail (cdr (assq item pairs))))
                ((and (consp item) (keymapp item)) (setq seen (romacs-live--substitute-in item pairs seen)))
                ((consp item)
                 (let ((binding (cdr item)))
                   (cond ((assq binding pairs) (setcdr item (cdr (assq binding pairs))))
                         ((and (eq (car-safe binding) 'menu-item) (assq (nth 2 binding) pairs)) (setcar (nthcdr 2 binding) (cdr (assq (nth 2 binding) pairs))))
                         ((and (consp binding) (keymapp binding)) (setq seen (romacs-live--substitute-in binding pairs seen))))))))
        (when (assq (cdr-safe tail) pairs) (setcdr tail (cdr (assq (cdr tail) pairs))))
        (setq tail (cdr-safe tail)))))
  seen)

(defun romacs-live--substitute (pairs)
  "Put back each OLD keymap of PAIRS ((NEW . OLD) ...) wherever the load
left its NEW: inside the swapped maps (their parents and prefix maps), the
minor modes' map lists and the function cells of the file's prefix commands."
  (let ((seen nil))
    (dolist (pair pairs) (setq seen (romacs-live--substitute-in (cdr pair) pairs seen))))
  (dolist (alist (append (list minor-mode-map-alist minor-mode-overriding-map-alist)
                         (mapcar (lambda (e) (if (symbolp e) (and (boundp e) (symbol-value e)) e))
                                 emulation-mode-map-alists)))
    (dolist (cell alist)
      (when-let* ((old (and (consp cell) (cdr (assq (cdr cell) pairs))))) (setcdr cell old)))))

(defun romacs-live--before-keymaps (variables defaults)
  "The keymap VARIABLES a file makes, each as (VARIABLE OLD USER KNOWN):
its map, the user's bindings in it (from DEFAULTS, an alist of variable to
its library's bindings, or :unknown: then all it has) and whether those are
known."
  (cl-loop for var in variables
           collect (let* ((old (default-value var))
                          (default (and (listp defaults) (assq var defaults))))
                     (list var old (romacs-live-forms-user-bindings (romacs-live-forms-keymap-flat old t) (cdr default))
                           (and default t)))))

(defun romacs-live--taken (map)
  "A table of the keys MAP itself binds, each to its binding as
`romacs-live-forms--binding' makes it, and of their prefixes, to `prefix'."
  (let ((taken (make-hash-table :test #'equal)))
    (pcase-dolist (`(,key . ,binding) (romacs-live-forms-keymap-flat map))
      (dotimes (n (1- (length key))) (puthash (substring key 0 (1+ n)) 'prefix taken))
      (puthash key binding taken))
    taken))

(defun romacs-live--bind-again (map user known)
  "Bind USER's keys again in MAP, its file's own map as the load made it,
and return them, (BOUND . CONFLICTS).  A key whose prefix MAP now binds to a
command is a conflict.  Unless KNOWN, USER has the old file's keys too: a
key MAP binds stays its, a conflict when it was bound to something else."
  (let ((taken (if known (make-hash-table) (romacs-live--taken map))) (bound nil) (conflicts nil))
    (pcase-dolist (`(,key . ,binding) user)
      (let ((now (gethash key taken 'free)))
        (cond ((not (eq now 'free)) (unless (equal now (romacs-live-forms--binding binding)) (push key conflicts)))
              ((not (or known binding)))
              ((condition-case nil (progn (define-key map key binding) t) (error nil)) (push key bound))
              (t (push key conflicts)))))
    (cons (nreverse bound) (nreverse conflicts))))

(defun romacs-live--after-keymaps (saved entry)
  "Give each old keymap in SAVED the contents its variable now has, set the
variable back to it and bind the user's keys again; the report rows."
  (let ((pairs nil) (rows nil))
    (pcase-dolist (`(,var ,old ,user ,known) saved)
      (let ((new (and (boundp var) (default-value var))))
        (cond ((not (and (consp new) (keymapp new)))
               (set-default var old)
               (push (list :variable var :kept "the file no longer makes it") rows))
              (t
               ;; A map the file gives no parent keeps the one it had: a
               ;; derived mode's map gets its parent when the mode runs.
               (let ((parent (keymap-parent old)))
                 (setcdr old (cdr new))
                 (when (and parent (not (keymap-parent old))) (set-keymap-parent old parent)))
               (set-default var old)
               (push (cons new old) pairs)
               (pcase-let ((`(,bound . ,conflicts) (romacs-live--bind-again old user known)))
                 (push (list :variable var :replaced t :unchecked (not known) :user bound :conflicts conflicts) rows))))))
    (romacs-live--substitute pairs)
    (dolist (item (cdr entry))
      (when-let* ((function (and (eq (car-safe item) 'defun) (cdr item)))
                  (old (and (fboundp function) (cdr (assq (symbol-function function) pairs)))))
        (fset function old)))
    (nreverse rows)))

;;;; Options, variables, faces

(defun romacs-live--untouched-option-p (var standard)
  "Option VAR's (VALUE) when it is the one its STANDARD gives and nobody set it."
  (and (not (or (get var 'saved-value) (get var 'customized-value) (get var 'theme-value)))
       (default-boundp var)
       (condition-case nil (equal (default-value var) (eval (car standard) t)) (error nil))
       (list (default-value var))))

(defun romacs-live--still-p (var held)
  "Whether VAR has the value of HELD, a (VALUE) from before the load, still.
What runs in a load, a hook of the user's too, may have set it since."
  (and held (default-boundp var) (equal (default-value var) (car held))))

(defun romacs-live--literals (forms)
  "The literals FORMS' `defvar's give their variables, an alist to (VALUE)."
  (cl-loop for (key . form) in (car (romacs-live-forms-definitions forms))
           for value = (and (eq (car key) 'variable) (romacs-live-forms-initial form))
           when (and value (romacs-live-forms-literal-p (car value)))
           collect (list (cadr key) (romacs-live-forms-literal-value (car value)))))

(defun romacs-live--literals-made (record)
  "Those of RECORD's literals that their variables have now."
  (cl-remove-if-not (lambda (literal) (and (default-boundp (car literal)) (equal (default-value (car literal)) (cadr literal))))
                    (romacs-live--literals (plist-get record :forms))))

(defun romacs-live--before-literals (record made)
  "The variables whose literal RECORD changes, each (VARIABLE UNTOUCHED NEW).
UNTOUCHED is (VALUE) when its value is the one its old text gave it, or a
failed load, as in MADE."
  (cl-loop with old = (romacs-live--literals (plist-get record :old-forms))
           for (var new) in (romacs-live--literals (plist-get record :forms))
           for given = (append (cdr (assq var old)) (cl-loop for (name value) in made when (eq name var) collect value))
           when (and (remove new given) (not (get var 'romacs-live-keep)) (default-boundp var)
                     (not (and (consp (default-value var)) (keymapp (default-value var)))))
           collect (list var (and (member (default-value var) given) (list (default-value var))) new)))

(defun romacs-live--before-values (entry record made)
  "What ENTRY's file holds now that its load could leave wrong: options
with the standard before a failed load (`romacs-live-standard') and faces
with their spec, those RECORD's new text defines too: a load that failed
may have made them; and literals (`romacs-live--before-literals'), MADE
among them."
  (let* ((new-defs (car (romacs-live-forms-definitions (plist-get record :forms))))
         (names (lambda (kind) (cl-loop for (key) in new-defs when (eq (car key) kind) collect (cadr key)))))
    (list :options (cl-loop for item in (delete-dups (append (cl-remove-if-not #'symbolp (cdr entry)) (funcall names 'option)))
                            for standard = (or (get item 'romacs-live-standard) (get item 'standard-value))
                            when standard collect (list item (put item 'romacs-live-standard standard) (romacs-live--untouched-option-p item standard)))
          ;; `defface' names a face in load-history only when it first
          ;; defines it: the text names it on every later update.
          :faces (cl-loop for face in (delete-dups
                                       (append (cl-loop for item in (cdr entry)
                                                        when (eq (car-safe item) 'defface) collect (cdr item))
                                               (cl-remove-if-not #'facep (funcall names 'face))))
                          collect (progn
                                    (list face (get face 'face-defface-spec)
                                          (not (or (get face 'face-modified) (get face 'saved-face)
                                                   (get face 'customized-face) (get face 'theme-face))))))
          :literals (romacs-live--before-literals record made)
          :specs (cl-loop for (key . form) in new-defs when (eq (car key) 'face)
                          collect (cons (cadr key) (romacs-live-forms-face-spec form))))))

(defun romacs-live--after-values (saved)
  "Give what SAVED holds its new defaults where nobody changed it; the
report rows."
  (append
   (cl-loop for (var old untouched) in (plist-get saved :options)
            for new = (get var 'standard-value)
            unless (equal old new)
            collect (if (romacs-live--still-p var untouched)
                        (condition-case err
                            (progn (funcall (or (get var 'custom-set) #'set-default) var (eval (car new) t))
                                   (put var 'romacs-live-standard nil)
                                   (list :option var :defaulted t))
                          (error (list :option var :error (error-message-string err))))
                      (put var 'romacs-live-standard nil)
                      (list :option var :kept "you set it"))
            ;; A setter that signals or is stopped leaves the option to do.
            else do (put var 'romacs-live-standard nil))
   (cl-loop for (face old untouched) in (plist-get saved :faces)
            for form = (assq face (plist-get saved :specs))
            ;; A nil spec is a spec: only a missing or failing one is none.
            for new = (and form (condition-case nil (list (eval (cdr form) t)) (error nil)))
            when (and new (not (equal old (car new))))
            collect (if untouched
                        (progn (face-spec-set face (car new) 'face-defface-spec) (list :face face :respecified t))
                      (list :face face :kept "you set it")))
   (cl-loop for (var untouched new) in (plist-get saved :literals)
            collect (if (romacs-live--still-p var untouched)
                        (progn (set-default var new) (list :variable var :defaulted t))
                      (list :variable var :kept "its value changed since it was defined")))))

(provide 'romacs-live-effects)
;;; romacs-live-effects.el ends here
