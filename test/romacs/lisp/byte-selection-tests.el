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

;;; Yanking

(defmacro byte-selection-tests--with-kills (kills &rest body)
  "Run BODY with a selection, KILLS in the kill ring and no clipboard."
  (declare (indent 1) (debug t))
  `(let* ((kill-ring ,kills)
          (kill-ring-yank-pointer kill-ring)
          (interprogram-paste-function nil)
          (interprogram-cut-function nil)
          (yank-transform-functions nil)
          (yank-undo-function nil))
     (byte-selection-tests--with 'hook
       (local-set-key [?\C-y] #'yank)
       (local-set-key [?\M-y] #'yank-pop)
       ,@body)))

(defun byte-selection-tests--handled (string &rest handler)
  "STRING with HANDLER as its `yank-handler'."
  (propertize string 'yank-handler handler))

(ert-deftest byte-selection-yank-is-refused-first ()
  "A kill that bytes cannot hold changes neither the buffer nor the kill ring.
Nor does one whose handler inserts what nobody can check."
  (dolist (kill (list "α" (concat "ok" (byte-selection-tests--handled "é" nil nil t))
                      (byte-selection-tests--handled "ok" nil "α")))
    (dolist (command '(yank clipboard-yank yank-from-kill-ring))
      (ert-info ((format "%s %S" command kill))
        (byte-selection-tests--with-kills (list kill "old")
          (cl-letf (((symbol-function 'read-from-kill-ring) (lambda (_) kill)))
            (local-set-key "q" command)
            (let ((pointer kill-ring-yank-pointer))
              (byte-selection-tests--should-refuse "q")
              (should (eq kill-ring-yank-pointer pointer))))))))
  (byte-selection-tests--with-kills
      (list (byte-selection-tests--handled "ok" (lambda (_) (insert "ok"))))
    (let ((before (byte-selection-tests--state)))
      (should-error (execute-kbd-macro [?\C-y]) :type 'user-error)
      (should (equal (byte-selection-tests--state) before)))
    (setq mark-active nil)
    (execute-kbd-macro [?\C-y])
    (should (equal (byte-selection-tests--bytes) '(?a 206 177 255 ?o ?k ?z)))))

(ert-deftest byte-selection-yank-checks-what-it-inserts ()
  "Transforms run once, where the text goes, and their result is checked.
Nothing done to the string after the check is inserted."
  (let (points)
    (byte-selection-tests--with-kills (list "ok")
      (setq yank-transform-functions
            (list (lambda (_) (push (point) points) "é")))
      (byte-selection-tests--should-refuse [?\C-y])
      (should (equal points '(2)))))
  (let ((text (make-string 2 ?k t)))
    (byte-selection-tests--with-kills (list text)
      (add-hook 'before-change-functions (lambda (&rest _) (aset text 0 ?α)) nil t)
      (execute-kbd-macro [?\C-y])
      (should (equal (byte-selection-tests--bytes) '(?a ?k ?k ?z))))))

(ert-deftest byte-selection-yank-replaces-it ()
  "A yank that fits replaces the selection, and a mouse selection not by itself.
It reads the clipboard once."
  (byte-selection-tests--with-kills (list "QQ")
    (execute-kbd-macro [?\C-y])
    (should (equal (byte-selection-tests--bytes) '(?a ?Q ?Q ?z)))
    (should (equal (list (point) (mark t)) '(4 2))))
  (byte-selection-tests--with-kills (list "QQ" "old")
    (let ((reads 0))
      (setq interprogram-paste-function
            (lambda () (when (= (cl-incf reads) 1) (unibyte-string 200 201))))
      (execute-kbd-macro [?\C-y])
      (should (= reads 1))
      (should (equal (byte-selection-tests--bytes) '(?a 200 201 ?z)))
      (should (equal (length kill-ring) 3))))
  (byte-selection-tests--with-kills (list (unibyte-string 206 177 255) "old")
    (let ((mouse-last-region-beg 2)
          (mouse-last-region-end 5)
          (mouse-last-region-tick (buffer-modified-tick)))
      (execute-kbd-macro [?\C-y]))
    (should (equal (byte-selection-tests--bytes) '(?a ?o ?l ?d ?z)))
    (should (equal (car kill-ring-yank-pointer) "old"))))

(ert-deftest byte-selection-yank-stops-at-an-edit-made-meanwhile ()
  "A selection edited while the clipboard is read stays, with the edit.
So do the previous yank and the kill ring, when a transform edits."
  (byte-selection-tests--with-kills (list "QQ")
    (setq interprogram-paste-function
          (lambda () (save-excursion (goto-char 3) (insert "!")) nil))
    (should-error (execute-kbd-macro [?\C-y]) :type 'user-error)
    (should (equal (byte-selection-tests--bytes) '(?a 206 ?! 177 255 ?z))))
  (dolist (keys '([?\C-u ?2 ?\C-y] [?\M-y]))
    (byte-selection-tests--with-kills (list "QQ" "old")
      (setq yank-transform-functions
            (list (lambda (string) (save-excursion (goto-char 3) (insert "!")) string)))
      (let ((pointer kill-ring-yank-pointer))
        (setq this-command 'yank)
        (should-error (execute-kbd-macro keys) :type 'user-error)
        (should (eq kill-ring-yank-pointer pointer)))
      (should (equal (byte-selection-tests--bytes) '(?a 206 ?! 177 255 ?z))))))

(ert-deftest byte-selection-yank-pop-keeps-the-previous-yank ()
  "A refused kill leaves the previous yank, its undo and the kill ring.
The next kill then takes its place, and no clipboard is read."
  (let* ((undone 0)
         (reads 0)
         (undo (lambda (beg end) (cl-incf undone) (delete-region beg end))))
    (byte-selection-tests--with-kills
        (list (byte-selection-tests--handled "ok" nil nil nil undo) "α" "old")
      (setq mark-active nil)
      (execute-kbd-macro [?\C-y])
      (should (equal (byte-selection-tests--bytes) '(?a 206 177 255 ?o ?k ?z)))
      (undo-boundary)
      (setq interprogram-paste-function (lambda () (cl-incf reads) nil))
      (let ((before (byte-selection-tests--state))
            (pointer kill-ring-yank-pointer))
        ;; The macro's command loop takes `last-command' from it.
        (setq this-command 'yank)
        (should-error (execute-kbd-macro [?\M-y]))
        (should (equal (byte-selection-tests--state) before))
        (should (eq kill-ring-yank-pointer pointer))
        (should (eq yank-undo-function undo)))
      (setq this-command 'yank)
      (execute-kbd-macro [?\C-u ?2 ?\M-y])
      (should (equal (byte-selection-tests--bytes) '(?a 206 177 255 ?o ?l ?d ?z)))
      (should (equal (list undone reads (car kill-ring-yank-pointer)) '(1 0 "old"))))))

;;; Rectangles and registers

(require 'rect)
(require 'register)

(defun byte-selection-tests--rectangle (&rest lines)
  "LINES as a kill of `rectangle-mark-mode'."
  (byte-selection-tests--handled (string-join lines "\n")
                                 #'rectangle--insert-for-yank lines t))

(defun byte-selection-tests--register (value)
  "Put VALUE in register r and bind q to insert it, without a prompt."
  (local-set-key "q" #'insert-register)
  (setf (alist-get ?r register-alist) value))

(defmacro byte-selection-tests--with-register (value &rest body)
  "Run BODY with a selection, where q inserts VALUE from a register."
  (declare (indent 1) (debug t))
  `(byte-selection-tests--with-kills nil
     (let ((register-alist nil))
       (cl-letf (((symbol-function 'register-read-with-preview) (lambda (&rest _) ?r)))
         (byte-selection-tests--register ,value)
         ,@body))))

(ert-deftest byte-selection-every-line-of-a-rectangle-is-checked ()
  "Text in a later line of a rectangle is refused before the first goes in."
  (let ((lines (list "ok" (concat "k" (byte-selection-tests--handled "α" nil nil t)))))
    (byte-selection-tests--with-kills
        (list (apply #'byte-selection-tests--rectangle lines))
      (byte-selection-tests--should-refuse [?\C-y]))
    (byte-selection-tests--with-register lines
      (byte-selection-tests--should-refuse "q"))
    (byte-selection-tests--with-kills nil
      (let ((before (byte-selection-tests--state)))
        (should-error (insert-rectangle lines))
        (should-error (rectangle--insert-for-yank lines))
        (should (equal (byte-selection-tests--state) before))))))

(ert-deftest byte-selection-rectangle-replaces-it ()
  "A rectangle that fits replaces the selection, its lines transformed once.
The next kill takes the place of all its lines."
  (let ((seen nil))
    (byte-selection-tests--with-kills
        (list (byte-selection-tests--rectangle "ab" "cd") "old")
      (setq yank-transform-functions
            (list (lambda (string) (push (substring-no-properties string) seen) string)))
      (execute-kbd-macro [?\C-y])
      (should (equal (buffer-string) "aabz\n cd"))
      (should (equal (reverse seen) '("ab\ncd" "ab" "cd")))
      (undo-boundary)
      (setq this-command 'yank)
      (execute-kbd-macro [?\M-y])
      (should (equal (buffer-string) "aoldz"))))
  (byte-selection-tests--with-register (list "ab" "cd")
    (execute-kbd-macro "q")
    (should (equal (buffer-string) "aabz\n cd"))))

(cl-defstruct byte-selection-tests--value)

(cl-defmethod register-val-insert ((_value byte-selection-tests--value))
  (insert "ok"))

(ert-deftest byte-selection-register-is-checked-first ()
  "A register replaces the selection only with what is known to fit."
  (byte-selection-tests--with-register "α"
    (byte-selection-tests--should-refuse "q"))
  (dolist (value (list nil (make-byte-selection-tests--value)))
    (byte-selection-tests--with-register value
      (let ((before (byte-selection-tests--state)))
        (should-error (execute-kbd-macro "q") :type 'user-error)
        (should (equal (byte-selection-tests--state) before)))
      (when value
        (setq mark-active nil)
        (execute-kbd-macro "q")
        (should (equal (byte-selection-tests--bytes) '(?a 206 177 255 ?o ?k ?z))))))
  (dolist (case `((,(unibyte-string 200) 200) ("ok" ?o ?k) (42 ?4 ?2)))
    (byte-selection-tests--with-register (car case)
      (execute-kbd-macro "q")
      (should (equal (byte-selection-tests--bytes) `(?a ,@(cdr case) ?z))))))

(ert-deftest byte-selection-of-a-rectangle-is-replaced-or-kept ()
  "The same holds for the columns that `rectangle-mark-mode' selects."
  (dolist (case '(("α" . "abcd\nefgh") ("XY" . "aXYd\neh")))
    (byte-selection-tests--with-kills (list (car case))
      (erase-buffer)
      (insert "abcd\nefgh")
      (goto-char 9)
      (push-mark 2 t t)
      (rectangle-mark-mode 1)
      (condition-case nil (execute-kbd-macro [?\C-y]) (error nil))
      (should (equal (buffer-string) (cdr case))))))

(provide 'byte-selection-tests)
;;; byte-selection-tests.el ends here
