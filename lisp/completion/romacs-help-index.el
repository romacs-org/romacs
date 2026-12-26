;;; romacs-help-index.el --- An index of the definitions help does not see yet  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Help's completion (romacs-help-completion.el) loads no file, so a
;; definition in a library not loaded yet is no symbol it can list.  This
;; index names them: every definition of the libraries
;; `definition-prefixes' names, by kind, read from their sources without
;; loading them.  A worker VM makes it (`romacs-help-index-pieces'), so the
;; main VM never waits: the first help listing asks for it
;; (`romacs-help-index-request') and lists without it until it arrives, as
;; text the main VM reads in short steps (`romacs-help-index--take'): the
;; same index sent as one frozen table took it 56 to 90 ms to decode, all
;; at once.
;; The worker keeps it in a file under the user's cache directory, keyed
;; by each source's name, size and modification time, and reads it from
;; there while no source changed; a library registered since, or a
;; `load-path' that finds a source elsewhere, asks for it again.

;;; Code:

(declare-function xdg-cache-home "xdg" ())
(declare-function isolate-spawn "isolate" (function &rest args))
(declare-function isolate-on-done "isolate" (future callback))
(declare-function isolate-await "isolate" (future &optional timeout))
(declare-function isolate-main-p "isolate" ())

;;;; Reading definitions (in the worker)

(defconst romacs-help-index--file (or load-file-name buffer-file-name)
  "This file, whose code makes the index: a cache another made is stale.")

(defconst romacs-help-index--definition
  "^(\\(\\(?:cl-\\)?def[^ \t\n]+\\)[ \t\n]+['(]*\\([^' ()\"\n]+\\)[\n \t]"
  "A top-level definition's form and name, as loaddefs-gen.el finds them
for prefixes, and also `cl-' definers.")

(defconst romacs-help-index--kinds
  '(("defun" function) ("defmacro" function) ("defsubst" function) ("define-inline" function)
    ("defalias" function) ("cl-defun" function) ("cl-defmacro" function) ("cl-defsubst" function)
    ("cl-defgeneric" function) ("cl-defmethod" function)
    ("define-derived-mode" function command) ("define-generic-mode" function command)
    ("define-compilation-mode" function command) ("define-skeleton" function command)
    ("transient-define-prefix" function command)
    ("define-minor-mode" function command variable)
    ("define-globalized-minor-mode" function command variable)
    ("defvar" variable) ("defcustom" variable) ("defconst" variable) ("defvar-local" variable)
    ("defvaralias" variable) ("defvar-keymap" variable) ("defface" face))
  "What a definer defines its name as.  Other definers are not indexed.")

(defconst romacs-help-index--maybe-command '("defun" "cl-defun")
  "Definers whose definition is a command when its body is interactive.")

(defun romacs-help-index--shorthands ()
  "The `read-symbol-shorthands' of the source in this buffer, longest
shorthand first, as its Local Variables give them."
  (save-excursion
    (goto-char (point-max))
    (when (and (search-backward "Local Variables:" (max (point-min) (- (point-max) 3000)) t)
               (re-search-forward "read-symbol-shorthands: *" nil t))
      (let ((shorthands (ignore-errors (read (current-buffer)))))
        (sort (seq-filter (lambda (s) (and (stringp (car-safe s)) (stringp (cdr-safe s)))) shorthands)
              (lambda (a b) (> (length (car a)) (length (car b)))))))))

