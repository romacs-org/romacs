;;; romacs-byte-visit-tests.el --- Files that are no text are kept byte for byte -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'cl-lib)
(require 'autorevert)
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
