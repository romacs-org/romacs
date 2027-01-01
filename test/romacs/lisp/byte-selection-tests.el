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
(require 'org)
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
  (byte-selection-tests--with 'loop
    (set-buffer-multibyte t)
    (local-set-key "q" #'byte-selection-tests--alias)
    (execute-kbd-macro "q")
    (should (equal (buffer-string) "aqz")))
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

(defalias 'byte-selection-tests--own-alias #'self-insert-command)
(put 'byte-selection-tests--own-alias 'delete-selection t)

(ert-deftest byte-selection-alias-with-a-policy-of-its-own ()
  "An alias that says itself to delete the selection still checks first.
A policy function that supersedes the command deletes, and inserts nothing."
  (dolist (policy '(hook loop))
    (byte-selection-tests--with policy
      (local-set-key [233] #'byte-selection-tests--own-alias)
      (byte-selection-tests--should-refuse [233])))
  (let ((calls 0))
    (cl-letf (((get 'byte-selection-tests--own-alias 'delete-selection)
               (lambda () (cl-incf calls) 'supersede)))
      (byte-selection-tests--with 'hook
        (local-set-key "q" #'byte-selection-tests--own-alias)
        (execute-kbd-macro "q")
        (should (equal (byte-selection-tests--bytes) '(?a ?z)))
        (should (= calls 1))))))

(ert-deftest byte-selection-replacement-expands-no-abbrev ()
  "No abbrev before the selection expands, whose text could be refused."
  (let ((table (make-abbrev-table)))
    (define-abbrev table "wd" "α")
    (byte-selection-tests--with 'hook
      (erase-buffer)
      (insert "wd" (unibyte-string 206 177) "z")
      (goto-char 5)
      (push-mark 3 t t)
      (setq-local local-abbrev-table table abbrev-mode t)
      (execute-kbd-macro " ")
      (should (equal (buffer-string) "wd z"))
      (should abbrev-mode))))

(defmacro byte-selection-tests--in-org (policy kills &rest body)
  "Run BODY under POLICY in an Org byte buffer with a selection and KILLS."
  (declare (indent 2) (debug t))
  `(let* ((kill-ring ,kills)
          (kill-ring-yank-pointer kill-ring)
          (interprogram-paste-function nil)
          (interprogram-cut-function nil)
          (org-mode-hook nil)
          (org-inhibit-startup t))
     (byte-selection-tests--with ,policy
       (org-mode)
       (goto-char 5)
       (push-mark 2 t t)
       (setq buffer-undo-list nil)
       ,@body)))

(ert-deftest byte-selection-org-checks-what-it-forwards ()
  "Org's own typing and yanking commands refuse before they delete."
  (dolist (policy '(hook loop))
    (dolist (keys '([233] [?\C-u ?2 233] [?\C-y] [?\C-u ?\C-y]))
      (ert-info ((format "%s %S" policy keys))
        (byte-selection-tests--in-org policy (list "α")
          (should (eq (key-binding [?\C-y]) 'org-yank))
          (should (eq (key-binding [233]) 'org-self-insert-command))
          (let ((before (byte-selection-tests--state)))
            (should-error (execute-kbd-macro keys))
            (should (equal (byte-selection-tests--state) before)))))))
  (dolist (case '(("x" . "axz") ([?\C-u ?2 ?x] . "axxz") ([?\C-y] . "a* kz")))
    (byte-selection-tests--in-org 'hook (list "* k")
      (execute-kbd-macro (car case))
      (should (equal (buffer-string) (cdr case)))))
  ;; Orgtbl mode binds its command in a map that it leaves for the next one.
  (byte-selection-tests--with 'hook
    (setq-local orgtbl-mode t
                minor-mode-overriding-map-alist
                '((orgtbl-mode keymap (945 . orgtbl-self-insert-command)
                                       (remap keymap (self-insert-command . orgtbl-self-insert-command)))))
    (should (eq (key-binding "x") 'orgtbl-self-insert-command))
    ;; The next command may be an electric one of the mode.
    (dolist (insert (list (lambda () (self-insert-command 1)) (lambda () (funcall 'insert "α"))))
      (local-set-key [945] (lambda () (interactive) (funcall insert)))
      (should (eq (key-binding [945]) 'orgtbl-self-insert-command))
      (let ((before (byte-selection-tests--state)))
        (should-error (execute-kbd-macro [945]))
        (should (equal (byte-selection-tests--state) before))))
    (byte-selection-tests--should-refuse [233])))

(ert-deftest byte-selection-is-for-its-command-alone ()
  "What runs to read an argument inserts at point and replaces nothing."
  (byte-selection-tests--with 'hook
    (local-set-key "q" #'insert-register)
    (let ((register-alist '((?r . "α"))))
      (cl-letf (((symbol-function 'register-read-with-preview)
                 (lambda (&rest _) (insert-char ?!) (self-insert-command 1 ??) ?r)))
        (should-error (execute-kbd-macro "q"))))
    (should (equal (byte-selection-tests--bytes) '(?a 206 177 255 ?! ?? ?z))))
  (byte-selection-tests--with 'hook
    (cl-letf (((symbol-function 'read-char-by-name)
               (lambda (&rest _) (insert-char ?!) ?A)))
      (should-error (execute-kbd-macro [?\C-x ?8 return]) :type 'user-error))
    (should (equal (byte-selection-tests--bytes) '(?a 206 177 255 ?! ?z)))))

(ert-deftest byte-selection-insert-char-runs-its-advice-once ()
  "Advice on insert-char runs once, whether or not it replaces the selection."
  (let* ((calls nil) (advice (lambda (&rest args) (push args calls))))
    (advice-add 'insert-char :before advice)
    (unwind-protect
        (dolist (case '((t . "aAz") (nil . "a\316\261\377Az")))
          (byte-selection-tests--with 'hook
            (setq mark-active (car case) calls nil)
            (execute-kbd-macro [?\C-x ?8 return ?4 ?1 return])
            (should (equal (byte-selection-tests--bytes) (append (cdr case) nil)))
            (should (equal calls '((?A 1 t))))))
      (advice-remove 'insert-char advice))))

(ert-deftest byte-selection-org-keeps-a-heading-before-a-refused-tree ()
  "The stars that say a tree's level stay when the tree is refused.
So they do whether or not the selection was left to the command."
  (let ((org-yank-adjusted-subtrees t))
    (dolist (policy '(hook loop))
      (dolist (org-yank-folded-subtrees '(nil t))
        (byte-selection-tests--in-org policy (list "* α\n")
          (erase-buffer)
          (insert "* a\n**\n" (unibyte-string 206 177))
          (local-set-key "p" #'org-paste-subtree)
          (dolist (keys '([?\C-y] "p"))
            (ert-info ((format "%s %s %S" policy org-yank-folded-subtrees keys))
              (goto-char 7)
              (push-mark 5 t t)
              (setq buffer-undo-list nil)
              (let ((before (byte-selection-tests--state)))
                (should-error (execute-kbd-macro keys))
                (should (equal (byte-selection-tests--state) before))))))))))

(ert-deftest byte-selection-org-keeps-a-table-before-a-refused-character ()
  "No field of a table is blanked or shortened for a refused character.
So it is even where Org is told to ignore the region."
  (dolist (policy '(hook loop))
    (dolist (command '(org-self-insert-command orgtbl-self-insert-command))
      (dolist (ignore '(nil t))
        (ert-info ((format "%s %s %s" policy command ignore))
          (byte-selection-tests--in-org policy nil
            (erase-buffer)
            (insert "| a   |\n" (unibyte-string 206 177))
            (goto-char 4)
            (push-mark 3 t t)
            (setq-local orgtbl-mode t
                        minor-mode-overriding-map-alist
                        `((orgtbl-mode keymap (945 . ,command))))
            (setq buffer-undo-list nil)
            (let ((before (byte-selection-tests--state))
                  (org-ignore-region ignore)
                  (org-table-auto-blank-field t))
              ;; What `last-command' is then, after which Org blanks a field.
              (setq this-command 'org-cycle)
              (should-error (execute-kbd-macro [945]))
              (should (equal (byte-selection-tests--state) before)))))))))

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

(ert-deftest byte-selection-yank-in-text-reads-each-handler-in-turn ()
  "In a text buffer the first handler can change the next one on the kill."
  (let ((kill-ring nil)
        (kill-ring-yank-pointer nil)
        (interprogram-cut-function nil)
        (interprogram-paste-function nil)
        (last-command nil))
    (with-temp-buffer
      (should enable-multibyte-characters)
      (insert (byte-selection-tests--handled
               "a" (lambda (_)
                     (put-text-property 1 2 'yank-handler '(insert "LATE") (car kill-ring))
                     (insert "FIRST")))
              (byte-selection-tests--handled "b" #'insert "OLD"))
      (kill-region 1 3)
      (yank)
      (should (equal (buffer-string) "FIRSTLATE")))))

(ert-deftest byte-selection-yank-is-refused-first ()
  "A kill that bytes cannot hold changes neither the buffer nor the kill ring.
Nor does one whose handler inserts what nobody can check."
  (dolist (kill (list "α" (concat "ok" (byte-selection-tests--handled "é" nil nil t))
                      (byte-selection-tests--handled "ok" nil "α")))
    (dolist (command '(yank clipboard-yank yank-from-kill-ring))
      (ert-info ((format "%s %S" command kill))
        (byte-selection-tests--with-kills (list kill "old")
          (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) kill)))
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
  ;; New clipboard text goes in even if it is the same as that selection.
  (dolist (case '((nil . "old") (t . "\316\261\377")))
    (byte-selection-tests--with-kills (list (unibyte-string 206 177 255) "old")
      (let ((mouse-last-region-beg 2)
            (mouse-last-region-end 5)
            (mouse-last-region-tick (buffer-modified-tick))
            (kill-do-not-save-duplicates t))
        (when (car case)
          (setq interprogram-paste-function (lambda () (copy-sequence (car kill-ring)))))
        (execute-kbd-macro [?\C-y]))
      (should (equal (byte-selection-tests--bytes) `(?a ,@(append (cdr case) nil) ?z)))
      (should (equal (car kill-ring-yank-pointer) (cdr case)))
      (should (= (length kill-ring) 2)))))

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

(ert-deftest byte-selection-yank-checks-for-the-buffer-it-goes-to ()
  "A transform that selects a text buffer does not have its text go unchecked."
  (with-temp-buffer
    (let ((other (current-buffer)))
      (byte-selection-tests--with-kills (list "ok")
        (setq yank-transform-functions (list (lambda (_) (set-buffer other) "α")))
        (byte-selection-tests--should-refuse [?\C-y]))
      (byte-selection-tests--with-kills (list "ok")
        (setq yank-transform-functions (list (lambda (string) (set-buffer other) string)))
        (execute-kbd-macro [?\C-y])
        (should (equal (buffer-string) "aokz")))
      (should (= (buffer-size other) 0)))))

(ert-deftest byte-selection-refused-clipboard-text-goes-in-text ()
  "Refused clipboard text, which is read once, can still go in a text buffer."
  (dolist (command '(yank clipboard-yank))
    (byte-selection-tests--with-kills (list "QQ" "old")
      (let ((texts (list "α")) (undo #'ignore))
        (setq interprogram-paste-function (lambda () (pop texts))
              kill-ring-yank-pointer (cdr kill-ring)
              yank-undo-function undo)
        (local-set-key "q" command)
        (let ((before (byte-selection-tests--state)))
          (should-error (execute-kbd-macro "q"))
          (should (equal (byte-selection-tests--state) before))
          (should (eq yank-undo-function undo)))
        (with-temp-buffer
          (yank)
          (should (equal (buffer-string) "α")))))))

(ert-deftest byte-selection-picked-kill-is-refused-first ()
  "A picked kill that bytes cannot hold is refused before the selection goes.
The next pick replaces it, and no kill has lost its properties."
  (dolist (command '(yank-from-kill-ring yank-pop))
    (let ((picked "α") (texts (list "α")) (undo #'ignore))
      (byte-selection-tests--with-kills (list "QQ" (propertize "old" 'button t))
        (setq interprogram-paste-function
              (lambda ()
                (with-temp-buffer (insert-for-yank "elsewhere"))
                (pop texts))
              yank-undo-function undo)
        (local-set-key "q" command)
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (_prompt table &rest _)
                     (should (member "α" (all-completions "" table)))
                     (copy-sequence picked))))
          (let ((before (byte-selection-tests--state)))
            (should-error (execute-kbd-macro "q"))
            (should (equal (byte-selection-tests--state) before))
            (should (eq yank-undo-function undo)))
          (with-temp-buffer
            (yank)
            (should (equal (buffer-string) "α")))
          (setq picked "old" this-command nil)
          (execute-kbd-macro "q")
          (should (equal (buffer-string) "aoldz"))
          (should (equal (car kill-ring-yank-pointer) "old"))
          (should (get-text-property 0 'button (nth 2 kill-ring))))))))

(ert-deftest byte-selection-picks-from-a-full-kill-ring ()
  "New clipboard text on a full kill ring drops the oldest kill, not offered.
Neither a refusal nor a pick then makes another kill, or sets the clipboard."
  (let ((texts (list "α")) (offered nil) (cuts nil) (pick #'car))
    (byte-selection-tests--with-kills (list "QQ" "old")
      (let ((kill-ring-max 2))
        (setq interprogram-paste-function (lambda () (pop texts))
              interprogram-cut-function (lambda (text) (push text cuts)))
        (local-set-key "q" #'yank-from-kill-ring)
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (_prompt table &rest _)
                     (setq offered (all-completions "" table))
                     (copy-sequence (funcall pick offered)))))
          (let ((before (byte-selection-tests--state)))
            (should-error (execute-kbd-macro "q"))
            (should (equal (byte-selection-tests--state) before)))
          (should (equal offered '("α" "QQ")))
          (should (equal kill-ring '("α" "QQ")))
          (setq texts (list "β") pick (lambda (kills) (car (last kills))))
          (should-error (execute-kbd-macro "q"))
          (should (equal kill-ring '("β" "α")))
          (setq texts (list "new") pick #'car)
          (execute-kbd-macro "q"))
        (should (equal (buffer-string) "anewz"))
        (should (equal kill-ring '("new" "β")))
        (should (eq kill-ring-yank-pointer kill-ring))
        (should-not cuts)))))

(ert-deftest byte-selection-yank-makes-what-it-inserted-current ()
  "The kill ring turns to the kill that was inserted, and only then."
  (dolist (keys '([?\C-u ?2 ?\C-y] [?\C-u ?1 ?\C-y]))
    (byte-selection-tests--with-kills (list "QQ" "old")
      (setq yank-transform-functions
            (list (lambda (string) (kill-new "newer") string)))
      (execute-kbd-macro keys)
      (should (equal (buffer-substring 2 (1- (point-max))) (car kill-ring-yank-pointer)))
      (should (equal kill-ring '("newer" "QQ" "old")))))
  (byte-selection-tests--with-kills (list "QQ" "old")
    (setq yank-transform-functions
          (list (lambda (string) (setcar (cdr kill-ring) "changed") string)))
    (let ((before (byte-selection-tests--state)))
      (should-error (execute-kbd-macro [?\C-u ?2 ?\C-y]) :type 'user-error)
      (should (equal (byte-selection-tests--state) before))))
  (byte-selection-tests--with-kills (list "QQ" "old")
    (let ((inhibit-modification-hooks t) (pointer kill-ring-yank-pointer))
      (put-text-property 3 4 'read-only t)
      (should-error (execute-kbd-macro [?\C-u ?2 ?\C-y]) :type 'text-read-only)
      (should (equal (byte-selection-tests--bytes) '(?a 206 177 255 ?z)))
      (should (eq kill-ring-yank-pointer pointer)))))

(ert-deftest byte-selection-yank-keeps-its-signature ()
  "Advice for the arguments yank has always had works, in text and in bytes."
  (let* ((calls nil)
         (advice (lambda (yank &optional arg) (push arg calls) (funcall yank arg))))
    (advice-add 'yank :around advice)
    (unwind-protect
        (progn
          (byte-selection-tests--with-kills (list "QQ")
            (execute-kbd-macro [?\C-y])
            (should (equal (buffer-string) "aQQz")))
          (byte-selection-tests--with-kills (list "QQ")
            (set-buffer-multibyte t)
            (setq mark-active nil)
            (let ((command-history nil))
              (execute-kbd-macro [?\C-y])
              (call-interactively 'yank t)
              (should (equal command-history '((yank nil))))))
          (should (equal calls '(nil nil nil))))
      (advice-remove 'yank advice)))
  (should (equal (mapcar #'func-arity
                         '(quoted-insert yank-pop yank-from-kill-ring clipboard-yank insert-register))
                 '((1 . 1) (0 . 1) (1 . 2) (0 . 0) (1 . 2)))))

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

(ert-deftest byte-selection-yank-pop-undoes-the-yank-before-it ()
  "A yank that a transform makes elsewhere does not take the place of the last.
A rectangle is then still taken back line by line, or kept if refused."
  (dolist (case '(("old" [?\M-y]) ("α" [?\M-y]) ("old" [?\C-u ?0 ?\M-y]) ("α" [?\C-u ?0 ?\M-y])))
    (byte-selection-tests--with-kills
        (list (byte-selection-tests--rectangle "ab" "cd") (car case))
      (erase-buffer)
      (insert "12\n34")
      (goto-char 2)
      (setq mark-active nil)
      (execute-kbd-macro [?\C-y])
      (should (equal (buffer-string) "1ab2\n3cd4"))
      (undo-boundary)
      (let* ((undo yank-undo-function)
             (elsewhere (lambda (string)
                          (let ((yank-transform-functions nil))
                            (with-temp-buffer (insert-for-yank "elsewhere")))
                          string)))
        ;; With 0 it is the clipboard that is read, and that yanks.
        (if (eq (aref (cadr case) 0) ?\M-y)
            (setq yank-transform-functions (list elsewhere))
          (setq interprogram-paste-function (lambda () (funcall elsewhere (car case)))))
        (setq this-command 'yank)
        (condition-case nil (execute-kbd-macro (cadr case)) (error nil))
        (if (equal (car case) "old")
            (should (equal (buffer-string) "1old2\n34"))
          (should (equal (buffer-string) "1ab2\n3cd4"))
          (should (eq yank-undo-function undo)))))))

(ert-deftest byte-selection-rectangle-with-text-after-it ()
  "A rectangle and text in one kill replace nothing, as M-y could not undo them.
They still go in beside the bytes, which M-y then leaves alone."
  (let ((kill (concat (byte-selection-tests--rectangle "ab" "cd") "!")))
    (byte-selection-tests--with-kills (list kill "old")
      (let ((before (byte-selection-tests--state)))
        (should-error (execute-kbd-macro [?\C-y]) :type 'user-error)
        (should (equal (byte-selection-tests--state) before)))
      (erase-buffer)
      (insert "12\n34")
      (goto-char 2)
      (setq mark-active nil)
      (execute-kbd-macro [?\C-y])
      (should (equal (buffer-string) "1ab2\n3cd!4"))
      (let ((pointer kill-ring-yank-pointer))
        (dotimes (_ 2)
          (setq this-command 'yank)
          (should-error (execute-kbd-macro [?\M-y]) :type 'user-error))
        (should (equal (buffer-string) "1ab2\n3cd!4"))
        (should (eq kill-ring-yank-pointer pointer))))))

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