(defun romacs-help-index--name (name shorthands)
  "NAME as the reader interns it under SHORTHANDS, decoded as UTF-8."
  (let ((name (if (string-match-p "[^[:ascii:]]" name) (decode-coding-string name 'utf-8) name)))
    (if-let* ((shorthand (seq-find (lambda (s) (string-prefix-p (car s) name)) shorthands)))
        (concat (cdr shorthand) (substring name (length (car shorthand))))
      name)))

(defun romacs-help-index--interactive-p (start)
  "Whether the definition at START has an interactive spec of its own:
its body's first form after the docstring and declarations.  Walked as
text, so nothing is interned; only where an interactive form appears
before the next top-level form."
  (save-excursion
    (let ((end (save-excursion (if (re-search-forward "^(" nil t) (point) (point-max)))))
      (and (re-search-forward "(interactive\\_>" end t)
           (with-syntax-table emacs-lisp-mode-syntax-table
             (ignore-errors
               (goto-char start)
               (down-list 1)
               (forward-sexp 3)              ; The definer, the name, the arguments.
               (forward-comment (buffer-size))
               (when (looking-at "\"")
                 (forward-sexp 1)
                 (forward-comment (buffer-size)))
               (while (looking-at "(declare\\_>")
                 (forward-sexp 1)
                 (forward-comment (buffer-size)))
               (looking-at "(interactive\\_>")))))))

(defun romacs-help-index--scan (library file index)
  "Put LIBRARY's definitions into INDEX, reading its source FILE as bytes.
An entry is ((KIND . LIBRARY) ...), KIND `function', `command',
`variable' or `face'."
  (erase-buffer)
  (insert-file-contents-literally file)
  (let ((shorthands (romacs-help-index--shorthands)))
    (goto-char (point-min))
    (while (re-search-forward romacs-help-index--definition nil t)
      (let* ((definer (match-string-no-properties 1))
             (kinds (cdr (assoc definer romacs-help-index--kinds))))
        (when kinds
          (let* ((name (romacs-help-index--name (match-string-no-properties 2) shorthands))
                 (kinds (if (and (member definer romacs-help-index--maybe-command)
                                 (romacs-help-index--interactive-p (match-beginning 0)))
                            (cons 'command kinds)
                          kinds))
                 (entry (gethash name index)))
            (dolist (kind kinds)
              (unless (assq kind entry) (push (cons kind library) entry)))
            (puthash name entry index)))))))

(defun romacs-help-index--sources (libraries path)
  "An alist of each of LIBRARIES (a list) with the source PATH finds for
it, as `locate-library' finds a `.el' file on `load-path': the first
directory holding it, nil standing for `default-directory'.  Each
directory is listed once; a library named with a directory, as
semantic/analyze, is looked for in each.  A library with no source is
left out."
  (let ((dirs (mapcar (lambda (dir) (if dir (expand-file-name dir) default-directory)) path))
        (top (make-hash-table :test 'equal)) (sources nil))
    (dolist (dir dirs)
      (when (and (stringp dir) (file-directory-p dir))
        (dolist (file (directory-files dir t "\\.el\\'" t))
          (let ((library (file-name-sans-extension (file-name-nondirectory file))))
            (unless (gethash library top) (puthash library file top))))))
    (dolist (library libraries)
      (when-let* ((file (if (not (string-search "/" library)) (gethash library top)
                          (seq-some (lambda (dir)
                                      (let ((file (expand-file-name (concat library ".el") dir)))
                                        (and (file-exists-p file) file)))
                                    dirs))))
        (push (cons library file) sources)))
    (nreverse sources)))

(defun romacs-help-index--key (sources)
  "What SOURCES' index is made of: each source's name, size and
modification time, and this file's, which reads them, digested."
  (secure-hash 'sha256
               (prin1-to-string
                (mapcar (lambda (source)
                          (let ((attributes (file-attributes (cdr source) 'integer)))
                            (list (car source) (cdr source)
                                  (file-attribute-size attributes)
                                  (file-attribute-modification-time attributes))))
                        (cons (cons "romacs-help-index" (file-truename romacs-help-index--file)) sources)))))

(defun romacs-help-index--read-cache (file key)
  "The index FILE holds for KEY, or nil."
  (when (file-readable-p file)
    (ignore-errors
      (with-temp-buffer
        (insert-file-contents file)
        (let ((cached (read (current-buffer))))
          (and (equal (car-safe cached) key) (hash-table-p (cdr cached)) (cdr cached)))))))

(defun romacs-help-index--write-cache (file key index)
  "Keep INDEX for KEY in FILE, replacing it whole."
  (ignore-errors
    (make-directory (file-name-directory file) t)
    (let ((temp (make-temp-file (expand-file-name "help-index-" (file-name-directory file))))
          (print-length nil) (print-level nil) (print-circle nil))
      (with-temp-file temp
        (set-buffer-multibyte t)
        (let ((coding-system-for-write 'utf-8-unix))
          (prin1 (cons key index) (current-buffer))))
      (rename-file temp file t))))

(defun romacs-help-index-build (libraries path cache)
  "The index of LIBRARIES' definitions, their sources found on PATH (a
`load-path'): a hash table from a name to ((KIND . LIBRARY) ...).  Read
from the file CACHE while its key holds, else read from the sources and
kept there.  Runs in a worker (`romacs-help-index-request')."
  (let* ((sources (romacs-help-index--sources libraries path))
         (key (romacs-help-index--key sources)))
    (or (romacs-help-index--read-cache cache key)
        (let ((index (make-hash-table :test 'equal :size 100000)))
          (with-temp-buffer
            (set-buffer-multibyte nil)
            (dolist (source sources)
              (romacs-help-index--scan (car source) (cdr source) index)))
          (romacs-help-index--write-cache cache key index)
          index))))

(defconst romacs-help-index--piece-names 100
  "The most names in one piece of an index (`romacs-help-index-pieces').")

(defun romacs-help-index-pieces (libraries path cache)
  "`romacs-help-index-build's index of LIBRARIES, PATH and CACHE as text:
a list of strings, each a printed ((KIND . LIBRARY) NAME...), which reads
in a fraction of a millisecond.  Runs in a worker."
  (let ((names (make-hash-table :test 'equal)) (pieces nil)
        (print-length nil) (print-level nil))
    (maphash (lambda (name entry)
               (dolist (definition entry) (push name (gethash definition names))))
             (romacs-help-index-build libraries path cache))
    (maphash (lambda (definition names)
               (dolist (some (seq-partition names romacs-help-index--piece-names))
                 (push (prin1-to-string (cons definition some)) pieces)))
             names)
    pieces))

;;;; The index in the main VM

(defvar romacs-help-index nil
  "The index of definitions (`romacs-help-index-build'), once a worker
made it, else nil.")

(defvar romacs-help-index--asked nil
  "Snapshot of (LIBRARIES DIRECTORIES) sent to the latest index worker.")

(defvar romacs-help-index--future nil
  "The job making the index, while it runs.")

(defvar romacs-help-index--taking nil
  "What the latest job made, while it is read: (PIECES . INDEX), the
pieces left (`romacs-help-index-pieces') and the table so far.")

(defvar romacs-help-index--waiting nil
  "Functions to call once the latest job has ended (`romacs-help-index-then').")

(defvar romacs-help-index-last-error nil
  "The last error a job making the index ended with.")

(defun romacs-help-index--libraries ()
  "The libraries `definition-prefixes' names, each once."
  (let ((seen (make-hash-table :test 'equal)) (libraries nil))
    (maphash (lambda (_prefix names)
               (dolist (name names)
                 (unless (gethash name seen) (puthash name t seen) (push name libraries))))
             definition-prefixes)
    libraries))

(defun romacs-help-index--cache-file ()
  "Where the worker keeps the index: under the user's cache directory."
  (require 'xdg)                        ; not at launch, when this file loads
  (expand-file-name "romacs/help-index.eld" (xdg-cache-home)))

(defun romacs-help-index--request-path (path base)
  "Resolve PATH's nil and relative entries against BASE in search order.
Leave absolute names to the worker, avoiding their file name handlers here."
  (mapcar (lambda (dir)
            (cond ((null dir) base)
                  ((string-prefix-p "/" dir) dir)
                  (t (expand-file-name dir base))))
          path))

(defun romacs-help-index--start (libraries dirs)
  "Remember and submit the snapshot of LIBRARIES and DIRS."
  (setq romacs-help-index--asked (list libraries dirs)
        romacs-help-index--taking nil)
  (let ((future (isolate-spawn 'romacs-help-index-pieces libraries dirs
                               (romacs-help-index--cache-file)
                               :name "help-index" :require '(romacs-help-index))))
    (setq romacs-help-index--future future)
    (isolate-on-done future #'romacs-help-index--done)))

(defun romacs-help-index-request ()
  "Have a worker make the index, unless it or a job making it is for the
libraries and `load-path' of now.  Returns at once.  A batch session
makes none."
  (when (and (not noninteractive) (fboundp 'isolate-spawn) (isolate-main-p))
    (condition-case err
        (let ((libraries (romacs-help-index--libraries))
              (dirs (romacs-help-index--request-path load-path default-directory)))
          (unless (equal (list libraries dirs) romacs-help-index--asked)
            (romacs-help-index--start (mapcar #'copy-sequence libraries)
                                      (mapcar #'copy-sequence dirs))))
      (error (setq romacs-help-index-last-error err romacs-help-index--asked nil)))))

(defconst romacs-help-index--step 0.001
  "Seconds of an index's pieces the main VM reads at a time.")

(defun romacs-help-index--take (taking)
  "Read pieces of TAKING (`romacs-help-index--taking') for one step, and
the rest from a timer, so no key waits for more than a step.  The index
is the session's once whole.  A job asked for since ends this.  TAKING is
emptied as it is read: a timer that ran may be kept, its arguments too."
  (if (not (eq taking romacs-help-index--taking))
      (setcar taking nil)
    (condition-case err
        (let ((end (+ (float-time) romacs-help-index--step)) (index (cdr taking))
              ;; A timer runs in the user's buffer, whose shorthands are not the text's.
              (read-symbol-shorthands nil))
          (while (when (car taking)
                   (pcase-let ((`(,definition . ,names) (car (read-from-string (pop (car taking))))))
                     (dolist (name names) (push definition (gethash name index))))
                   (< (float-time) end)))
          (if (car taking)
              (run-at-time 0.01 nil #'romacs-help-index--take taking)
            (setq romacs-help-index index)
            (romacs-help-index--ended)))
      ((error quit) (setcar taking nil) (romacs-help-index--fail err)))))

(defun romacs-help-index--fail (err)
  "The latest job ended with ERR: a later listing asks again."
  (setq romacs-help-index-last-error err romacs-help-index--asked nil)
  (romacs-help-index--ended))

(defun romacs-help-index--ended ()
  "The latest job has ended, its index whole or lost: tell who waits."
  (let ((waiting (nreverse romacs-help-index--waiting)))
    (setq romacs-help-index--taking nil romacs-help-index--waiting nil)
    (dolist (function waiting)
      (with-demoted-errors "Help index: %S" (funcall function)))))

(defun romacs-help-index-then (function)
  "Return the index, or `pending' and call FUNCTION once the job making it
has ended, its index read.  Return nil without a job to wait for, as when
one failed."
  (or romacs-help-index
      (progn (unless romacs-help-index-last-error (romacs-help-index-request))
             (when (or romacs-help-index--future romacs-help-index--taking)
               (push function romacs-help-index--waiting)
               'pending))))

(defun romacs-help-index--done (future)
  "FUTURE, a job making the index, has resolved: take its index."
  (when (eq future romacs-help-index--future)
    (setq romacs-help-index--future nil)
    (condition-case err
        (let ((pieces (isolate-await future 0)))
          (setq romacs-help-index--taking
                (cons pieces (make-hash-table :test 'equal :size (* 20 (length pieces))))))
      ((error quit) (romacs-help-index--fail err)))
    (when romacs-help-index--taking (romacs-help-index--take romacs-help-index--taking))))

(provide 'romacs-help-index)
;;; romacs-help-index.el ends here
