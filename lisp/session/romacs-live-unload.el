;;; romacs-live-unload.el --- unload a file the Live Update loaded -*- lexical-binding: t -*-

;; Copyright (C) 2026 Romacs contributors

;; This file is part of Romacs.

;; Romacs is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;;; Commentary:

;; GNU's `unload-feature' unloads the library that PROVIDED a feature.  A
;; live-loaded file need not provide one, so the Live Update cannot hand a
;; deleted file to it.  This module unloads a file by its `load-history'
;; name, reusing GNU's own unloading machinery: `loadhist-unload-element'
;; and its methods, `function-history' restoration, the hook and
;; `auto-mode-alist' cleanup `unload-feature' does, `unload--set-major-mode',
;; and a library's `FEATURE-unload-function' convention.  It is a new
;; feature, so the session always loads this source rather than a copy
;; baked into the installed build.
;;
;; `romacs-live-unload-file' is the entry point.  It refuses before changing
;; anything: a file with no `load-history' entry, or a symbol another loaded
;; file owns, is left alone.  On success it updates the global `features' and
;; `load-history' (no local shadow), so a retired file's features really go
;; away and cannot return through a restart image.

;;; Code:

(require 'cl-lib)
(require 'loadhist)

(declare-function loadhist-unload-element "loadhist" (x))
(declare-function unload--set-major-mode "loadhist" ())
(declare-function file-loadhist-lookup "loadhist" (file))
(declare-function file-provides "loadhist" (file))
(defvar unload-feature-special-hooks)

(defun romacs-live-unload--entry (file)
  "The whole `load-history' element for FILE, its car naming the file.
`file-loadhist-lookup' returns the whole element when FILE is already a
`load-history' key, but only the element's cdr when it resolves a library
name; this always returns the whole element, or nil when FILE is not
loaded.  The name it returns is the authoritative `load-history' key, not
the caller's spelling, so `function-history' comparisons and the entry's
removal address the record the session actually has."
  (let ((found (file-loadhist-lookup file)))
    (cond ((and (consp found) (stringp (car found))) found)
          (found (let ((entry nil))
                   (dolist (e load-history entry)
                     (when (equal (cdr-safe e) found) (setq entry e)))))
          ((and (stringp file) (assoc file load-history))))))

(defun romacs-live-unload--provides (entry)
  "The features ENTRY's file recorded as `provide'd, in load order."
  (cl-loop for item in (cdr entry)
           when (eq (car-safe item) 'provide)
           collect (cdr item)))

(defun romacs-live-unload--owned-elsewhere (name entry)
  "Non-nil when a loaded file other than ENTRY defines the symbol NAME.
`load-history' records a function as `(defun . NAME)' or `(autoload . NAME)'
and a variable as a bare symbol; either makes that file a co-owner of NAME,
whose state unloading ENTRY must not take."
  (cl-some (lambda (e)
             (and (not (eq e entry))
                  (or (memq name (cdr e))
                      (cl-some (lambda (x) (eq (cdr-safe x) name)) (cdr e)))))
           load-history))

(defun romacs-live-unload--hooks (entry keep)
  "Remove ENTRY's non-autoload, non-KEEP functions from hooks and
`auto-mode-alist', as `unload-feature' does before unloading elements."
  (let ((removables (cl-loop for x in (cdr entry)
                             when (and (eq (car-safe x) 'defun)
                                       (not (get (cdr x) 'autoload))
                                       (not (memq (cdr x) keep)))
                             collect (cdr x))))
    (mapatoms
     (lambda (x)
       (when (and (boundp x)
                  (or (and (consp (symbol-value x))
                           (string-match "-hooks?\\'" (symbol-name x)))
                      (memq x unload-feature-special-hooks)))
         (dolist (func removables)
           (remove-hook x func)))))
    (save-current-buffer
      (dolist (buffer (buffer-list))
        (pcase-dolist (`(,sym . ,val) (buffer-local-variables buffer))
          (when (or (and (consp val)
                         (string-match "-hooks?\\'" (symbol-name sym)))
                    (memq sym unload-feature-special-hooks))
            (set-buffer buffer)
            (dolist (func removables)
              (remove-hook sym func t))))))
    (dolist (func removables)
      (setq auto-mode-alist (rassq-delete-all func auto-mode-alist)))))

;;;###autoload
(defun romacs-live-unload-file (file &optional keep)
  "Unload the library loaded as FILE, whether or not it provides a feature.
FILE is the name in `load-history' of the file to unload, the exact name a
store copy loaded under; `romacs-live-unload--entry' resolves a library
name to that record too.  KEEP names functions and variables another
loaded file owns and whose state this must not remove.  Return t when the
entry was unloaded, nil when the session had no entry for FILE.

Standard unloading, in the order `unload-feature' uses: a provided
feature's own `FEATURE-unload-function' runs first and, returning non-nil,
suppresses the rest; otherwise the file's non-autoload functions come off
hooks and `auto-mode-alist', buffers in a mode the file defined fall back to
a predecessor, and each `load-history' element goes through
`loadhist-unload-element' — functions restored from `function-history' or
unbound, variables' timers cancelled, buffer-local values killed, indirect
aliases deleted and default bindings made void, features unprovided.  The
file's `load-history' entry is removed last.

The global `features' and `load-history' are the ones changed: no local
shadow, so a retired file's features really leave `features' and cannot
return through a restart image."
  (let* ((entry (romacs-live-unload--entry file))
         (name (and entry (car entry)))
         (definitions (and entry (copy-tree entry))))
    (unless entry
      (user-error "%s is not a currently loaded file" file))
    (let ((unload-function-defs-list definitions)
          (loadhist-unload-filename name)
          (provides (romacs-live-unload--provides entry))
          (handled nil))
      (dolist (feature provides)
        (let ((unload-function (intern-soft (concat (symbol-name feature) "-unload-function"))))
          (when (and unload-function (fboundp unload-function) (funcall unload-function))
            (setq handled t))))
      (unless handled
        (romacs-live-unload--hooks entry keep)
        (unload--set-major-mode)
        (dolist (x (cdr definitions))
          (cond
           ((and (consp x) (memq (car-safe x) '(defun autoload))
                 (or (memq (cdr x) keep) (romacs-live-unload--owned-elsewhere (cdr x) entry)))
            nil)
           ((and (symbolp x) (memq x keep)) nil)
           (t (loadhist-unload-element x))))
        (setq load-history (delq entry load-history))))
    t))

(provide 'romacs-live-unload)
;;; romacs-live-unload.el ends here
