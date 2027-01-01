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
  (let ((coding-system-for-write 'no-conversion)) (write-region bytes nil file nil 'silent))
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

;;;; Reverting

(ert-deftest romacs-byte-visit-reverts-between-text-and-bytes ()
  (let ((auto-mode-alist nil))
    (dolist (revert '(revert-buffer revert-buffer-with-fine-grain))
      (pcase-dolist (`(,before ,asked ,after . ,state)
                     '(("plain\n" nil "a\0\351" nil "a\0\351" no-conversion)
                       ("\316\261\n" nil "caf\351\n" nil "caf\351\n" no-conversion)
                       ("a\0\351" nil "\316\261\r\nb\r\n" t "α\nb\n" utf-8)
                       ("" nil "\0" nil "\0" no-conversion)
                       ("\351\n" iso-latin-1 "\350\n" t "è\n" iso-latin-1)))
        (ert-info ((format "%s %S to %S" revert before after))
          (romacs-byte-visit--with "f" before asked
            (romacs-byte-visit--put file after 1000)
            (funcall revert t t)
            (should (equal (romacs-byte-visit--state) state))
            (should-not (buffer-modified-p))
            (should (verify-visited-file-modtime))))))
    (romacs-byte-visit--with "f" "\0" nil
      (romacs-byte-visit--put file "" 1000)
      (revert-buffer t t)
      (should (equal (list enable-multibyte-characters (buffer-string)) '(t ""))))))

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
        (should-not enable-multibyte-characters)))))

(ert-deftest romacs-byte-visit-takes-back-its-auto-save ()
  (let ((auto-mode-alist nil))
    (dolist (how '(revert-buffer recover-this-file))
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
                (if (eq how 'revert-buffer) (revert-buffer nil t) (recover-this-file))))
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

(ert-deftest romacs-byte-visit-auto-revert-tells-of-a-refusal-once ()
  (let ((auto-mode-alist nil) (auto-revert-use-notify nil) (auto-revert-verbose nil) (told 0)
        (real (symbol-function 'message)))
    (romacs-byte-visit--with "f" "\316\261\n" nil
      (let ((indirect (make-indirect-buffer buffer (generate-new-buffer-name "byte-visit-indirect"))))
        (unwind-protect
            (cl-letf (((symbol-function 'message)
                       (lambda (format &rest arguments)
                         (when (and format (string-prefix-p "Cannot revert" format)) (cl-incf told))
                         (and format (apply real format arguments)))))
              (auto-revert-mode 1)
              (romacs-byte-visit--put file "a\0\351" 1000)
              (dotimes (_ 3) (auto-revert-handler))
              (should (= told 1))
              (should (equal (buffer-string) "α\n"))
              ;; Another version of the file is tried, and this one fits.
              (romacs-byte-visit--put file "\316\262\n" 2000)
              (auto-revert-handler)
              (should (equal (buffer-string) "β\n"))
              (should (= told 1)))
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

(defun romacs-byte-visit--restart (bytes asked now old unseen)
  "Restart on a file of BYTES visited with ASKED, which then holds NOW.
Return the buffer's state and the coding system asked for.  OLD
means an image that lacks that, UNSEEN a buffer whose modes wait."
  (romacs-byte-visit--with "byte-visit-restart" bytes asked
    (let* ((warm-restart-directory (concat dir "images/"))
           (process-environment (cons (concat "XDG_STATE_HOME=" dir) process-environment))
           (romacs-progress-state nil)
           (image (romacs-byte-visit--image old)))
      (kill-buffer buffer)
      (when now (romacs-byte-visit--put file now 1000))
      (let ((warm-restart--defer unseen)) (warm-restart-restore-image image))
      (setq buffer (get-file-buffer file))
      (when unseen (warm-restart--wake buffer))
      (with-current-buffer buffer
        (list (romacs-byte-visit--state) (car buffer-file-coding-system-explicit))))))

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
