;;; romacs-byte-visit-tests.el --- Files that are no text are kept byte for byte -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'cl-lib)
(require 'autorevert)
(require 'romacs-remote)
(require 'warm-restart)

(defvar romacs-progress-state)

(defun romacs-byte-visit--put (file bytes &optional time)
  "Make BYTES the contents of FILE, changed at TIME."
  (let ((coding-system-for-write 'no-conversion)
        (tmp (concat file ".ext")))
    (unwind-protect
        (progn
          (write-region bytes nil tmp nil 'silent)
          (rename-file tmp file t))
      (when (file-exists-p tmp) (delete-file tmp))))
  (when time (set-file-times file time)))

(defun romacs-byte-visit--get (file)
  "The bytes of FILE."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (buffer-string)))

(defmacro romacs-byte-visit--with (name bytes coding &rest body)
  "Visit `file', a NAME holding BYTES, with CODING asked for, and run BODY there."
  (declare (indent 3))
  `(let* ((dir (file-name-as-directory (make-temp-file "byte-visit-" t)))
          (file (concat dir ,name))
          (make-backup-files nil) (create-lockfiles nil)
          (buffer (progn (romacs-byte-visit--put file ,bytes)
                         (let ((coding-system-for-read ,coding)) (find-file-noselect file)))))
     (unwind-protect (with-current-buffer buffer ,@body)
       (when (buffer-live-p buffer)
         (with-current-buffer buffer (set-buffer-modified-p nil))
         (kill-buffer buffer))
       (delete-directory dir t))))

(defun romacs-byte-visit--state ()
  "Whether this buffer holds text, its contents, and its coding system's base."
  (list enable-multibyte-characters (buffer-string) (coding-system-base buffer-file-coding-system)))

(defun romacs-byte-visit--save-with (text)
  "Add TEXT at the end, save, and return the bytes of the file."
  (goto-char (point-max))
  (insert text)
  (save-buffer)
  (romacs-byte-visit--get buffer-file-name))

(defun romacs-byte-visit--told (words function)
  "How many messages holding WORDS a call of FUNCTION shows."
  (let ((real (symbol-function 'message)) (told 0))
    (cl-letf (((symbol-function 'message)
               (lambda (format &rest arguments)
                 (when format
                   (let ((text (apply real format arguments)))
                     (when (string-search words text) (cl-incf told))
                     text)))))
      (funcall function))
    told))

;;;; Visiting

(ert-deftest romacs-byte-visit-saves-every-other-byte-as-it-was ()
  (let ((auto-mode-alist nil) (magic-fallback-mode-alist nil) (require-final-newline 'visit-save))
    (pcase-dolist (`(,name ,bytes)
                   '(("nul" "a\0b") ("nul-crlf" "a\0\r\nb\r\n") ("nul.el" ";; \0") ("latin" "caf\351\r\n")
                     ("truncated" "x\316") ("bad-bom" "\357\273\277a\377\n") ("bad-utf-16" "\377\376a\0b")
                     ("latin.xml" "<a>\351</a>\n") ("declared.xml" "<?xml version=\"1.0\"?>\n<a>\351</a>\n")
                     ("bad.el" ";; \351\n(foo)")))
      (ert-info (name)
        (romacs-byte-visit--with name bytes nil
          (should (equal (romacs-byte-visit--state) (list nil bytes 'no-conversion)))
          (should-not (buffer-modified-p))
          (should (equal (romacs-byte-visit--save-with "z") (concat bytes "z"))))))))

(ert-deftest romacs-byte-visit-leaves-text-and-the-asked-coding-alone ()
  (let ((auto-mode-alist nil) (require-final-newline nil))
    (pcase-dolist (`(,bytes ,asked ,text ,coding)
                   '(("\316\261\n" nil "α\n" utf-8-unix)
                     ("\316\261\r\nb\r\n" nil "α\nb\n" utf-8-dos)
                     ("\357\273\277\316\261\0\n" nil "α\0\n" utf-8-with-signature-unix)
                     (";; -*- coding: latin-1 -*-\n\351\n" nil ";; -*- coding: latin-1 -*-\né\n" iso-latin-1-unix)
                     ("caf\351\n" iso-latin-1 "café\n" iso-latin-1-unix)))
      (ert-info ((format "%S %s" bytes asked))
        (romacs-byte-visit--with "f" bytes asked
          (should enable-multibyte-characters)
          (should (equal (buffer-string) text))
          (should (coding-system-equal buffer-file-coding-system coding))
          (should (equal (romacs-byte-visit--save-with "z") (concat bytes "z"))))))
    ;; The cookie is obeyed, though the file breaks it.
    (romacs-byte-visit--with "f" ";; -*- coding: utf-8 -*-\n\351\n" nil
      (should enable-multibyte-characters)
      (should (eq (coding-system-base buffer-file-coding-system) 'utf-8))
      (should (= (char-before (1- (point-max))) #x3fffe9)))))

(ert-deftest romacs-byte-visit-undeclared-xml-is-strict-in-a-visit-only ()
  (let ((auto-mode-alist nil) (magic-fallback-mode-alist nil) (bytes "<?xml version=\"1.0\"?>\n<a/>\n"))
    (dolist (name '("f" "f.xml"))
      (ert-info (name)
        (romacs-byte-visit--with name bytes nil
          (should (eq (coding-system-base buffer-file-coding-system) 'prefer-utf-8))
          ;; A read that is no visit, into an empty buffer and after text.
          (dolist (before '("" "text"))
            (with-temp-buffer
              (insert before)
              (insert-file-contents file)
              (should (eq (coding-system-base last-coding-system-used) 'utf-8))))
          (goto-char (point-min))
          (should (eq (set-auto-coding file (buffer-size)) 'utf-8))
          (should (equal (romacs-byte-visit--save-with "é\n") (concat bytes "\303\251\n")))
          (should (eq (coding-system-base buffer-file-coding-system) 'utf-8)))))))

(ert-deftest romacs-byte-visit-tells-of-bytes-once ()
  (let ((auto-mode-alist nil) (words "shown as bytes") (file (make-temp-file "byte-visit-")))
    (unwind-protect
        (cl-flet ((visits (bytes asked)
                    (romacs-byte-visit--put file bytes)
                    (romacs-byte-visit--told
                     words (lambda () (let ((coding-system-for-read asked)) (kill-buffer (find-file-noselect file)))))))
          (should (= (visits "a\0" nil) 1))
          (should (= (visits "\351" nil) 1))
          (should (= (visits "a\0" 'no-conversion) 0))
          (should (= (visits "plain" nil) 0)))
      (delete-file file))
    (romacs-byte-visit--with "f" "plain\n" nil
      (pcase-dolist (`(,bytes ,time ,times) '(("a\0" 1000 1) ("b\0" 2000 0) ("plain\n" 3000 0) ("\351" 4000 1)))
        (romacs-byte-visit--put file bytes time)
        (should (= (romacs-byte-visit--told words (lambda () (revert-buffer t t))) times))))))

;;;; Reverting

(ert-deftest romacs-byte-visit-can-revert-before-any-library-loads ()
  "Loadup defines what a revert calls, in a batch session too."
  (should (boundp 'revert-buffer-with-fine-grain-max-seconds))
  (dolist (function '(revert-buffer-insert-file-contents--default-function revert-buffer-with-fine-grain
                      romacs-revert-settle-undo romacs-revert-automatically romacs-revert-recorded-coding))
    (should (fboundp function))
    (should-not (autoloadp (symbol-function function)))))

(ert-deftest romacs-byte-visit-reverts-between-text-and-bytes ()
  (let ((auto-mode-alist nil))
    (dolist (revert '(revert-buffer revert-buffer-with-fine-grain))
      (pcase-dolist (`(,before ,asked ,after . ,state)
                     '(("plain\n" nil "a\0\351" nil "a\0\351" no-conversion)
                       ("\316\261\n" nil "caf\351\n" nil "caf\351\n" no-conversion)
                       ("a\0\351" nil "\316\261\r\nb\r\n" t "α\nb\n" utf-8)
                       ("" nil "\0" nil "\0" no-conversion)
                       ("<?xml version=\"1.0\"?>\n" nil "<?xml version=\"1.0\"?>\n\351" nil
                        "<?xml version=\"1.0\"?>\n\351" no-conversion)
                       ;; The cookie that made it Latin-1 is gone.
                       (";; -*- coding: latin-1 -*-\ncaf\351\n" nil "caf\351\n" nil "caf\351\n" no-conversion)
                       ;; Odd-length UTF-16 BOM tails switch to bytes on both revert commands.
                       ("plain\n" nil "\377\376a\0b" nil "\377\376a\0b" no-conversion)
                       ("\377\376a\0" nil "\377\376a\0b" nil "\377\376a\0b" no-conversion)
                       ("plain\n" nil "\376\377\0ab" nil "\376\377\0ab" no-conversion)
                       ("\351\n" iso-latin-1 "\350\n" t "è\n" iso-latin-1)))
        (ert-info ((format "%s %S to %S" revert before after))
          (romacs-byte-visit--with "f" before asked
            (romacs-byte-visit--put file after 1000)
            (funcall revert t t)
            (should (equal (romacs-byte-visit--state) state))
            (should-not (buffer-modified-p))
            (should (verify-visited-file-modtime))))))
    (pcase-dolist (`(,asked ,expected) '((dos undecided-dos) (prefer-utf-8 prefer-utf-8-dos)))
      (romacs-byte-visit--with "esc" "a\e$B$\"\e(Bb\r\n" asked
        (should (eq buffer-file-coding-system expected))
        (should (equal (buffer-string) "a\e$B$\"\e(Bb\n"))))
    (romacs-byte-visit--with "f" "\0" nil
      (romacs-byte-visit--put file "" 1000)
      (revert-buffer t t)
      (should (equal (list enable-multibyte-characters (buffer-string)) '(t ""))))))

(ert-deftest romacs-byte-visit-revert-forgets-a-mark-the-file-lost ()
  (let ((auto-mode-alist nil) (require-final-newline nil))
    (dolist (revert '(revert-buffer revert-buffer-with-fine-grain))
      (ert-info ((symbol-name revert))
        (romacs-byte-visit--with "f" "\357\273\277abc\n" nil
          (should (eq (coding-system-base buffer-file-coding-system) 'utf-8-with-signature))
          (romacs-byte-visit--put file "abc\n" 1000)
          (funcall revert t t)
          (should (equal (romacs-byte-visit--save-with "z") "abc\nz")))))))

(ert-deftest romacs-byte-visit-revert-takes-no-utf-8-past-unicode ()
  "F4 90 80 80 would be U+110000, which a plain read decodes."
  (let ((auto-mode-alist nil) (require-final-newline nil))
    (dolist (revert '(revert-buffer revert-buffer-with-fine-grain))
      (dolist (mark '("" "\357\273\277"))
        (ert-info ((format "%s %S" revert mark))
          (romacs-byte-visit--with "f" (concat mark "a\n") nil
            (should enable-multibyte-characters)
            (let ((bytes (concat mark "a\364\220\200\200\n")))
              (romacs-byte-visit--put file bytes 1000)
              (funcall revert t t)
              (should (equal (romacs-byte-visit--state) (list nil bytes 'no-conversion)))
              (should (equal (romacs-byte-visit--save-with "z") (concat bytes "z"))))))))))

(ert-deftest romacs-byte-visit-revert-keeps-a-literal-visit ()
  (romacs-byte-visit--with "f" "plain\n" nil
    (let ((literal (progn (kill-buffer buffer) (find-file-noselect file nil t))))
      (unwind-protect
          (with-current-buffer literal
            (romacs-byte-visit--put file "\316\261\r\n" 1000)
            (revert-buffer t t)
            (should (equal (romacs-byte-visit--state) '(nil "\316\261\r\n" no-conversion))))
        (kill-buffer literal)))))

(ert-deftest romacs-byte-visit-fine-grain-keeps-markers-of-text-only ()
  (let ((auto-mode-alist nil))
    (romacs-byte-visit--with "f" "one\ntwo\n" nil
      (let ((marker (copy-marker 5)))
        (romacs-byte-visit--put file "zero\none\ntwo\n" 1000)
        (should (revert-buffer-with-fine-grain t t))
        (should (= marker 10))
        (romacs-byte-visit--put file "zero\none\ntwo\0" 2000)
        (should-not (revert-buffer-with-fine-grain t t))
        (should-not enable-multibyte-characters)))
    ;; A file that still names its coding system is no guess.
    (romacs-byte-visit--with "f" ";; -*- coding: latin-1 -*-\n\351\n" nil
      (romacs-byte-visit--put file ";; -*- coding: latin-1 -*-\nx\351\n" 1000)
      (should (revert-buffer-with-fine-grain t t))
      (should (equal (buffer-string) ";; -*- coding: latin-1 -*-\nxé\n")))))

(ert-deftest romacs-byte-visit-takes-back-its-auto-save ()
  (let ((auto-mode-alist nil))
    (dolist (how '(revert-buffer revert-buffer-with-fine-grain recover-this-file))
      (pcase-dolist (`(,bytes ,asked . ,state)
                     '(("a\0\316\261\351" nil nil "xa\0\316\261\351" no-conversion)
                       ("\351\n" iso-latin-1 t "xé\n" iso-latin-1)))
        (ert-info ((format "%s %S" how bytes))
          (romacs-byte-visit--with "f" bytes asked
            (set-file-times file 1000)
            (set-visited-file-modtime)
            (setq buffer-auto-save-file-name (make-auto-save-file-name))
            (insert "x")
            (do-auto-save t t)
            (erase-buffer)
            (cl-letf (((symbol-function 'y-or-n-p) #'always)
                      ((symbol-function 'read-answer) (lambda (&rest _) "yes")))
              (save-window-excursion
                (if (eq how 'recover-this-file) (recover-this-file) (funcall how nil t))))
            (should (equal (romacs-byte-visit--state) state))))))))

(ert-deftest romacs-byte-visit-rereads-bytes-in-another-coding ()
  "Saved again, the line ends are those the file had."
  (let ((auto-mode-alist nil) (require-final-newline nil) (bytes "\316\261\0\r\nb\r\n"))
    (dolist (coding '(utf-8 dos))
      (ert-info ((symbol-name coding))
        (romacs-byte-visit--with "f" bytes nil
          (should-not enable-multibyte-characters)
          (cl-letf (((symbol-function 'yes-or-no-p) #'always)) (revert-buffer-with-coding-system coding))
          (when (eq coding 'utf-8)
            (should (equal (buffer-string) "α\0\nb\n")))
          (should (equal (romacs-byte-visit--save-with "z") (concat bytes "z"))))))))

;;;; What a switch resets

(ert-deftest romacs-byte-visit-switch-drops-undo ()
  (let ((auto-mode-alist nil))
    (romacs-byte-visit--with "f" ";; -*- coding: latin-1 -*-\ncaf\351\n" nil
      (buffer-enable-undo)
      (romacs-byte-visit--save-with "é")
      (should buffer-undo-list)
      (romacs-byte-visit--put file "caf\351\n" 1000)
      (revert-buffer t t t)
      (should-not buffer-undo-list)
      (goto-char (point-max))
      (insert "x")
      (undo-boundary)
      (primitive-undo 1 (cdr buffer-undo-list))
      (should (equal (romacs-byte-visit--save-with "z") "caf\351\nz")))))

(ert-deftest romacs-byte-visit-switch-sets-modes-again ()
  (require 'treesit)
  (skip-unless (treesit-ready-p 'c t))
  (let ((auto-mode-alist '(("\\.c\\'" . c-ts-mode))) (auto-revert-use-notify nil) (auto-revert-verbose nil))
    (romacs-byte-visit--with "f.c" "int a;\n" nil
      (should (treesit-parser-list))
      (auto-revert-mode 1)
      (pcase-dolist (`(,bytes ,time ,text) '(("int\0\351" 1000 nil) ("int b;\n" 2000 t)))
        (romacs-byte-visit--put file bytes time)
        (auto-revert-handler)
        (should (eq enable-multibyte-characters text))
        (should auto-revert-mode))
      (should (eq major-mode 'c-ts-mode))
      (should (treesit-parser-list))
      (should (equal (treesit-node-text (treesit-buffer-root-node) t) "int b;\n")))))

(ert-deftest romacs-byte-visit-tail-adds-bytes-as-they-are ()
  (let ((auto-mode-alist nil))
    (romacs-byte-visit--with "log" "a\0\r\n" nil
      (setq-local auto-revert-tail-pos 4)
      (romacs-byte-visit--put file "a\0\r\n\316\261\r\n")
      (auto-revert-tail-handler 8)
      (should (equal (buffer-string) "a\0\r\n\316\261\r\n")))))

;;;; Refusals

(defun romacs-byte-visit--all ()
  "Everything a refused revert must leave as it was."
  (list (romacs-byte-visit--state) buffer-file-coding-system (local-variable-p 'buffer-file-coding-system)
        (copy-tree buffer-undo-list) (buffer-modified-p) (visited-file-modtime)))

(ert-deftest romacs-byte-visit-refused-revert-changes-nothing ()
  (let ((auto-mode-alist nil) (auto-revert-use-notify nil) (auto-revert-verbose nil))
    (romacs-byte-visit--with "f" "\316\261\n" nil
      (buffer-enable-undo)
      (romacs-byte-visit--save-with "β")
      (insert "unsaved")
      (let ((before (romacs-byte-visit--all)) (real (symbol-function 'insert-file-contents)))
        (romacs-byte-visit--put file "a\0\351" 1000)
        (cl-letf (((symbol-function 'insert-file-contents)
                   (lambda (name &rest arguments)
                     (if (equal name file) (signal 'file-error (list "Read error" name))
                       (apply real name arguments)))))
          (should-error (revert-buffer t t) :type 'file-error))
        (should (equal (romacs-byte-visit--all) before))
        (let ((indirect (make-indirect-buffer buffer (generate-new-buffer-name "byte-visit-indirect"))))
          (unwind-protect
              (progn (should-error (revert-buffer t t))
                     (should (equal (romacs-byte-visit--all) before)))
            (kill-buffer indirect)))))))

(ert-deftest romacs-byte-visit-switch-refuses-part-of-a-buffer-and-read-only-text ()
  (let ((auto-mode-alist nil))
    (romacs-byte-visit--with "f" "one\ntwo\n" nil
      (romacs-byte-visit--put file "a\0\351" 1000)
      (narrow-to-region 1 5)
      (let ((before (romacs-byte-visit--all)))
        (should (string-search "narrowed" (error-message-string (should-error (insert-file-contents file t nil nil t)))))
        (should (equal (romacs-byte-visit--all) before)))
      (widen)
      (setq buffer-read-only t)
      (let ((before (romacs-byte-visit--all)))
        (should-error (insert-file-contents file t nil nil t) :type 'buffer-read-only)
        (should (equal (romacs-byte-visit--all) before))))))

(ert-deftest romacs-byte-visit-auto-revert-waits-out-a-refusal ()
  "It says so once, and goes on by itself when nothing shares the text."
  (let ((auto-mode-alist nil) (auto-revert-use-notify nil) (auto-revert-verbose nil))
    (dolist (watched '(nil t))
      (ert-info ((format "watched=%s" watched))
        (romacs-byte-visit--with "f" "\316\261\n" nil
          (let ((indirect (make-indirect-buffer buffer (generate-new-buffer-name "byte-visit-indirect")))
                (poll (lambda () (romacs-byte-visit--told "Cannot revert" #'auto-revert-handler))))
            (unwind-protect
                (progn
                  (auto-revert-mode 1)
                  (romacs-byte-visit--put file "a\0\351" 1000)
                  ;; A watched file is looked at only after a notification.
                  (when watched (setq auto-revert-notify-watch-descriptor 'test auto-revert-notify-modified-p t))
                  (should (equal (list (funcall poll) (funcall poll) (funcall poll)) '(1 0 0)))
                  (should (equal (buffer-string) "α\n"))
                  (kill-buffer indirect)
                  (should (= (funcall poll) 0))
                  (should (equal (romacs-byte-visit--state) '(nil "a\0\351" no-conversion))))
              (setq auto-revert-notify-watch-descriptor nil)
              (when (buffer-live-p indirect) (kill-buffer indirect)))))))
    ;; Another version of the file that is text fits a shared buffer.
    (romacs-byte-visit--with "f" "\316\261\n" nil
      (let ((indirect (make-indirect-buffer buffer (generate-new-buffer-name "byte-visit-indirect"))))
        (unwind-protect
            (progn
              (auto-revert-mode 1)
              (pcase-dolist (`(,bytes ,time ,text) '(("a\0\351" 1000 "α\n") ("\316\262\n" 2000 "β\n")))
                (romacs-byte-visit--put file bytes time)
                (auto-revert-handler)
                (should (equal (buffer-string) text))))
          (kill-buffer indirect))))))

;;;; Files a handler reads

(defvar jka-compr-inhibit)

(defun romacs-byte-visit--write (name bytes &optional time)
  "Put BYTES in the file that a visit of NAME reads, changed at TIME."
  (let* ((file (file-local-name name))
         (tmp (concat (file-name-sans-extension file) ".ext" (or (file-name-extension file t) ""))))
    (unwind-protect
        (progn
          (with-temp-buffer
            (let ((coding-system-for-write 'no-conversion))
              (write-region bytes nil tmp nil 'silent)))
          (when time (set-file-times tmp time))
          (let ((file-name-handler-alist nil))
            (rename-file tmp file t)))
      (let ((file-name-handler-alist nil))
        (when (file-exists-p tmp) (delete-file tmp))))
    (when (file-remote-p name) (romacs--remote-invalidate name))))

(defun romacs-byte-visit--everywhere (base function)
  "Return what FUNCTION says of a local, a remote and a compressed file.
It gets the name of each, which starts as BASE."
  (let ((dir (file-name-as-directory (make-temp-file "byte-visit-" t)))
        (make-backup-files nil) (create-lockfiles nil))
    (unwind-protect
        (mapcar (lambda (name) (ert-info (name) (funcall function name)))
                (list (concat dir "local-" base) (concat "/mock:h:" dir "remote-" base)
                      (concat dir "packed-" base ".gz")))
      (delete-directory dir t))))

(defun romacs-byte-visit--visiting (name bytes asked function)
  "Call FUNCTION in a buffer visiting NAME, which holds BYTES, read with ASKED."
  (romacs-byte-visit--write name bytes)
  (let ((buffer (let ((coding-system-for-read asked)) (find-file-noselect name))))
    (unwind-protect (with-current-buffer buffer (funcall function))
      (with-current-buffer buffer (set-buffer-modified-p nil))
      (kill-buffer buffer))))

(defun romacs-byte-visit--seen ()
  "All that must not depend on where the visited file is."
  (should-not (buffer-modified-p))
  (should (verify-visited-file-modtime))
  (list (romacs-byte-visit--state) buffer-file-coding-system buffer-file-coding-system-explicit
        major-mode (point) (null buffer-undo-list)))

(defun romacs-byte-visit--bytes-in (name)
  "The bytes a visit of NAME starts from."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (let ((coding-system-for-read 'no-conversion)) (insert-file-contents name))
    (buffer-string)))

(ert-deftest romacs-byte-visit-is-the-same-through-a-handler ()
  (pcase-dolist (`(,bytes ,asked . ,expected)
                 '(("a\0b" nil nil "a\0b" no-conversion)
                   ("a\0\r\nb\r\n" nil nil "a\0\r\nb\r\n" no-conversion)
                   ("caf\351\n" nil nil "caf\351\n" no-conversion)
                   ("\316\261 \377\n" nil nil "\316\261 \377\n" no-conversion)
                   ("\357\273\277a\377\n" nil nil "\357\273\277a\377\n" no-conversion)
                   ("\377\376a\0b" nil nil "\377\376a\0b" no-conversion)
                   ("\377\376a\0" nil t "a" utf-16le-with-signature)
                   ("\316\261\n" nil t "α\n" utf-8)
                   ("\316\261\r\nb\r\n" nil t "α\nb\n" utf-8)
                   ("caf\351\n" iso-latin-1 t "café\n" iso-latin-1)))
    (ert-info ((format "%S read with %s" bytes asked))
      (let ((seen (romacs-byte-visit--everywhere
                   "f.txt"
                   (lambda (name)
                     (romacs-byte-visit--visiting
                      name bytes asked
                      (lambda ()
                        (setq-local require-final-newline nil)
                        (prog1 (romacs-byte-visit--seen)
                          (unless (eq (nth 2 expected) 'utf-16le-with-signature)
                            (goto-char (point-max))
                            (insert "z")
                            (save-buffer)
                            (should (equal (romacs-byte-visit--bytes-in name) (concat bytes "z")))))))))))
        (should (equal (caar seen) expected))
        (should (equal (nth 1 seen) (car seen)))
        (should (equal (nth 2 seen) (car seen)))))))

(ert-deftest romacs-byte-visit-reverts-the-same-through-a-handler ()
  (dolist (revert '(revert-buffer revert-buffer-with-fine-grain))
    (pcase-dolist (`(,before ,asked ,after . ,expected)
                   '(("plain\n" nil "a\0\351" nil "a\0\351")
                     ("a\0\351" nil "\316\261\r\nb\r\n" t "α\nb\n")
                     ("" nil "\0" nil "\0")
                     ("\0" nil "" t "")
                     ("plain\n" nil "\377\376a\0b" nil "\377\376a\0b")
                     ("\377\376a\0" nil "\377\376a\0b" nil "\377\376a\0b")
                     (";; -*- coding: latin-1 -*-\n\351\n" nil "\316\261\n" t "α\n")
                     ("\316\261\n" nil ";; -*- coding: latin-1 -*-\n\351\n" t ";; -*- coding: latin-1 -*-\né\n")
                     ("\351\n" iso-latin-1 "\350\n" t "è\n")))
      (ert-info ((format "%s %S to %S" revert before after))
        (let ((seen (romacs-byte-visit--everywhere
                     "f.txt"
                     (lambda (name)
                       (romacs-byte-visit--visiting
                        name before asked
                        (lambda ()
                          (romacs-byte-visit--write name after 1000)
                          (funcall revert t t)
                          (romacs-byte-visit--seen)))))))
          (should (equal (take 2 (caar seen)) expected))
          (should (equal (nth 1 seen) (car seen)))
          (should (equal (nth 2 seen) (car seen))))))))

(ert-deftest romacs-byte-visit-handler-finds-the-charset-a-po-file-names ()
  "The function that looks for it cannot read a compressed file by name."
  (let ((po (lambda (text) (concat "msgid \"\"\nmsgstr \"\"\n\"Content-Type: text/plain; charset=ISO-8859-1\\n\"\n# " text "\n"))))
    (romacs-byte-visit--everywhere
     "f.po"
     (lambda (name)
       (romacs-byte-visit--visiting
        name (funcall po "caf\351") nil
        (lambda ()
          (dolist (text '("café" "thé"))
            (romacs-byte-visit--write name (encode-coding-string (funcall po text) 'iso-latin-1) 1000)
            (revert-buffer t t)
            (should (equal (romacs-byte-visit--state) (list t (funcall po text) 'iso-latin-1))))))))))

(defun romacs-byte-visit--refuses (name after function)
  "Check that FUNCTION fails to reread NAME, now AFTER, and changes nothing."
  (let ((before (romacs-byte-visit--all)))
    (when after (romacs-byte-visit--write name after 1000))
    (should-error (funcall function))
    (should (equal (romacs-byte-visit--all) before))
    (should (equal buffer-file-name name))))

(ert-deftest romacs-byte-visit-handler-refusals-change-nothing ()
  (romacs-byte-visit--everywhere
   "f.txt"
   (lambda (name)
     (romacs-byte-visit--visiting
      name "\316\261\nb\n" nil
      (lambda ()
        (buffer-enable-undo)
        (insert "unsaved")
        (let ((reread (lambda () (insert-file-contents name t nil nil t)))
              (indirect (make-indirect-buffer (current-buffer) (generate-new-buffer-name "byte-visit-indirect"))))
          (unwind-protect
              (progn (romacs-byte-visit--refuses name "a\0\351" (lambda () (revert-buffer t t)))
                     (with-current-buffer indirect (should-error (insert-file-contents name t nil nil t))))
            (kill-buffer indirect))
          (save-restriction
            (narrow-to-region 1 3)
            (romacs-byte-visit--refuses name "a\0\351" reread))
          (let ((buffer-read-only t)) (romacs-byte-visit--refuses name "a\0\351" reread))
          (delete-file (file-local-name name))
          (when (file-remote-p name) (romacs--remote-invalidate name))
          (romacs-byte-visit--refuses name nil reread)))))))

(ert-deftest romacs-byte-visit-damaged-gzip-changes-nothing ()
  (let ((name (make-temp-file "byte-visit-" nil ".txt.gz")))
    (unwind-protect
        (romacs-byte-visit--visiting
         name "\316\261\n" nil
         (lambda ()
           (insert "unsaved")
           (let ((jka-compr-inhibit t)) (romacs-byte-visit--write name "\37\213\10\0damaged" 1000))
           (romacs-byte-visit--refuses name nil (lambda () (revert-buffer t t)))
           (with-temp-buffer
             (should-error (insert-file-contents name t) :type 'compression-error)
             (should (equal (list buffer-file-name (buffer-size) enable-multibyte-characters) '(nil 0 t))))))
      (delete-file name))))

(ert-deftest romacs-byte-visit-handler-runs-insertion-functions-once ()
  "They see the text that was inserted, after a REPLACE too."
  (romacs-byte-visit--everywhere
   "f.txt"
   (lambda (name)
     (romacs-byte-visit--write name "top\nnew\nend\n")
     (let* ((seen nil)
            (after-insert-file-functions
             (list (lambda (count) (push (buffer-substring (point) (+ (point) count)) seen) nil))))
       (with-temp-buffer
         (should (= (cadr (insert-file-contents name)) 12)))
       (with-temp-buffer
         (insert "top\nold\nend\n")
         (goto-char 2)
         (should (= (cadr (insert-file-contents name nil nil nil t)) 3))
         (should (equal (list (point) (buffer-string)) '(2 "top\nnew\nend\n"))))
       (should (equal seen '("new" "top\nnew\nend\n")))))))

(ert-deftest romacs-byte-visit-inserts-the-bytes-it-is-given ()
  (pcase-dolist (`(,beg ,end ,text) '((nil nil "abcdef") (1 3 "bc") (4 nil "ef") (2 99 "cdef") (9 12 "") (4 2 "")))
    (with-temp-buffer
      (should (equal (list (romacs--insert-file-bytes "abcdef" "/f" nil beg end nil) (buffer-string))
                     (list (length text) text)))))
  (with-temp-buffer
    (should-error (romacs--insert-file-bytes "α" "/f" nil nil nil nil))
    (should-error (romacs--insert-file-bytes "abc" "/f" t 1 nil nil))
    (should (= (romacs--insert-file-bytes (string-to-multibyte "abc") "/f" t nil nil nil) 3))
    (should-not buffer-file-name)
    (should-error (romacs--insert-file-bytes "abc" "/f" t nil nil nil))
    (should (equal (buffer-string) "abc"))))

(ert-deftest romacs-byte-visit-insertion-functions-find-a-settled-visit ()
  "After a revert they see the new coding system and no modification."
  (let ((seen (romacs-byte-visit--everywhere
               "f.txt"
               (lambda (name)
                 (romacs-byte-visit--visiting
                  name "\316\261\n" nil
                  (lambda ()
                    (goto-char (point-max))
                    (insert "unsaved")
                    (romacs-byte-visit--write name "\316\261\r\nb\r\n" 1000)
                    (let* ((seen nil)
                           (after-insert-file-functions
                            (list (lambda (count)
                                    (push (list buffer-file-coding-system (buffer-modified-p)
                                                (buffer-substring (point) (+ (point) count)))
                                          seen)
                                    nil))))
                      (revert-buffer t t)
                      seen)))))))
    (should (equal seen (make-list 3 '((utf-8-dos nil "b\n")))))))

(ert-deftest romacs-byte-visit-nested-reads-keep-their-place ()
  "A REPLACE read while a handler runs does not move the handler's own.
One outside a handler, after an error in one too, runs the functions itself."
  (let* ((seen nil) (fail nil)
         (after-insert-file-functions
          (list (lambda (count) (push (buffer-substring (point) (+ (point) count)) seen) nil)))
         (handler
          (lambda (operation &rest args)
            (if (not (eq operation 'insert-file-contents))
                (let ((file-name-handler-alist nil)) (apply operation args))
              (let* ((file (car args)) (outer (equal file "/outer"))
                     (count (romacs--insert-file-bytes (format "a\n%s\n" (substring file 1)) file nil nil nil t)))
                (when outer
                  (with-temp-buffer
                    (insert "a\n-\n")
                    (insert-file-contents "/inner" nil nil nil t)
                    (romacs--insert-file-bytes "a\ndirect\n" "/f" nil nil nil t))
                  (when fail (error "No more")))
                (list file count)))))
         (file-name-handler-alist (list (cons "\\`/\\(?:inn\\|out\\)er\\'" handler))))
    (with-temp-buffer
      (insert "a\n-\n")
      (should (equal (insert-file-contents "/outer" nil nil nil t) '("/outer" 5)))
      (should (equal (take 3 seen) '("outer" "direct" "inner")))
      (should (= (point) (point-max)))
      (setq seen nil fail t)
      (erase-buffer)
      (should-error (insert-file-contents "/outer" nil nil nil t))
      (should (equal seen '("direct" "inner")))
      (erase-buffer)
      (insert "a\n-\n")
      (should (= (romacs--insert-file-bytes "a\nafter\n" "/f" nil nil nil t) 5))
      (should (equal (car seen) "after")))))

(defun romacs-byte-visit--part (name beg end)
  "What a read of NAME from BEG to END counts and inserts, or its error."
  (with-temp-buffer
    (condition-case err
        (let ((count (cadr (insert-file-contents name nil beg end)))) (list count (buffer-string)))
      (error (should (zerop (buffer-size))) err))))

(ert-deftest romacs-byte-visit-reads-the-same-part-through-a-handler ()
  "Compressed files too, by a program and, where there is none, by Romacs.
No other host is asked for a part that cannot be."
  (pcase-dolist (`(,beg ,end . ,expected)
                 '((nil nil 1000) (0 0 0 "") (1 3 2 "12") (997 nil 3 "789") (nil 2 2 "01") (2.0 4 2 "23")
                   (4 2 0 "") (700 703 3 "012") (998 9999 2 "89") (9999 nil 0 "") (9999 99999 0 "")
                   (-1 nil wrong-type-argument file-offset -1) (nil -1 wrong-type-argument file-offset -1)
                   (1.5 nil wrong-type-argument file-offset 1.5) (nil "2" wrong-type-argument file-offset "2")
                   (a 3 wrong-type-argument file-offset a)))
    (dolist (base '("f.txt" "f.txt.gz"))
      (romacs-byte-visit--everywhere
       base
       (lambda (name)
         (romacs-byte-visit--write name (apply #'concat (make-list 100 "0123456789")))
         (let ((check (lambda ()
                        (ert-info ((format "%S to %S" beg end))
                          (let ((part (romacs-byte-visit--part name beg end)))
                            (should (equal (if (cdr expected) part (take 1 part)) expected)))))))
           (funcall check)
           (let ((exec-path '("/nonexistent/"))) (funcall check))
           (when (eq (car expected) 'wrong-type-argument)
             (delete-file (file-local-name name))
             (when (file-remote-p name) (romacs--remote-invalidate name))
             (funcall check))))))))

;; No fixnum holds 2^61.
(ert-deftest romacs-byte-visit-far-remote-part-is-not-the-beginning ()
  (romacs-byte-visit--everywhere
   "f.txt"
   (lambda (name)
     (romacs-byte-visit--write name "abc")
     (pcase-dolist (`(,beg ,end) '((2305843009213693952.0 nil) (2305843009213693952.0 4611686018427387904.0)))
       (let ((part (romacs-byte-visit--part name beg end)))
         ;; Some file systems refuse to seek that far.
         (should (or (equal part '(0 "")) (memq 'file-error (get (car part) 'error-conditions))))))
     (should (equal (romacs-byte-visit--part name 1 2305843009213696000.0) '(2 "bc")))
     (when (file-remote-p name)
       (pcase-dolist (`(,offset ,length) `((-1 nil) (,(expt 2 64) nil) (0 -1) (0 ,(expt 2 64)) (1.5 nil)))
         (should-error (romacs--remote-read-file name offset length) :type 'wrong-type-argument))))))

(ert-deftest romacs-byte-visit-compressed-remote-file-is-the-same ()
  (pcase-dolist (`(,before ,after . ,expected)
                 '(("plain\n" "a\0\351" nil "a\0\351") ("caf\351\n" "\316\261\r\nb\r\n" t "α\nb\n")))
    (let ((seen (romacs-byte-visit--everywhere
                 "f.txt.gz"
                 (lambda (name)
                   (romacs-byte-visit--visiting
                    name before nil
                    (lambda ()
                      (romacs-byte-visit--write name after 1000)
                      (revert-buffer t t)
                      (romacs-byte-visit--seen)))))))
      (should (equal (take 2 (caar seen)) expected))
      (should (equal (nth 1 seen) (car seen))))))

;;;; Another session

(defun romacs-byte-visit--image (old)
  "Write this session's image, without the asked coding systems if OLD."
  (let ((real (symbol-function 'warm-restart--common)))
    ;; SMELL(test-stub): only an earlier Romacs writes an image without the key.
    (cl-letf (((symbol-function 'warm-restart--common)
               (lambda ()
                 (cl-loop for (key value) on (funcall real) by #'cddr
                          unless (and old (eq key :coding-explicit)) nconc (list key value)))))
      (warm-restart-write))))

(defun romacs-byte-visit--reopen (buffer old unseen now)
  "Return the buffer that a restart makes of BUFFER, whose file then holds NOW.
OLD means an image that lacks the coding system asked for, UNSEEN a buffer
whose modes wait.  NOW nil leaves the file alone."
  (let* ((file (buffer-file-name buffer)) (dir (file-name-directory file))
         (warm-restart-directory (concat dir "images/"))
         (process-environment (cons (concat "XDG_STATE_HOME=" dir) process-environment))
         (romacs-progress-state nil)
         (image (romacs-byte-visit--image old)))
    (with-current-buffer buffer (set-buffer-modified-p nil))
    (kill-buffer buffer)
    (when now (romacs-byte-visit--put file now 1000))
    (let ((warm-restart--defer unseen)) (warm-restart-restore-image image))
    (let ((restored (get-file-buffer file)))
      (when unseen (warm-restart--wake restored))
      restored)))

(defun romacs-byte-visit--restart (bytes asked now old unseen)
  "Restart on a file of BYTES visited with ASKED, which then holds NOW.
Return the buffer's state and the coding system asked for.  OLD and
UNSEEN are as in `romacs-byte-visit--reopen'."
  (romacs-byte-visit--with "byte-visit-restart" bytes asked
    (setq buffer (romacs-byte-visit--reopen buffer old unseen now))
    (with-current-buffer buffer
      (list (romacs-byte-visit--state) (car buffer-file-coding-system-explicit)))))

(ert-deftest romacs-byte-visit-restart-keeps-the-coding-set-to-write ()
  "`set-buffer-file-coding-system' keeps (READ . WRITE), saved or not."
  (let ((auto-mode-alist nil))
    (dolist (unseen '(nil t))
      (dolist (saved '(nil t))
        (pcase-dolist (`(,bytes ,asked) '(("caf\303\251\n" nil) ("caf\351\n" iso-latin-1)))
          (ert-info ((format "unseen=%s saved=%s asked=%s" unseen saved asked))
            (romacs-byte-visit--with "byte-visit-restart" bytes asked
              (set-buffer-file-coding-system 'utf-8-dos)
              (when saved (save-buffer))
              (let ((explicit (cons (car buffer-file-coding-system-explicit) (cdr buffer-file-coding-system-explicit))))
                (should (eq (cdr explicit) 'utf-8-dos))
                (unless saved (should (eq (car explicit) asked)))
                (setq buffer (romacs-byte-visit--reopen buffer nil unseen nil))
                (with-current-buffer buffer
                  (should (equal buffer-file-coding-system-explicit explicit))
                  (should (eq buffer-file-coding-system 'utf-8-dos))
                  (should (equal (buffer-string) "café\n"))
                  (should (eq (buffer-modified-p) (not saved)))
                  (should (equal (romacs-byte-visit--save-with "z\n") "caf\303\251\r\nz\r\n")))))))))))

(ert-deftest romacs-byte-visit-restart-reads-what-the-file-is-now ()
  (let ((auto-mode-alist nil))
    (dolist (old '(nil t))
      (dolist (unseen '(nil t))
        (pcase-dolist (`(,bytes ,asked ,now . ,state)
                       '(("caf\351\n" iso-latin-1 nil t "café\n" iso-latin-1)
                         ("a\0\351" nil nil nil "a\0\351" no-conversion)
                         ("\316\261\n" nil "a\0\351" nil "a\0\351" no-conversion)
                         ("a\0\351" nil "\316\261\n" t "α\n" utf-8)))
          (ert-info ((format "old=%s unseen=%s %S now %S" old unseen bytes now))
            (pcase-let ((`(,found ,kept) (romacs-byte-visit--restart bytes asked now old unseen)))
              (should (equal found state))
              (if asked (should (eq (coding-system-base kept) asked))
                (should-not kept)))))))))

(ert-deftest romacs-byte-visit-restart-drops-undo-of-the-other-kind ()
  "The same ASCII has the same hash as text and as bytes."
  (with-temp-buffer
    (insert "plain")
    (let ((record (list :hash (buffer-hash) :unibyte nil :undo '((1 . 6)))))
      (should-not (warm-restart--put-undo record))
      (should (equal buffer-undo-list '((1 . 6))))
      (set-buffer-multibyte nil)
      (should (warm-restart--put-undo record))
      (should-not buffer-undo-list))))

;;; romacs-byte-visit-tests.el ends here
