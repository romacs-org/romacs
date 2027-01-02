;;; org-output-tests.el --- Org keeps what it did not write  -*- lexical-binding: t; -*-

(require 'ert)
(require 'ert-x)
(require 'documents) ; Tangling invokes the DocView link store function.
(require 'ob-emacs-lisp)
(require 'ob-java)
(require 'ob-latex)
(require 'ob-lilypond)
(require 'ox-html)
(require 'ox-latex)
(require 'ox-md)
(require 'ox-odt)
(require 'ox-icalendar)
(require 'ox-publish)
(require 'ob-tangle)
(require 'ol-bibtex)
(require 'ob-haskell)
(require 'ox-org)

(defvar org-output-tests-failure nil)
(defvar org-output-tests-notes nil "Lists of lines reported, newest first.")

(defmacro org-output-tests-with (&rest body)
  "Run BODY in an Org buffer visiting paper.org in a new directory."
  (declare (indent 0))
  `(let* ((default-directory (file-name-as-directory (make-temp-file "org-output" t)))
          (org-publish-timestamp-directory (expand-file-name "stamps/"))
          (org-publish-cache nil) (org-export-stack-contents nil)
          (make-backup-files nil) (org-output-tests-notes nil) (org-output-tests-failure nil)
          (report (lambda (notes &optional failure)
                    (setq org-output-tests-failure failure)
                    (when notes (push notes org-output-tests-notes)))))
     (advice-add 'org-output-report :before report)
     (unwind-protect
         (with-environment-variables (("XDG_STATE_HOME" (expand-file-name "state")))
           (with-temp-buffer
             (org-mode)
             (setq buffer-file-name (expand-file-name "paper.org"))
             (insert "* Heading\n")
             ,@body))
       (advice-remove 'org-output-report report)
       (delete-directory default-directory t))))

(defun org-output-tests-put (file text)
  (with-temp-file file (insert text)))

(defun org-output-tests-get (file)
  (with-temp-buffer (insert-file-contents file) (buffer-string)))

(defun org-output-tests-kept ()
  "Return the contents of every kept copy, sorted."
  (let ((dir (expand-file-name "state/romacs/org-output/kept")))
    (and (file-directory-p dir)
         (sort (mapcar #'org-output-tests-get (directory-files-recursively dir "")) #'string<))))

(defun org-output-tests-wait ()
  (let ((process (nth 2 (car org-export-stack-contents))))
    (process-send-eof process)
    (while (process-live-p process) (accept-process-output process 0.1))
    (accept-process-output process 0.1)))

(ert-deftest org-output-pdf-cleanup-spares-similarly-named-files ()
  (org-output-tests-with
    (let ((org-latex-pdf-process '("cp %f %O")))
      (dolist (name '("paper.log" "paper.1.toc" "paper.outline.org" "term-paper.log"))
        (org-output-tests-put name name))
      (org-latex-export-to-pdf)
      (should-not (file-exists-p "paper.log"))
      (should-not (file-exists-p "paper.1.toc"))
      (should (file-exists-p "paper.outline.org"))
      (should (file-exists-p "term-paper.log")))))

(ert-deftest org-output-published-attachment-does-not-own-the-source ()
  (org-output-tests-with
    (make-directory "out")
    (org-output-tests-put "style.css" "handwritten")
    (org-publish-attachment nil (expand-file-name "style.css") (expand-file-name "out/"))
    (insert "#+begin_src css :tangle style.css\nbody {}\n#+end_src\n")
    (let ((org-babel-pre-tangle-hook nil)) (org-babel-tangle))
    (should (equal '("handwritten") (org-output-tests-kept)))))

(ert-deftest org-output-keeps-edit-during-pdf-compilation ()
  (org-output-tests-with
    (let ((org-latex-pdf-process '("cp %f %O; echo manual > %f")))
      (org-latex-export-to-pdf))
    (org-latex-export-to-latex)
    (should (equal '("manual\n") (org-output-tests-kept)))))

(ert-deftest org-output-keeps-hand-edits-and-repeats-quietly ()
  (org-output-tests-with
    (org-output-tests-put "paper.tex" "manual")
    (dotimes (_ 3) (insert "Change\n") (org-latex-export-to-latex))
    (should (equal '("manual") (org-output-tests-kept)))
    (org-output-tests-put "paper.tex" "edited")
    (dotimes (_ 2) (insert "Change\n") (org-latex-export-to-latex))
    (should (equal '("edited" "manual") (org-output-tests-kept)))
    (should (= 2 (length org-output-tests-notes)))))

(ert-deftest org-output-failed-pdf-announces-only-a-replacement ()
  (org-output-tests-with
    (org-output-tests-put "paper.pdf" "published")
    (let ((org-latex-pdf-process '("false")))
      (dotimes (_ 3) (insert "Change\n") (should-error (org-latex-export-to-pdf)))
      (should (equal "published" (org-output-tests-get "paper.pdf")))
      (should-not (org-output-tests-kept))
      (should-not org-output-tests-notes))
    (let ((org-latex-pdf-process '("rm %O; false")))
      (should-error (org-latex-export-to-pdf))
      (should (equal '("published") (org-output-tests-kept)))
      (should (= 1 (length org-output-tests-notes))))))

(ert-deftest org-output-writes-through-links-in-a-locked-directory ()
  (org-output-tests-with
    (make-directory "locked")
    (org-output-tests-put "locked/paper.tex" "manual")
    (add-name-to-file "locked/paper.tex" "hard")
    (make-symbolic-link (expand-file-name "locked/paper.tex") "link")
    (set-file-modes "hard" #o640)
    (set-file-modes "locked" #o555)
    (unwind-protect
        (progn
          (org-export-to-file 'latex "link")
          (should (file-symlink-p "link"))
          (should (= #o640 (file-modes "hard")))
          (should (string-search "Heading" (org-output-tests-get "hard")))
          (should (equal '("manual") (org-output-tests-kept))))
      (set-file-modes "locked" #o755))))

(defun org-output-tests-with-edit (file write rewrite)
  "Run WRITE with unsaved edits to FILE, then REWRITE with a clean visit."
  (org-output-tests-put file "old\n")
  (set-file-times file (seconds-to-time 1000000000))
  (let ((buffer (find-file-noselect file)))
    (unwind-protect
        (progn
          (with-current-buffer buffer (insert "draft "))
          (ert-with-message-capture messages
            (funcall write)
            (let ((notice (car (last (split-string messages "\n" t)))))
              (should (string-search (file-name-nondirectory file) notice))
              (should (string-search "changed on disk" notice))))
          (should (buffer-live-p buffer))
          (should-not (verify-visited-file-modtime buffer))
          (with-current-buffer buffer
            (should (buffer-modified-p))
            (should (equal "draft old\n" (buffer-string))))
          (should (equal '("old\n") (org-output-tests-kept)))
          (with-current-buffer buffer (revert-buffer t t t))
          (ert-with-message-capture messages
            (funcall rewrite)
            (should-not (string-search "Unsaved edits kept" messages)))
          (with-current-buffer buffer
            (should-not (buffer-modified-p))
            (should (equal (buffer-string) (org-output-tests-get buffer-file-name)))))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer (set-buffer-modified-p nil))
        (kill-buffer buffer)))))

(ert-deftest org-output-post-tangle-keeps-unsaved-edits ()
  (org-output-tests-with
    (make-directory "src")
    (make-symbolic-link (expand-file-name "src") "alias")
    (insert "#+begin_src emacs-lisp :tangle src/code.el\n42\n#+end_src\n")
    (let ((find-file-existing-other-name nil)
          (org-babel-pre-tangle-hook nil)
          (org-babel-post-tangle-hook
           (list (lambda ()
                   (should (derived-mode-p 'emacs-lisp-mode))
                   (goto-char (point-max)) (insert ";; done\n") (save-buffer)))))
      (org-output-tests-with-edit
       "alias/code.el" #'org-babel-tangle
       (lambda ()
         (should (equal "42\n;; done\n" (org-output-tests-get "src/code.el")))
         (goto-char (point-min)) (search-forward "42") (replace-match "43")
         (org-babel-tangle)))
      (should (equal "43\n;; done\n" (org-output-tests-get "src/code.el")))
      (let ((find-file-hook (list (lambda () (insert ";; on visit\n")))))
        (org-babel-tangle)
        (should (equal "43\n;; done\n" (org-output-tests-get "src/code.el")))
        (should-not (find-buffer-visiting "src/code.el"))))))

(ert-deftest org-output-agenda-keeps-unsaved-edits ()
  (org-output-tests-with
    (org-output-tests-put "agenda.org" "* TODO task\n")
    (let ((org-agenda-files (list (expand-file-name "agenda.org")))
          (org-agenda-custom-commands '(("x" "Tasks" alltodo "" nil ("view.org" "second.org")))))
      (org-output-tests-with-edit
       "view.org" #'org-store-agenda-views
       (lambda ()
         (should (string-match-p "TODO task" (org-output-tests-get "view.org")))
         (with-current-buffer (find-file-noselect "agenda.org")
           (goto-char (point-min)) (insert "* TODO another\n") (save-buffer))
         (save-window-excursion
           (org-agenda nil "x")
           (org-agenda-write (expand-file-name "view.org") t))))
      (should (string-match-p "TODO another" (org-output-tests-get "view.org"))))))

(ert-deftest org-output-tangle-follows-the-target-when-a-visit-hook-switches-buffers ()
  (org-output-tests-with
    (insert "#+begin_src emacs-lisp :tangle code.el\n42\n#+end_src\n")
    (org-output-tests-put "draft.txt" "old")
    (let* ((draft (find-file-noselect "draft.txt"))
           (target (expand-file-name "code.el"))
           (org-babel-pre-tangle-hook nil)
           (seen nil)
           (org-babel-post-tangle-hook
            (list (lambda () (setq seen (list buffer-file-name (buffer-string))))))
           (find-file-hook
            (list (lambda () (when (equal buffer-file-name target) (switch-to-buffer draft))))))
      (unwind-protect
          (progn
            (with-current-buffer draft (insert "draft "))
            (save-window-excursion (org-babel-tangle))
            (should (buffer-live-p draft))
            (should (buffer-modified-p draft))
            (should (equal "draft old" (with-current-buffer draft (buffer-string))))
            (should (equal seen (list target "42\n")))
            (should-not (find-buffer-visiting target))
            ;; The same draft can become the target's visitor during the visit.
            (let ((find-file-hook
                   (list (lambda ()
                           (let ((new (current-buffer)))
                             (set-buffer draft)
                             (set-visited-file-name target t t)
                             (kill-buffer new))))))
              (org-babel-tangle))
            (should (eq draft (find-buffer-visiting target)))
            (should (buffer-modified-p draft))
            (should (equal "draft old" (with-current-buffer draft (buffer-string)))))
        (when (buffer-live-p draft)
          (with-current-buffer draft (set-buffer-modified-p nil))
          (kill-buffer draft))))))

(ert-deftest org-output-tangle-closes-its-own-modified-buffers-without-asking ()
  (org-output-tests-with
    (insert "#+begin_src emacs-lisp :tangle code.el\n42\n#+end_src\n")
    (let* ((edit (lambda () (insert ";; unsaved\n")))
           (org-babel-pre-tangle-hook nil)
           (org-babel-post-tangle-hook (list edit))
           asked)
      ;; SMELL(test-stub): Count interactive kill questions without waiting for input.
      (cl-letf (((symbol-function 'kill-buffer--possibly-save)
                 (lambda (buffer) (push (buffer-name buffer) asked) t)))
        (let ((noninteractive nil))
          (org-babel-tangle)
          (let ((find-file-hook (list edit))) (org-babel-tangle)))
        (should-not (find-buffer-visiting "code.el"))
        (let ((visitor (find-file-noselect "code.el")))
          (unwind-protect
              (progn
                (with-current-buffer visitor (insert "draft "))
                (let ((noninteractive nil)) (org-babel-tangle))
                (should (buffer-modified-p visitor))
                (should (equal "draft 42\n" (with-current-buffer visitor (buffer-string)))))
            (with-current-buffer visitor (set-buffer-modified-p nil))
            (kill-buffer visitor))))
      (should (equal "42\n" (org-output-tests-get "code.el")))
      (should-not asked))))

(ert-deftest org-output-tangle-displayed-scratch-never-shadows-the-visitor ()
  (dolist (literal '(nil t))
    (org-output-tests-with
      (insert "#+begin_src emacs-lisp :tangle code.el\n42\n#+end_src\n")
      (org-output-tests-put "code.el" "old\n")
      (let* ((visitor (find-file-noselect "code.el" nil literal))
             (org-babel-pre-tangle-hook nil)
             (shown nil)
             (org-babel-post-tangle-hook
              (list (lambda () (push (current-buffer) shown) (pop-to-buffer (current-buffer))))))
        (unwind-protect
            (save-window-excursion
              (unless literal (with-current-buffer visitor (insert "draft ")))
              (org-babel-tangle)
              ;; Acknowledge the first write without giving up the draft.
              (unless literal (with-current-buffer visitor (set-visited-file-modtime)))
              (goto-char (point-min)) (search-forward "42") (replace-match "43")
              (ert-with-message-capture messages
                (org-babel-tangle)
                (unless literal (should (string-search "Unsaved edits kept" messages))))
              (should (= 2 (length shown)))
              (should-not (seq-some #'buffer-live-p shown))
              (should (eq visitor (find-buffer-visiting "code.el")))
              (should (equal (if literal "43\n" "draft old\n")
                             (with-current-buffer visitor (buffer-string)))))
          (dolist (buffer (cons visitor shown))
            (when (buffer-live-p buffer)
              (with-current-buffer buffer (set-buffer-modified-p nil))
              (kill-buffer buffer))))))))

(ert-deftest org-output-tangle-keeps-literal-visits ()
  (org-output-tests-with
    (insert "#+begin_src emacs-lisp :tangle code.el\n42\n#+end_src\n")
    (org-output-tests-put "code.el" "old\n")
    (let ((buffer (find-file-noselect "code.el" nil t))
          (org-babel-pre-tangle-hook nil)
          (org-babel-post-tangle-hook
           (list (lambda ()
                   (should (derived-mode-p 'emacs-lisp-mode))
                   (goto-char (point-max)) (insert ";; done\n") (save-buffer)))))
      (unwind-protect
          (progn
            (org-babel-tangle)
            (with-current-buffer buffer
              (should find-file-literally)
              (should-not enable-multibyte-characters)
              (should (equal "42\n;; done\n" (buffer-string)))
              (insert "draft "))
            (org-babel-tangle)
            (with-current-buffer buffer
              (should find-file-literally)
              (should-not enable-multibyte-characters)
              (should (equal "draft 42\n;; done\n" (buffer-string)))
              (should (buffer-modified-p))))
        (with-current-buffer buffer (set-buffer-modified-p nil))
        (kill-buffer buffer)))))

(ert-deftest org-output-tangle-runs-visitors-local-hook ()
  (org-output-tests-with
    (insert "#+begin_src emacs-lisp :tangle code.el\n42\n#+end_src\n")
    (org-output-tests-put "code.el" "old\n")
    (let ((buffer (find-file-noselect "code.el"))
          (org-babel-pre-tangle-hook nil))
      (unwind-protect
          (progn
            (with-current-buffer buffer
              (insert "draft ")
              (add-hook 'org-babel-post-tangle-hook
                        (lambda () (goto-char (point-max)) (insert ";; local\n") (save-buffer))
                        nil t))
            (org-babel-tangle)
            (should (equal "42\n;; local\n" (org-output-tests-get "code.el")))
            (should (equal "draft old\n" (with-current-buffer buffer (buffer-string)))))
        (with-current-buffer buffer (set-buffer-modified-p nil))
        (kill-buffer buffer)))))

(ert-deftest org-output-agenda-open-shows-the-unsaved-visit ()
  (org-output-tests-with
    (org-output-tests-put "agenda.org" "* TODO task\n")
    (org-output-tests-put "view.org" "old\n")
    (set-file-times "view.org" (seconds-to-time 1000000000))
    (let* ((org-agenda-files (list (expand-file-name "agenda.org")))
           (file (expand-file-name "view.org"))
           (buffer (find-file-noselect file)))
      (unwind-protect
          (save-window-excursion
            (with-current-buffer buffer (insert "draft "))
            (org-agenda nil "t")
            (org-agenda-write file t)
            (should (eq buffer (window-buffer)))
            (should (equal "draft old\n" (with-current-buffer buffer (buffer-string)))))
        (with-current-buffer buffer (set-buffer-modified-p nil))
        (kill-buffer buffer)))))

(ert-deftest org-output-agenda-open-honors-handler-for-clean-visitor ()
  (org-output-tests-with
    (let ((features (cons 'htmlize features)))
      (cl-letf (((symbol-function 'htmlize-buffer)
                 (lambda (_buffer)
                   (with-current-buffer (generate-new-buffer " *html*")
                     (insert "<html>agenda</html>")
                     (current-buffer)))))
        (pcase-dolist (`(,name ,expected) '(("view.html" "<html>agenda</html>\n")
                                            ("view.txt" "* Heading\n")))
          (org-output-tests-put name "old\n")
          (let* ((file (expand-file-name name))
                 (buffer (find-file-noselect file))
                 (opened nil)
                 (handler (lambda (path _link)
                            (setq opened (list path (with-current-buffer buffer (buffer-string))))))
                 (org-file-apps (list (cons (file-name-extension file) handler))))
            (unwind-protect
                (save-window-excursion
                  (org-agenda-write file t)
                  (should (equal opened (list file expected))))
              (kill-buffer buffer))))))))

(ert-deftest org-output-agenda-refreshes-plain-text ()
  (org-output-tests-with
    (org-output-tests-put "view.txt" "old\n")
    (let ((buffer (find-file-noselect "view.txt")))
      (unwind-protect
          (progn
            (org-agenda-write (expand-file-name "view.txt"))
            (should (equal "* Heading\n" (with-current-buffer buffer (buffer-string)))))
        (kill-buffer buffer)))))

(ert-deftest org-output-unchanged-tangle-needs-no-storage ()
  (org-output-tests-with
    (insert "#+begin_src emacs-lisp :tangle code.el\n42\n#+end_src\n")
    (org-output-tests-put "code.el" "42\n")
    (org-output-tests-put "state" "")
    (let ((temporary-file-directory (expand-file-name "state/"))
          (org-output--temporary nil) (org-babel-pre-tangle-hook nil)
          (org-babel-post-tangle-hook nil) (org-babel-tangle-finished-hook nil))
      (should (org-babel-tangle))
      (should (equal "42\n" (org-output-tests-get "code.el"))))))

(ert-deftest org-output-keeps-edits-while-building-sitemap-and-direct-index ()
  (org-output-tests-with
    (make-directory "src")
    (org-output-tests-put "src/a.org" "* A\n")
    (let* ((target (expand-file-name "src/sitemap.org"))
           (project `("pages" :base-directory "src" :publishing-directory "out"
                      :auto-sitemap t :publishing-function org-md-publish-to-md
                      :sitemap-function ,(lambda (_title _list)
                                           (org-output-tests-put target "late edit")
                                           "* Built\n")))
           (org-publish-project-alist (list project)))
      (org-publish "pages" t)
      (org-publish-initialize-cache "pages")
      (org-output-tests-put "src/custom.org" "manual map")
      (org-publish-sitemap '("pages" :base-directory "src") "custom.org")
      (org-output-tests-put "src/theindex.inc" "manual index")
      (org-publish-index-generate-theindex project "src")
      (should (equal '("late edit" "manual index" "manual map") (org-output-tests-kept))))))

(ert-deftest org-output-direct-agenda-keeps-the-last-edit ()
  (org-output-tests-with
    (let* ((file (expand-file-name "agenda.txt"))
           (org-agenda-before-write-hook (list (lambda () (org-output-tests-put file "manual")))))
      (org-agenda-write file)
      (should (equal '("manual") (org-output-tests-kept))))))

(ert-deftest org-output-babel-file-result-keeps-handwritten-file ()
  (org-output-tests-with
    (org-output-tests-put "result.txt" "manual")
    (insert "#+begin_src emacs-lisp :results file :file result.txt\n(+ 22 20)\n#+end_src\n")
    (forward-line -2)
    (let ((org-confirm-babel-evaluate nil)) (org-babel-execute-src-block))
    (should (equal "42" (org-output-tests-get "result.txt")))
    (should (equal '("manual") (org-output-tests-kept)))))

(ert-deftest org-tangle-explicit-mode-without-shebang ()
  (org-output-tests-with
    (insert "#+begin_src emacs-lisp :tangle code.el :tangle-mode o711\n42\n#+end_src\n")
    (let ((org-babel-pre-tangle-hook nil)) (org-babel-tangle))
    (should (= #o711 (file-modes "code.el")))))

(ert-deftest org-output-tangle-formatter-stays-quiet ()
  (org-output-tests-with
    (insert "#+begin_src emacs-lisp :tangle code.el\n42\n#+end_src\n")
    (org-output-tests-put "code.el" "manual")
    (let ((org-babel-pre-tangle-hook nil)
          (org-babel-tangle-finished-hook
           (list (lambda () (org-output-tests-put "code.el" "formatted") (error "Failed")))))
      (dotimes (_ 3) (should-error (org-babel-tangle))))
    (should (equal "formatted" (org-output-tests-get "code.el")))
    (should (equal '("manual") (org-output-tests-kept)))))

(ert-deftest org-output-publish-reports-once ()
  (org-output-tests-with
    (make-directory "src") (make-directory "out")
    (org-output-tests-put "src/a.org" "* A\n#+index: a\n")
    (org-output-tests-put "src/a.css" "new")
    (let ((files '("src/sitemap.org" "src/theindex.inc" "out/a.md" "out/a.css"))
          (org-publish-after-publishing-hook
           (list (lambda (_ file) (write-region "minified" nil file t 'silent))))
          (org-publish-project-alist
           `(("all" :components ("pages" "files"))
             ("pages" :base-directory "src" :publishing-directory "out" :auto-sitemap t
              :makeindex t :publishing-function org-md-publish-to-md)
             ("files" :base-directory "src" :base-extension "css" :publishing-directory "out"
              :publishing-function org-publish-attachment))))
      (dolist (file files) (org-output-tests-put file file))
      (dotimes (_ 3) (org-publish "all" t))
      (should (equal (sort files #'string<) (org-output-tests-kept)))
      (should (equal '(4) (mapcar #'length org-output-tests-notes))))))

;; `add-to-list' on the lexical list of modes signalled before the write.
(ert-deftest org-tangle-sets-mode-of-shebang-file ()
  (org-output-tests-with
    (insert "#+begin_src sh :tangle script :shebang \"#!/bin/sh\"\n:\n#+end_src\n")
    (let ((org-babel-pre-tangle-hook nil)) (org-babel-tangle))
    (should (= #o755 (file-modes "script")))))

(ert-deftest org-output-covers-other-writers ()
  (org-output-tests-with
    (insert ":PROPERTIES:\n:CUSTOM_ID: k\n:BTYPE: misc\n:TITLE: T\n:END:\n| 1 |\n")
    (write-region nil nil "agenda.org" nil 'silent)
    (make-directory "out")
    (org-publish-initialize-cache "html")
    (let ((org-babel-haskell-lhs2tex-command "cat")
          (org-odt-convert-process "copy")
          (org-odt-convert-processes '(("copy" "cp %i %o")))
          (org-icalendar-combined-agenda-file (expand-file-name "all.ics"))
          (org-agenda-files (list (expand-file-name "agenda.org")))
          (org-agenda-custom-commands '(("x" "X" alltodo "" nil ("view.txt")))))
      (pcase-dolist (`(,file . ,write)
                     `(("paper.odt" . org-odt-export-to-odt)
                       ("paper.html" . ,(lambda () (org-odt-do-convert "paper.odt" "html")))
                       ("all.ics" . ,(lambda () (org-icalendar--combine-files "agenda.org")))
                       ("paper.bib" . ,(lambda () (org-bibtex "paper.bib")))
                       ("table.csv" . ,(lambda ()
                                         (goto-char (point-max)) (forward-line -1)
                                         (org-table-export "table.csv" "orgtbl-to-csv")))
                       ("paper.lhs" . ,(lambda () (save-window-excursion (org-babel-haskell-export-to-lhs))))
                       ("paper.tex" . ,(lambda () (save-window-excursion (org-babel-haskell-export-to-lhs t))))
                       ("out/agenda.org.html" .
                        ,(lambda ()
                           (let ((features (cons 'htmlize features)))
                             (cl-letf (((symbol-function 'htmlize-buffer)
                                        (lambda () (generate-new-buffer " *html*"))))
                               (org-org-publish-to-org '(:htmlized-source t) "agenda.org" "out/")))))
                       ("view.txt" . org-store-agenda-views)))
        (ert-info (file)
          (org-output-tests-put file file)
          (funcall write)
          (should-not (equal file (org-output-tests-get file)))
          (should (member file (org-output-tests-kept))))))))

(ert-deftest org-output-async-displayed-buffer-uses-chosen-name-and-returns-calendars ()
  (org-output-tests-with
    (setq-local org-display--active t)
    (let ((user-init-file nil) (org-export-async-init-file nil)
          (org-agenda-files (list buffer-file-name)))
      (write-region nil nil buffer-file-name nil 'silent)
      (let ((buffer-file-name nil))
        (cl-letf (((symbol-function 'read-file-name) (lambda (&rest _) (expand-file-name "chosen.odt"))))
          (org-odt-export-to-odt t))
        (org-output-tests-wait)
        (should (file-exists-p "chosen.odt")))
      (org-icalendar-export-agenda-files t)
      (org-output-tests-wait)
      (should (equal (caar org-export-stack-contents) (expand-file-name "paper.ics")))
      (should (string-search "BEGIN:VCALENDAR" (org-output-tests-get "paper.ics"))))))

(ert-deftest org-output-custom-publisher-remembers-its-final-page ()
  (org-output-tests-with
    (make-directory "src")
    (make-directory "out")
    (org-output-tests-put "out/a.md" "manual")
    (let ((org-publish-project-alist
           '(("pages" :base-directory "src" :publishing-directory "out"
              :publishing-function org-output-tests-publish))))
      (cl-letf (((symbol-function 'org-output-tests-publish)
                 (lambda (plist file dir)
                   (let ((page (org-md-publish-to-md plist file dir)))
                     (write-region "footer" nil page t 'silent)
                     page))))
        (dotimes (i 2)
          (org-output-tests-put "src/a.org" (format "* Draft %d\n" i))
          (org-publish "pages" t))
        (should (string-match-p "Draft 1" (org-output-tests-get "out/a.md")))
        (should (equal '("manual") (org-output-tests-kept)))))))

(ert-deftest org-output-java-keeps-source-in-block-directory ()
  (org-output-tests-with
    (make-directory "src")
    (org-output-tests-put "src/Foo.java" "manual")
    (insert "#+begin_src java :dir src :classname Foo :results output\n"
            "public class Foo { public static void main(String[] args) {} }\n#+end_src\n")
    (goto-char (point-min))
    (search-forward "begin_src")
    (let ((org-confirm-babel-evaluate nil)
          (org-babel-java-compiler "true") (org-babel-java-command "true"))
      (org-babel-execute-src-block))
    (should (string-search "public class Foo" (org-output-tests-get "src/Foo.java")))
    (should (equal '("manual") (org-output-tests-kept)))))

(ert-deftest org-output-republishes-postprocessed-pages-without-copies ()
  (org-output-tests-with
    (make-directory "src")
    (let ((org-publish-project-alist
           '(("pages" :base-directory "src" :publishing-directory "out"
              :publishing-function org-md-publish-to-md
              :completion-function org-output-tests-finish))))
      (cl-letf (((symbol-function 'org-output-tests-finish)
                 (lambda (_) (write-region "footer" nil "out/a.md" t 'silent))))
        (dotimes (i 3)
          (org-output-tests-put "src/a.org" (format "* Draft %d\n" i))
          (org-publish "pages" t))
        (should (string-search "Draft 2" (org-output-tests-get "out/a.md")))
        (should-not (org-output-tests-kept))))))

(ert-deftest org-output-async-notifies-once-across-directory-aliases ()
  (org-output-tests-with
    (make-directory "out")
    (make-symbolic-link (expand-file-name "out") "alias")
    (org-output-tests-put "out/paper.tex" "manual")
    (org-export-to-file 'latex (expand-file-name "alias/paper.tex") t)
    (org-output-tests-wait)
    (should (equal '(1) (mapcar #'length org-output-tests-notes)))
    (should (string-search "paper.tex" (caar org-output-tests-notes)))
    (insert "New draft\n")
    (org-export-to-file 'latex "out/paper.tex")
    (should (equal '("manual") (org-output-tests-kept)))))

(ert-deftest org-output-lilypond-keeps-score-and-midi ()
  (org-output-tests-with
    (org-output-tests-put "score.pdf" "score")
    (org-output-tests-put "score.midi" "midi")
    (cl-letf (((symbol-function 'org-babel-eval)
               (lambda (_cmd _body)
                 (org-output-tests-put "score.pdf" "new")
                 (org-output-tests-put "score.midi" "new"))))
      (org-babel-lilypond-process-basic "" '((:file . "score.pdf"))))
    (should (equal '("midi" "score") (org-output-tests-kept)))))

(ert-deftest org-output-export-keeps-hand-edited-tikz ()
  (org-output-tests-with
    (org-output-tests-put "fig.tikz" "tuned")
    (insert "#+begin_src latex :file fig.tikz :results file :exports results\n\\draw (0,0);\n#+end_src\n")
    (let ((org-confirm-babel-evaluate nil)) (org-html-export-to-html))
    (should (equal "\\draw (0,0);" (org-output-tests-get "fig.tikz")))
    (should (equal '("tuned") (org-output-tests-kept)))))

(ert-deftest org-output-htlatex-missing-html-is-a-failure ()
  (org-output-tests-with
    (org-output-tests-put "fig.html" "manual")
    (let ((org-babel-latex-htlatex "true"))
      (should-error (org-babel-execute:latex "x" '((:file . "fig.html")))))
    (should (equal "manual" (org-output-tests-get "fig.html")))
    (should-not (org-output-tests-kept))))

(ert-deftest org-output-babel-failed-compilation-leaves-pdf-in-place ()
  (org-output-tests-with
    (org-output-tests-put "fig.pdf" "manual")
    (let ((org-latex-pdf-process '("false")))
      (should-error (org-babel-execute:latex "hello" '((:file . "fig.pdf")))))
    (should (equal "manual" (org-output-tests-get "fig.pdf")))
    (should-not (org-output-tests-kept))))

(ert-deftest org-output-async-failure-still-reports ()
  (org-output-tests-with
    (setq-local org-display--active t org-export-async-init-file (expand-file-name "init.el"))
    (org-output-tests-put org-export-async-init-file
                          "(setq org-export-backends '(html) org-latex-pdf-process '(\"false\"))
                           (add-hook 'org-export-before-processing-hook
                             (lambda (_) (when org-display--active (error \"Inherited display state\"))))")
    (org-output-tests-put "paper.tex" "manual")
    (let ((org-export-coding-system 'utf-8-dos)) (org-latex-export-to-pdf t))
    (org-output-tests-wait)
    (should (string-search "exited abnormally" org-output-tests-failure))
    (with-temp-buffer
      (insert-file-contents-literally "paper.tex")
      (should (string-search "\r\n" (buffer-string))))
    (should (equal '("manual") (org-output-tests-kept)))
    (should (equal '(1) (mapcar #'length org-output-tests-notes)))))

(ert-deftest org-output-refuses-a-corrupt-copy ()
  (org-output-tests-with
    (org-output-tests-put "paper.tex" "manual")
    (cl-letf (((symbol-function 'copy-file) (lambda (_from to &rest _) (org-output-tests-put to "broken"))))
      (should-error (org-latex-export-to-latex))
      (should (equal "manual" (org-output-tests-get "paper.tex"))))))

(ert-deftest org-output-unusable-state-keeps-edits-and-runs-finished-hook ()
  (org-output-tests-with
    (org-output-tests-put "state" "")
    (org-output-tests-put "paper.tex" "manual")
    (let* ((temporary-file-directory default-directory)
           (org-output--temporary nil) (org-babel-pre-tangle-hook nil) ran
           (org-babel-tangle-finished-hook (list (lambda () (setq ran t)))))
      (org-latex-export-to-latex)
      (let ((note (caar org-output-tests-notes)))
        (should (string-match "earlier version in \\(.*\\)" note))
        (let ((copy (match-string 1 note)))
          (should (file-in-directory-p copy temporary-file-directory))
          (insert "#+begin_src emacs-lisp :tangle new.el\n42\n#+end_src\n")
          (org-babel-tangle)
          (should ran)
          (should (equal "42\n" (org-output-tests-get "new.el")))
          (should (equal "manual" (org-output-tests-get copy))))))))

(ert-deftest org-output-killed-async-buffer-leaves-no-script-or-stack-entry ()
  (org-output-tests-with
    (let ((temporary-file-directory default-directory)
          (kill-buffer-query-functions nil))
      (org-latex-export-to-latex t)
      (let ((process (nth 2 (car org-export-stack-contents))))
        (kill-buffer (process-buffer process))
        (while (process-live-p process) (accept-process-output process 0.1))
        (accept-process-output process 0.1))
      (should-not (directory-files default-directory nil "org-export-process"))
      (should-not org-export-stack-contents))))

(ert-deftest org-output-keeps-odt-edit-during-conversion ()
  (org-output-tests-with
    (org-output-tests-put "paper.odt" "old ODT")
    (org-output-tests-put "paper.pdf" "old PDF")
    (let ((org-odt-convert-process "copy")
          (org-odt-convert-processes '(("copy" "cp %i %o; echo manual > %i")))
          (org-odt-preferred-output-format "pdf"))
      (org-odt-export-to-odt))
    (should (equal '(2) (mapcar #'length org-output-tests-notes)))
    (org-odt-export-to-odt)
    (should (equal '("manual\n" "old ODT" "old PDF") (org-output-tests-kept)))))

(ert-deftest org-output-compares-large-files-outside-the-vm ()
  (org-output-tests-with
    (let* ((data (make-string 8000001 ?x)) (sha (secure-hash 'sha256 data)))
      (org-output-tests-put "large" data)
      (copy-file "large" "same")
      (should (equal (list sha) (org-output--digests (list (expand-file-name "large")))))
      (let ((exec-path nil)) (should (equal (list sha) (org-output--digests (list (expand-file-name "large")))))))
    (cl-letf (((symbol-function 'insert-file-contents-literally)
               (if (or (executable-find "sha256sum") (executable-find "shasum"))
                   (lambda (&rest _) (error "Read a large file"))
                 (symbol-function 'insert-file-contents-literally))))
      (org-with-output "large" (copy-file "same" "large" t))
      (should-not org-output-tests-notes)
      (org-with-output "large" (write-region "edit" nil "large" t 'silent))
      (should (= 1 (length org-output-tests-notes))))))

(provide 'org-output-tests)
;;; org-output-tests.el ends here
