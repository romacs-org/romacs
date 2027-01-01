;;; romacs-lint-operation.el --- Commands expose their effects -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Follow a command through helpers in its directory, up to an operation.
;; Inside an operation follow other operations too.  A helper's change can
;; break a command in an untouched file, so report paths touching this file.
;; As in romacs-lint-reach, calls through variables are not visible.

;;; Code:

(require 'cl-lib)
(require 'cl-extra)
(require 'romacs-lint-modules)
(require 'romacs-lint-reach)

(defvar romacs-lint-operation-base nil
  "Revision supplying siblings of a file linted in isolation from the base.")

(defun romacs-lint-operation--effect (call)
  "Classify CALL by the effect that a command or operation must account for."
  (let ((fn (car call)))
    (cond
     ((memq fn '(read-string read-from-minibuffer completing-read completing-read-multiple
                 read-file-name read-directory-name read-buffer read-number read-char read-key
                 read-event read-passwd read-regexp read-command read-variable read-symbol
                 y-or-n-p yes-or-no-p read-answer read-multiple-choice)) 'prompt)
     ((memq fn '(insert insert-before-markers insert-buffer-substring insert-file-contents
                 delete-region delete-char delete-backward-char erase-buffer replace-match
                 replace-region-contents replace-buffer-contents kill-region transpose-regions
                 subst-char-in-region)) 'text)
     ((or (memq fn '(vc-ops-run vc-ops-act write-region write-file save-buffer basic-save-buffer with-temp-file
                     append-to-file copy-file rename-file delete-file delete-directory copy-directory
                     make-process start-process start-file-process make-network-process
                     call-process call-process-region process-file shell-command async-shell-command
                     shell-command-to-string process-lines))
          (and (eq fn 'sqlite-execute)
               (let ((sql (nth 2 call)) (case-fold-search t))
                 (or (not (stringp sql))
                     (string-match-p "\\_<\\(insert\\|update\\|delete\\|replace\\)\\_>" sql)))))
      'write))))

(defun romacs-lint-operation--facts (body comment)
  "What BODY calls and does, accounting for an exception in COMMENT."
  (let* ((spec (assq 'operation (cdr (assq 'declare body))))
         (options (member-if #'keywordp (cddr spec)))
         (quiet (string-match-p "SMELL(command-effect):[ \t]*[^ \t\n]" comment))
         (screen (memq 'minibuffer-mode (cddr (assq 'interactive body)))) calls effects)
    (dolist (form body)
      (romacs-lint-reach--scan
       form (lambda (call _)
              (let ((head (car call)) (kind (romacs-lint-operation--effect call)))
                (when (or (memq head '(with-temp-buffer with-work-buffer with-output-to-string))
                          (and (memq head '(let let*))
                               (or (memq 'inhibit-read-only (cadr call))
                                   (assq 'inhibit-read-only (cadr call)))))
                  (setq screen t))
                (if kind (push (cons kind head) effects) (push head calls))))))
    (let ((wait (plist-get options :wait)))
      (list :operation spec :reads (plist-get options :reads) :command (assq 'interactive body)
            :calls (append (if (listp wait) wait (list wait)) calls)
            :effects (delete-dups effects) :quiet quiet :screen screen))))

(defun romacs-lint-operation--index (table types entries text local)
  "Index ENTRIES and TYPES.  Report declaration errors in LOCAL definitions."
  (let ((lines (vconcat (split-string text "\n"))) issues)
    (pcase-dolist (`(,line . ,form) entries)
      (when-let* (((proper-list-p form)) (def (romacs-lint-reach--definition form))
                  (name (car def)) ((symbolp name)))
        (let* ((facts (romacs-lint-operation--facts (cddr def) (romacs-lint-modules-comment line lines)))
               (op (plist-get facts :operation)))
          (puthash name (cons (and local line) facts) table)
          (when op
            (when (and local (or (< line 2) (not (string-match-p "^;;;###autoload[ \t]*$" (aref lines (- line 2))))))
              (push (list line 'warning (format "[operation-autoload] %s: add ;;;###autoload above the defun" name)) issues))
            (cl-loop for arg in (cddr op) while (consp arg) for key = (cons (cadr op) (car arg))
                     for old = (gethash key types)
                     do (when (and local old (not (eq old (cadr arg))))
                          (push (list line 'warning (format "[operation-type] %s: %s %s already has type %s"
                                                            name (car key) (cdr key) old)) issues))
                     do (puthash key (cadr arg) types))))))
    issues))

(defun romacs-lint-operation--check (table name root)
  "Report what NAME, a command or operation with facts ROOT, reaches in TABLE."
  (let ((queue (list (list nil name))) (seen (make-hash-table :test #'equal)) issues
        (op (plist-get root :operation)) (reads (plist-get root :reads)))
    (while queue
      (let* ((step (pop queue)) (path (cdr step)) (head (car path)) (node (gethash head table))
             (facts (cdr node)) (screen (or (car step) (plist-get facts :screen))) (key (cons head (and screen t))))
        (when (and node (not (gethash key seen))
                   (or op (not (or (plist-get facts :operation) (plist-get facts :quiet)))))
          (puthash key t seen)
          (dolist (callee (plist-get facts :calls))
            (when (gethash callee table) (push (cons screen (cons callee path)) queue)))
          (let ((line (cl-some (lambda (fn) (car (gethash fn table))) path)))
            (pcase-dolist (`(,kind . ,effect) (and line (plist-get facts :effects)))
              (when-let* ((rule (cond ((and screen (eq kind 'text)) nil)
                                      ((eq kind 'prompt) (and op "operation-prompt"))
                                      ((plist-get facts :quiet) nil)
                                      (reads "operation-reads") ((not op) "command-effect"))))
                (push (list rule line (reverse (cons effect path))) issues)))))))
    (cl-loop for (rule line path) in issues
             collect (list line 'warning
                           (format "[%s] %s; fix: %s" rule (mapconcat #'symbol-name path " -> ")
                                   (pcase rule
                                     ("command-effect" "declare the change with (declare (operation SUBJECT ...))")
                                     ("operation-reads" "remove the change or :reads")
                                     (_ "ask in interactive and pass the answer")))))))

(defun romacs-lint-operation--siblings (file root)
  "Read FILE's sibling sources under ROOT without loading them.
A merge-base copy lives alone, so ask Git for that directory at the base."
  (let* ((relative (romacs-lint-modules--relative file root))
         (dir (file-name-directory relative))
         (base romacs-lint-operation-base)
         (layout (romacs-lint-modules--layout root))
         (paths (if base
                    (split-string (or (romacs-lint--git root "ls-tree" "-z" "--name-only" base "--" dir)
                                      (error "Cannot list %s at %s" dir base)) "\0" t)
                  (mapcar (lambda (name) (concat dir name))
                          (directory-files (expand-file-name dir root) nil "\\.el\\'")))))
    (setq paths (cl-loop for path in paths
                         when (and (not (equal path relative)) (string-suffix-p ".el" path)
                                   (romacs-lint-modules--own-p path layout))
                         collect path))
    (when paths
      (if base
          (or (apply #'romacs-lint--git root "show" (mapcar (lambda (path) (concat base ":" path)) paths))
              (error "Cannot read %s at %s" dir base))
        (mapconcat (lambda (path) (with-temp-buffer
                                    (insert-file-contents (expand-file-name path root))
                                    (buffer-string)))
                   paths "\n")))))

(defun romacs-lint-operation-findings (entries text file root)
  "Check ENTRIES in TEXT of FILE under ROOT against the operation contract."
  (when (or (romacs-lint-modules-own-file-p file root)
            (cl-some (lambda (entry) (and (eq (car-safe (cdr entry)) 'defun)
                                          (assq 'operation (cdr (assq 'declare (cddddr entry)))))) entries))
    (let ((table (make-hash-table)) (types (make-hash-table :test #'equal)) issues)
      (when-let* ((root) ((romacs-lint-modules--relative file root))
                  (other (romacs-lint-operation--siblings file root)))
        (romacs-lint-operation--index table types (romacs-lint-modules-flatten (car (romacs-lint-read other))) other nil))
      (setq issues (romacs-lint-operation--index table types entries text t))
      (maphash (lambda (name node)
                 (when (or (plist-get (cdr node) :operation) (plist-get (cdr node) :command))
                   (setq issues (nconc (romacs-lint-operation--check table name (cdr node)) issues))))
               table)
      issues)))

(provide 'romacs-lint-operation)
;;; romacs-lint-operation.el ends here
