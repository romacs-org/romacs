;;; byte-selection-tests.el --- Replacing a selection of bytes  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; A byte buffer refuses text it cannot hold.  A command that would put some
;; in place of the selection must refuse before it deletes anything.  Each
;; case is typed through the command loop.

;;; Code:

(require 'ert)
(require 'delsel)
(require 'menu-bar)
(unless (fboundp 'romacs-delete-selection-before-command)
  (load "romacs-editing"))

(defvar byte-selection-tests--changes nil
  "How often `before-change-functions' ran since the keys were typed.")

(defun byte-selection-tests--call-policy (policy function)
  "Call FUNCTION under POLICY: `hook' is delsel.el's, `loop' romacs-editing.el's."
  (let ((property (get 'self-insert-command 'delete-selection))
        (delete-selection-mode t)
        (transient-mark-mode t)
        (pre-command-hook (and (eq policy 'hook) '(delete-selection-pre-hook))))
    (unwind-protect
        (progn
          (put 'self-insert-command 'delete-selection
               (if (eq policy 'hook) 'delete-selection-uses-region-p t))
          (funcall function))
      (put 'self-insert-command 'delete-selection property))))

(defun byte-selection-tests--call-selected (function)
  "Call FUNCTION in a byte buffer with the middle three of five bytes selected."
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (set-buffer-multibyte nil)
      (insert (unibyte-string ?a 206 177 255 ?z))
      (put-text-property 3 4 'byte-selection 7)
      (overlay-put (make-overlay 2 4) 'evaporate t)
      (setq buffer-undo-list nil)
      (set-buffer-modified-p nil)
      (use-local-map (make-sparse-keymap))
      (goto-char 5)
      (set-mark 2)
      (setq last-command nil byte-selection-tests--changes 0)
      (add-hook 'before-change-functions
                (lambda (_beg _end) (cl-incf byte-selection-tests--changes)) nil t)
      (funcall function))))

(defmacro byte-selection-tests--with (policy &rest body)
  "Run BODY under POLICY in a byte buffer with a selection."
  (declare (indent 1) (debug t))
  `(byte-selection-tests--call-policy
    ,policy (lambda () (byte-selection-tests--call-selected (lambda () ,@body)))))

(defun byte-selection-tests--state ()
  "Everything that a refusal must leave as it was."
  (list (buffer-string) (point) (mark t) mark-active mark-ring
        (buffer-modified-tick) buffer-undo-list
        (get-text-property 3 'byte-selection)
        (mapcar (lambda (overlay) (cons (overlay-start overlay) (overlay-end overlay)))
                (overlays-in 1 (point-max)))
        byte-selection-tests--changes
        (copy-sequence pre-command-hook)))

(defun byte-selection-tests--bytes ()
  "The bytes of the current buffer, as a list."
  (append (buffer-string) nil))

(defun byte-selection-tests--should-refuse (keys)
  "Check that KEYS are refused and change nothing, and that x then replaces."
  (let* ((before (byte-selection-tests--state))
         (message (cadr (should-error (execute-kbd-macro keys)))))
    (should (string-search "encode-coding-string" message))
    (should (equal (byte-selection-tests--state) before)))
  (setq overwrite-mode nil abbrev-mode nil)
  (setq-local translation-table-for-input nil)
  (execute-kbd-macro "x")
  (should (equal (byte-selection-tests--bytes) '(?a ?x ?z))))

(defun byte-selection-tests--translate (from to)
  "Have typed FROM mean TO in this buffer."
  (let ((table (make-char-table 'translation-table)))
    (aset table from to)
    (setq-local translation-table-for-input table)))

(ert-deftest byte-selection-typed-text-is-refused-first ()
  "Typed text that bytes cannot hold leaves the selection and all else alone."
  (dolist (policy '(hook loop))
    (dolist (case `(([233]) ([945]) ([?\C-u ?2 233])
                    ([945] ,(lambda () (setq overwrite-mode 'overwrite-mode-textual)))
                    ([233] ,(lambda () (setq buffer-undo-list t)))
                    ([945] ,(lambda () (setq abbrev-mode t)))
                    ([?q] ,(lambda () (byte-selection-tests--translate ?q 945)))
                    ([?\C-q 233])
                    ([?\C-q ?1 ?6 ?6 ?1 ?\r])
                    ([?\C-q 233] ,(lambda () (setq overwrite-mode 'overwrite-mode-binary)))
                    ([?\C-x ?8 return ?E ?9 return])))
      (ert-info ((format "%s %S" policy case))
        (byte-selection-tests--with policy
          (when (cadr case) (funcall (cadr case)))
          (byte-selection-tests--should-refuse (car case)))))))

(ert-deftest byte-selection-typed-bytes-replace-it ()
  "ASCII and bytes named by number replace the selection and no more."
  (dolist (case `(([?x] ?x) ([?\C-u ?2 ?x] ?x ?x)
                  ([?\C-q ?3 ?5 ?1 ?\r] 233) ([?\C-q ?b] ?b)
                  ([?\C-x ?8 return ?4 ?1 return] ?A)))
    (dolist (overwrite '(nil overwrite-mode-textual overwrite-mode-binary))
      (ert-info ((format "%s %S" overwrite case))
        (byte-selection-tests--with 'hook
          (unless (and (eq overwrite 'overwrite-mode-textual) (eq (aref (car case) 0) ?\C-q))
            (setq overwrite-mode overwrite)
            (execute-kbd-macro (car case))
            (should (equal (byte-selection-tests--bytes)
                           `(?a ,@(cdr case) ?z)))))))))

(defalias 'byte-selection-tests--alias #'self-insert-command)

(ert-deftest byte-selection-follows-the-policy-of-the-command ()
  "An alias replaces the selection, a command that inserts for another does not.
Nor does one that the electric functions keep the selection for."
  (byte-selection-tests--with 'hook
    (local-set-key "q" #'byte-selection-tests--alias)
    (execute-kbd-macro "q")
    (should (equal (byte-selection-tests--bytes) '(?a ?q ?z))))
  (dolist (case (list (cons (lambda () (interactive) (self-insert-command 1 233)) 233)
                      (cons (lambda () (interactive) (call-interactively 'self-insert-command)) ?q)))
    (byte-selection-tests--with 'hook
      (local-set-key "q" (car case))
      (execute-kbd-macro "q")
      (should (equal (byte-selection-tests--bytes) (list ?a 206 177 255 (cdr case) ?z)))))
  (byte-selection-tests--with 'hook
    (let* ((calls 0)
           (self-insert-uses-region-functions (list (lambda () (cl-incf calls)))))
      (execute-kbd-macro "q")
      (should (= calls 1))
      (should (equal (byte-selection-tests--bytes) '(?a 206 177 255 ?q ?z))))))

(ert-deftest byte-selection-survives-an-edit-made-meanwhile ()
  "A selection that changed while the character was read is not replaced."
  (byte-selection-tests--with 'hook
    (let ((buffer (current-buffer)))
      (cl-letf (((symbol-function 'read-char-by-name)
                 (lambda (&rest _)
                   (with-current-buffer buffer (save-excursion (goto-char 3) (insert "!")))
                   ?A)))
        (should-error (execute-kbd-macro [?\C-x ?8 return]) :type 'user-error))
      (should (equal (byte-selection-tests--bytes) '(?a 206 ?! 177 255 ?z))))))

(provide 'byte-selection-tests)
;;; byte-selection-tests.el ends here
