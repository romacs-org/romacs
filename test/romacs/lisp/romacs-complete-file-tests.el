;;; romacs-complete-file-tests.el --- File completion at point  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'romacs-complete)
(require 'romacs-fzf)
(require 'romacs-orderless)

(ert-deftest romacs-complete-file-component-around-point ()
  (require 'romacs-orderless)
  (let* ((dir (make-temp-file "complete-field" t))
         (default-directory (file-name-as-directory dir))
         (minibuffer-completion-table #'read-file-name-internal)
         (minibuffer-completion-predicate nil)
         (completion-category-defaults nil)
         (completion-category-overrides nil))
    (unwind-protect
        (progn
          (make-directory "libraries")
          (make-directory "lib")
          (dolist (style '(fzf orderless))
            (let* ((completion-styles (list style))
                   (end (completion-all-completions "li" minibuffer-completion-table nil 2)))
              (should (equal (sort (cl-loop while (consp end) collect (pop end)) #'string<) '("lib/" "libraries/")))
              (dolist (pt '(0 1 2))
                (with-temp-buffer
                  (insert "li/file")
                  (goto-char (1+ pt))
                  (romacs-complete--update)
                  (should (equal (sort (append romacs-complete--candidates nil) #'string<) '("lib/" "libraries/")))
                  (call-interactively #'romacs-complete-insert)
                  (should (member (buffer-string) '("lib/file" "libraries/file"))))))))
      (delete-directory dir t))))

(ert-deftest romacs-complete-long-names-keep-their-ends ()
  "Two names that differ at the end do so in the rows too, before their directory."
  (let* ((name (lambda (end) (concat "docs/" (propertize "the" 'face 'bold) (make-string 60 ?-) end ".csv")))
         (rows (mapcar (lambda (end) (romacs-complete--file-text (funcall name end) 30)) '("first" "second"))))
    (dolist (row rows)
      (should (string-suffix-p ".csv  docs/" row))
      (should (= (string-width row) (+ 30 (length "  docs/"))))
      (should (eq (get-text-property 0 'face row) 'bold))
      (should (eq (get-text-property (1- (length row)) 'face row) 'romacs-complete-directory)))
    (should-not (string= (car rows) (cadr rows)))
    (should (equal (romacs-complete--file-text "lib/" 30) "lib/"))))

(ert-deftest romacs-complete-a-wide-annotation-leaves-the-name ()
  (let ((note "  -rw-r--r-- 1 someone someone 12345 Dec 28 15:30"))
    (should (string-prefix-p "X importa…rt-2026.pdf  docs/  -rw"
                             (romacs-complete--format-candidate "docs/important-report-2026.pdf" "X " note 0 40 1 nil nil 'file)))
    ;; A name that fits is whole, whatever follows it.
    (should (string-prefix-p "X report.pdf  -rw" (romacs-complete--format-candidate "report.pdf" "X " note 0 40 1 nil nil 'file)))))

(ert-deftest romacs-complete-ret-inside-a-file-name ()
  (let* ((dir (file-name-as-directory (make-temp-file "complete-ret" t)))
         (default-directory dir)
         (file-name-history nil)
         (insert-default-directory nil)
         (completion-styles '(fzf))
         (completion-category-defaults nil)
         (completion-category-overrides nil)
         (file (expand-file-name "proj/src/main.rs"))
         (was-on romacs-complete-mode))
    (unwind-protect
        (cl-letf (((symbol-function 'frame-creation-function) #'romacs--create-frame))
          (romacs-complete-mode 1)
          (make-directory "proj/src" t)
          (write-region "" nil file nil 'quiet)
          (let ((read-path
                 (lambda (path motion &optional prefix)
                   ;; A trailing ! exposes RET leaving the prompt open.
                   (let ((executing-kbd-macro t)
                         (unread-command-events
                          (listify-key-sequence (vconcat (or prefix dir) path (kbd motion) [?! ?\M-\r]))))
                     (read-file-name "File: " dir)))))
            (should (equal (list (funcall read-path "proj/src/main.rs" "M-b M-b M-b RET")
                                 (funcall read-path "proj/src/main.rs" "C-a RET")
                                 (funcall read-path "proj/sr/main.rs" "M-b M-b M-b RET"))
                           (list file file file)))
            (with-environment-variables (("HOME" dir))
              (should (equal (list (funcall read-path "proj/src/new.rs" "C-a RET")
                                   (let ((completion-styles '(orderless)))
                                     (funcall read-path "proj/src/new.rs" "C-a RET" "~/")))
                             (list (expand-file-name "proj/src/new.rs") "~/proj/src/new.rs"))))
            (make-directory "proj/src2")
            (should (equal (funcall read-path "proj/src/main.rs" "M-b M-b M-b C-n RET")
                           (expand-file-name "proj/src2/main.rs")))
            (make-directory "lisp")
            (should (equal (cl-loop for completion-styles in '((fzf) (orderless))
                                    append (list (funcall read-path "li sp/README.md" "M-b M-b C-b RET")
                                                 (funcall read-path "li sp/README.md" "M-b M-b C-b TAB M-RET")))
                           (make-list 4 (expand-file-name "lisp/README.md"))))))
      (unless was-on (romacs-complete-mode -1))
      (delete-directory dir t))))

(ert-deftest romacs-complete-retries-an-unreadable-directory ()
  (let* ((dir (make-temp-file "complete-mode" t))
         (default-directory (file-name-as-directory dir))
         (completion-styles '(fzf)) (completion-category-defaults nil) (completion-category-overrides nil)
         (list-files (lambda () (completion-all-completions "found" #'read-file-name-internal #'file-exists-p 5))))
    (unwind-protect
        (progn
          (with-temp-file "found" (insert "here"))
          (set-file-modes dir #o100)
          (should-not (funcall list-files))
          (set-file-modes dir #o700)
          (should (equal (car (funcall list-files)) "found"))
          (set-file-modes dir #o100)
          (should-not (funcall list-files)))
      (set-file-modes dir #o700)
      (delete-directory dir t))))

(ert-deftest romacs-complete-top-keeps-the-first-tall-line-whole ()
  (with-temp-buffer
    ;; SMELL(test-stub): the batch frame has no pixel layout to query.
    (cl-letf (((symbol-function 'romacs-complete--row-cut)
               (lambda (_edge &optional above) (if above 25 19)))
              ((symbol-function 'frame-char-height) (lambda () 25)))
      (should (= (romacs-complete--snap-top 68 68) 87)))
    (should (= (romacs-complete--snap-top 68 68) 87))))

(ert-deftest romacs-complete-top-stays-over-a-banner ()
  (with-temp-buffer
    ;; SMELL(test-stub): the batch frame has no pixel layout to query.
    (cl-letf (((symbol-function 'romacs-complete--row-cut)
               (lambda (_edge &optional above) (if above 50 710))))
      (should (= (romacs-complete--snap-top 93 68) 93)))))

(defun romacs-complete-file-tests--preview ()
  (let (text romacs-complete--preview-job)
    (romacs-complete--buffer-preview (buffer-name) 80 18 (lambda (s) (setq text s)))
    (when romacs-complete--preview-job (isolate-await romacs-complete--preview-job))
    text))

(ert-deftest romacs-complete-preview-keeps-gaps-without-revealing-text ()
  (with-temp-buffer
    (insert "New agent" (propertize " " 'display '(space :width (40))) "a"
            (propertize "hidden" 'display "  ") "Browser"
            (propertize " " 'display '(space :align-to (- right 2))) "b"
            (propertize "hidden" 'display '((margin left-margin) " ")) "Mail"
            (propertize "secret" 'display "Button"))
    (should (string-suffix-p "New agent a  Browser b Mail" (romacs-complete-file-tests--preview)))))

(ert-deftest romacs-complete-preview-keeps-one-gap-across-faces ()
  (with-temp-buffer
    (insert "Before" (propertize "abc" 'display '(space :width 5)) "after")
    (put-text-property 8 9 'face 'bold)
    (should (string-suffix-p "Before after" (romacs-complete-file-tests--preview)))))

(ert-deftest romacs-complete-directory-preview-matches-the-row-icon ()
  (let ((romacs-icons-mode t) (romacs-icons--font t) (romacs-icons-ascii nil)
        (romacs-icons-source 'romacs) (romacs-icons-surfaces '(completion)))
    (should (string-prefix-p (concat (romacs-icons-for-completion 'file "/") "/  Directory")
                             (romacs-complete--file-snapshot "/" '(directory) 48 10)))
    (let ((icon (romacs-icons-for-completion 'file "menus/")))
      (should (string-prefix-p (concat icon "menus")
                               (romacs-complete--file-snapshot "/ui/menus" '(directory "menu.el") 48 10))))))

(ert-deftest romacs-complete-preview-omits-marked-spans ()
  (with-temp-buffer
    (insert "Before " (propertize "private-value" 'romacs-secret t) " after")
    (should (string-search "Before  after" (romacs-complete-file-tests--preview)))))

(ert-deftest romacs-complete-preview-refuses-a-marked-snapshot ()
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (let ((romacs-complete--preview-window (selected-window))
            (romacs-complete--preview-state (list (current-buffer) "a" 80 20)))
        (insert "previous")
        (romacs-complete--preview-draw romacs-complete--preview-state (propertize "private" 'romacs-secret t))
        (should (zerop (buffer-size)))))))

(ert-deftest romacs-complete-preview-omits-decrypted-buffers ()
  (require 'plstore)
  (require 'epa-hook)
  (dolist (owner '(plstore epa org-crypt))
    (with-temp-buffer
      (pcase owner
        ('plstore (plstore-mode) (text-mode))
        ('epa (setq-local epa-file--decrypted t))
        ('org-crypt (setq-local org-crypt--decrypted t)))
      (insert "private-value")
      (should-not (string-search "private-value" (romacs-complete-file-tests--preview))))))

(ert-deftest romacs-complete-preview-checks-the-target-of-an-open-symlink ()
  (let* ((dir (make-temp-file "picker" t))
         (file (expand-file-name ".netrc" dir))
         (alias (expand-file-name "alias.txt" dir)))
    (unwind-protect
        (progn
          (with-temp-file file (insert "machine example.org password private-value"))
          (make-symbolic-link file alias)
          (with-current-buffer (find-file-noselect alias t)
            (unwind-protect
                (should-not (string-search "private-value" (romacs-complete-file-tests--preview)))
              (kill-buffer))))
      (delete-directory dir t))))

(ert-deftest romacs-complete-keep-private-text-out-of-previews ()
  (require 'org)
  (require 'auth-source)
  (require 'romacs-pass)
  (let ((buffer (romacs-pass--edit-buffer "example/test")))
    (unwind-protect
        (with-current-buffer buffer
          (romacs-pass--edit-fill buffer "private-value\n")
          (should-not (string-match-p "private-value" (romacs-complete-file-tests--preview)))
          (rename-buffer "test-entry" t)
          (text-mode)
          (should-not (string-search "private-value" (romacs-complete-file-tests--preview)))
          (with-current-buffer (make-indirect-buffer buffer "test-indirect-entry")
            (should-not (string-search "private-value" (romacs-complete-file-tests--preview)))))
      (kill-buffer buffer)))
  (with-temp-buffer
    (insert "machine example.org login me password private-value\n")
    (setq-local buffer-file-name (expand-file-name "ordinary.txt"))
    (let ((authinfo-hide-elements nil)) (authinfo-mode))
    (text-mode)
    (should-not (string-match-p "private-value" (romacs-complete-file-tests--preview))))
  (with-temp-buffer
    (org-mode)
    (insert "* Heading\nfolded text\n* Next\n")
    (goto-char 1)
    (org-overview)
    (overlay-put (make-overlay 3 10) 'display "Label")
    (let ((text (romacs-complete-file-tests--preview)))
      (should (string-match-p "Next" text))
      (should-not (string-match-p "Heading\\|folded text" text)))))

(ert-deftest romacs-complete-file-quoted-preview ()
  (let* ((dir (file-name-as-directory (make-temp-file "picker" t)))
         (default-directory dir)
         (file (concat dir "a$b.txt")))
    (unwind-protect
        (progn
          (with-temp-file file (insert "on disk"))
          (with-current-buffer (find-file-noselect file)
            (unwind-protect
                (progn
                  (insert "unsaved")
                  (let ((romacs-complete--metadata '(metadata (category . file))) seen)
                    (romacs-complete--preview-provider)
                    (let ((name (car (completion-file-name-table (concat dir "a") nil t))))
                      (funcall romacs-complete--provider (concat "/nowhere/" dir name)
                               80 18 (lambda (s) (setq seen s))))
                    (should (string-match-p "unsaved" (or seen "")))))
              (set-buffer-modified-p nil)
              (kill-buffer))))
      (delete-directory dir t))))

(ert-deftest romacs-complete-preview-keeps-line-breaks ()
  (let ((text "- one\n- two\n\n| a | b |\n| c | d |\n"))
    (should (equal text (romacs-complete-preview-prose text)))))

(ert-deftest romacs-complete-preview-reflows-only-paragraphs ()
  (let ((line "This is a sentence.  The rest of the paragraph continues on the"))
    (should (equal (concat line " following line.")
                   (romacs-complete-preview-prose (concat line "\nfollowing line."))))
    (dolist (body (list "requirements\nnext" "cmake_minimum_required(VERSION 3)\nproject(example)"
                        "---\ntitle: Some text\nauthor: Someone\n---" "Title\n=====" "a | b\nc | d"
                        (concat line "  \nfollowing line.") (concat line "\nSCHEDULED: <2030-01-01>")
                        (concat "\\begin{align}\n" line "\nfollowing line.\n\\end{align}")
                        (concat line "\n[fn:example] A note") (concat line "\nC-x C-s\t\tsave-buffer")
                        (concat line "\nC-x C-s    save-buffer")
                        "- first\n- second\n  indented\n  example\n(fn X)\n\n```\ncode\nlines\n```"))
      (should (equal body (romacs-complete-preview-prose body))))))

(ert-deftest romacs-complete-preview-bounds-block-scan ()
  (with-temp-buffer
    (text-mode)
    (insert "#" (make-string 50000 ?x))
    (goto-char 4200)
    (let ((copy (symbol-function 'buffer-substring-no-properties)) (furthest 0))
      (cl-letf (((symbol-function 'buffer-substring-no-properties)
                 (lambda (start end)
                   (setq furthest (max furthest end))
                   (funcall copy start end))))
        (romacs-complete--buffer-text 18 #'ignore))
      (should (<= furthest (+ (point) 8192))))))

(ert-deftest romacs-complete-preview-inside-a-fence ()
  (with-temp-buffer
    (text-mode)
    (insert "```\na\nb\nc\nd\ne\nf\ng\nh\ni\n")
    (insert "This line of source code reaches the usual limit for prose wrapping\nwithout ending the block.\n```")
    (should (string-search "wrapping\nwithout" (romacs-complete-file-tests--preview)))))

(ert-deftest romacs-complete-preview-declared-greek ()
  (dolist (declaration '("# -*- coding: %s -*-\nΕλλάδα\n"
                         "Ελλάδα\n# Local Variables:\n# coding: %s\n# End:\n"
                         "<html><head><meta charset=\"%s\"></head>Ελλάδα</html>"
                         "<?xml version=\"1.0\" encoding=\"%s\"?><p>Ελλάδα</p>"))
    (dolist (coding '(iso-8859-7 windows-1253))
      (let* ((body (format declaration coding))
             (coding-system-for-write coding)
             (file (make-temp-file "preview" nil ".txt" body)))
        (unwind-protect
            (with-temp-buffer
              (romacs-media-preview-insert-text file 16384)
              (should (equal (buffer-string) body)))
          (delete-file file))))))

(ert-deftest romacs-complete-preview-declared-east-asian-text ()
  (dolist (sample '((euc-jp "日本語") (euc-kr "한국어") (gb2312 "简体字") (big5 "繁體字")))
    (let* ((coding-system-for-write (car sample))
           (body (format "# -*- coding: %s -*-\n%s\n" (car sample) (cadr sample)))
           (file (make-temp-file "preview" nil ".txt" body)))
      (unwind-protect
          (with-temp-buffer
            (romacs-media-preview-insert-text file 16384)
            (should (equal (buffer-string) body)))
        (delete-file file)))))

(ert-deftest romacs-complete-preview-signature-before-markdown ()
  (let ((file (make-temp-file "preview" nil ".md" "\ufeff# Title\n")))
    (unwind-protect
        (let ((text (cdr (romacs-complete--text-head file 11 "now" 10))))
          (should (equal text "# Title\n"))
          (should (get-text-property 2 'face text)))
      (delete-file file))))

(defun romacs-complete-file-tests--org-answers (body)
  (let ((file (make-temp-file "preview" nil ".org" body))
        romacs-complete--preview-job answers)
    (unwind-protect
        (progn
          (romacs-complete-preview-file
           file 60 22 (lambda (s) (push (substring s (+ 2 (string-search "\n\n" s))) answers)))
          (dotimes (_ 2)
            (when romacs-complete--preview-job (isolate-await romacs-complete--preview-job)))
          answers)
      (delete-file file))))

(ert-deftest romacs-complete-preview-org-first-paint ()
  (let* ((lines (make-list 5 "This paragraph wraps near the right margin of the original document."))
         (body (concat "* Intro\n" (string-join lines " ")))
         (answers (romacs-complete-file-tests--org-answers (concat "* Intro\n" (string-join lines "\n")))))
    (should (equal (car answers) body))
    (should (equal (cadr answers) body))
    (should-not (get-text-property 2 'face (cadr answers)))
    (should (get-text-property 2 'face (car answers)))))

(ert-deftest romacs-complete-preview-edited-buried-buffer ()
  (require 'romacs-markdown-mode)
  (save-window-excursion
    (with-temp-buffer
      (let ((source (current-buffer)))
        (switch-to-buffer source)
        (insert "## Former heading\n\n**Emphasis** removed\n\n# Still a heading\n")
        (romacs-markdown-mode)
        (font-lock-ensure)
        (bury-buffer)
        (with-current-buffer source
          (goto-char (point-min))
          (delete-char 3)
          (while (search-forward "**" nil t) (delete-char -2))
          (goto-char (point-min))
          (let ((text (romacs-complete-file-tests--preview)))
            (dolist (word '("Former" "Emphasis"))
              (should-not (get-text-property (string-search word text) 'face text)))
            (should (eq (get-text-property (string-search "Still" text) 'face text)
                        'romacs-markdown-heading-1))))))))

(ert-deftest romacs-complete-preview-markdown-link ()
  (require 'romacs-markdown-mode)
  (with-temp-buffer
    (romacs-markdown-mode)
    (insert "# Guide\nRead the [manual](docs/guide.md) first.\n")
    (let ((text (romacs-complete-file-tests--preview)))
      (should (get-text-property (string-search "Guide" text) 'face text))
      (should (string-search "Read the manual first." text)))))

(ert-deftest romacs-complete-preview-markdown-inside-fence ()
  (require 'romacs-markdown-mode)
  (with-temp-buffer
    (romacs-markdown-mode)
    (insert "```sh\n" (apply #'concat (make-list 10 "echo hello\n"))
            "# a shell comment\n```\n# Heading\n")
    (goto-char (point-min))
    (search-forward "shell")
    (let ((text (romacs-complete-file-tests--preview)))
      (should (eq (get-text-property (string-search "shell" text) 'face text) 'romacs-markdown-code-block))
      (should (eq (get-text-property (string-search "Heading" text) 'face text) 'romacs-markdown-heading-1)))))

(ert-deftest romacs-complete-preview-markdown-long-paragraph ()
  (with-temp-buffer
    (require 'romacs-markdown-mode)
    (romacs-markdown-mode)
    (insert "# Title\n" (string-join (make-list 40 "One more sentence.") " "))
    (let ((text (romacs-complete-file-tests--preview)))
      (should (get-text-property (string-search "Title" text) 'face text)))))

(ert-deftest romacs-complete-preview-long-org-file ()
  (let* ((body (concat "* Intro\n" (make-string 4100 ?x) "\n* Tail"))
         (text (car (romacs-complete-file-tests--org-answers body))))
    (should (get-text-property 2 'face text))
    (should (equal text body))
    (should-not (get-text-property (string-search "Tail" text) 'face text))))

(ert-deftest romacs-complete-preview-long-markdown-buffer ()
  (with-temp-buffer
    (require 'romacs-markdown-mode)
    (romacs-markdown-mode)
    (insert "# Intro\n" (make-string 4100 ?x) "\n# Tail")
    (goto-char (point-min))
    (let ((text (romacs-complete-file-tests--preview)))
      (should (get-text-property (string-search "Intro" text) 'face text))
      (should-not (get-text-property (string-search "Tail" text) 'face text)))))

(ert-deftest romacs-complete-preview-home-gaps ()
  (require 'romacs-landing)
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (romacs-landing)
      (romacs-page-show (romacs-landing--sections 1400 900))
      (let ((body (romacs-complete-file-tests--preview)))
        (should (string-search "\n\nOpen\n" body))
        (should (string-match-p "New agent a   .*Browser" body))))))

(ert-deftest romacs-complete-preview-wraps-messages ()
  (with-temp-buffer
    (insert "Started " (make-string 90 ?x) "/file\n")
    (messages-buffer-mode)
    (let ((body (romacs-complete-file-tests--preview)))
      (should (get-text-property (string-search "/file" body) 'romacs-preview-prose body)))))

(ert-deftest romacs-complete-preview-org-keeps-literal-text ()
  (let* ((body (concat "#+title: /path/\n#+author: /name/\n* Section\n:LOGBOOK:\nChecked /tmp/x/\n:END:\n"
                       "#+begin_src sh\nrm /tmp/z/ /tmp/y\n#+end_src\n: /output/\n\nA *bold* word.\n"))
         (answers (romacs-complete-file-tests--org-answers body))
         (text (car answers)))
    (should (equal text body))
    (should (get-text-property (string-search "bold" text) 'face text))
    (dolist (answer answers)
      (should (eq (get-text-property 0 'face answer) 'org-document-info-keyword))
      (should (eq (get-text-property (string-search "path" answer) 'face answer) 'org-document-title)))
    (dolist (word '("name" "tmp/x" "tmp/z" "output"))
      (should-not (get-text-property (string-search word text) 'face text)))))

(ert-deftest romacs-complete-preview-never-decodes-a-document-format ()
  (let* ((text "Content-Type: text/enriched\n\n<bold>Example</bold>\n")
         (file (make-temp-file "preview" nil ".txt" text)))
    (unwind-protect
        (with-temp-buffer
          (romacs-media-preview-insert-text file 1024)
          (should (equal (buffer-string) text)))
      (delete-file file))))

(ert-deftest romacs-complete-preview-ignores-coding-callbacks ()
  (let* ((text "# -*- coding: utf-7 -*-\nExample\n")
         (file (make-temp-file "preview" nil ".txt" text)))
    (unwind-protect
        (with-temp-buffer
          (let ((after-insert-file-functions (list (lambda (_) (ert-fail "Ran an insertion hook")))))
            (romacs-media-preview-insert-text file 1024))
          (should (equal (buffer-string) text)))
      (delete-file file))))

(ert-deftest romacs-complete-preview-colours-remapped-buffers ()
  (dolist (sample '((python-ts-mode "def example():\n    return 42\n")
                    (c-ts-mode "int example(void) { return 42; }\n")))
    (with-temp-buffer
      (insert (cadr sample))
      (funcall (car sample))
      (let ((text (romacs-complete-file-tests--preview)))
        (should (get-text-property (string-search "return" text) 'face text)))
      (should-not (text-property-not-all (point-min) (point-max) 'face nil)))))

(ert-deftest romacs-complete-preview-keeps-records-and-nested-fences ()
  (let ((line "This sentence is long enough to reach the margin where prose wraps"))
    (dolist (body (list (concat "+++\ntitle = " line "\ndate = x\n+++")
                        (concat "````\n```\n" line "\nx\n```\n````")
                        (concat "#+begin_src org\n#+begin_example\n#+end_example\n" line "\nx\n#+end_src")
                        (concat "2026-01-01 10:00:00 " line "\n2026-01-01 10:00:01 continued")
                        (concat "10:00:00 " line "\n10:00:01 continued")
                        (concat "https://example.org/" (make-string 60 ?a) "\nhttps://example.org/b")
                        (concat "a,b," (make-string 60 ?x) "\na,b,c")))
      (should (equal body (romacs-complete-preview-prose body))))))

(ert-deftest romacs-complete-preview-ignores-document-instructions ()
  (require 'org)
  (require 'savehist)
  (let (calls)
    (cl-letf (((symbol-function 'savehist-mode) (lambda (&rest _) (push 'mode calls)))
              ((symbol-function 'org-file-contents) (lambda (&rest _) (push 'read calls) "")))
      (romacs-complete--colour-head
       'org-mode "#+SETUPFILE: setup.org\n#+begin_src savehist\nexample\n#+end_src\n")
      (should-not calls))))

(ert-deftest romacs-complete-preview-leaves-markdown-fences-passive ()
  (require 'romacs-markdown-mode)
  (let ((text (romacs-complete--colour-head
               'romacs-markdown-mode "# Heading\n```elisp\n(defun example () nil)\n```\n")))
    (should (get-text-property (string-search "Heading" text) 'face text))
    (should (eq (get-text-property (string-search "example" text) 'face text)
                'romacs-markdown-code-block))))

(ert-deftest romacs-complete-preview-does-not-fold-at-startup ()
  (should (string-search "Body" (romacs-complete--colour-head 'org-mode "#+STARTUP: overview\n* Title\nBody\n"))))

(ert-deftest romacs-complete-preview-reuses-faces-at-end-of-buffer ()
  (with-temp-buffer
    (emacs-lisp-mode)
    (insert "(defun example () t)\n")
    (put-text-property (point-min) (point-max) 'fontified t)
    (let (romacs-complete--preview-job)
      (unwind-protect
          (progn (romacs-complete--buffer-text 10 #'ignore)
                 (should-not romacs-complete--preview-job))
        (romacs-complete--preview-stop)))))

(ert-deftest romacs-complete-preview-wraps-comments-but-clips-code ()
  (let ((body (with-temp-buffer
                (lisp-interaction-mode)
                (insert ";; A comment that needs another line\n(message \"A long line of code\")")
                (romacs-complete-file-tests--preview))))
    (save-window-excursion
      (with-temp-buffer
        (switch-to-buffer (current-buffer))
        (let ((romacs-complete--preview-window (selected-window))
              (romacs-complete--preview-state (list (current-buffer) "a" 18 20)))
          (romacs-complete--preview-draw romacs-complete--preview-state body)
          (should (string-search "needs another line\n" (buffer-string)))
          (should (string-suffix-p "…" (buffer-string)))
          (should (and word-wrap (not truncate-lines))))))))

(ert-deftest romacs-complete-preview-wraps-rust-comments ()
  (with-temp-buffer
    (let* ((body "/// A public item\n//! Inner documentation\n/* A block comment */")
           (text (romacs-complete--colour-head 'rust-ts-mode body)))
      (dolist (line (split-string text "\n"))
        (should (equal line (romacs-complete--code-line line 10)))))))

(ert-deftest romacs-complete-preview-wraps-c-comments ()
  (with-temp-buffer
    (let* ((body "//No leading space\n/* A block comment\n * on another line\n */\n/* short */ int answer = 42;")
           (lines (split-string (romacs-complete--colour-head 'c-ts-mode body) "\n")))
      (dolist (line (take 3 lines))
        (should (equal line (romacs-complete--code-line line 10))))
      (should (<= (string-width (romacs-complete--code-line (car (last lines)) 16)) 16)))))

(ert-deftest romacs-complete-preview-clips-comment-banners ()
  (with-temp-buffer
    (lisp-interaction-mode)
    (insert (make-string 40 ?\;))
    (let ((line (romacs-complete--visible-text (point-min) (point-max))))
      (should (<= (string-width (romacs-complete--code-line line 16)) 16)))))

(ert-deftest romacs-complete-preview-clips-code-with-an-ellipsis ()
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (let ((romacs-complete--preview-window (selected-window))
            (romacs-complete--preview-state (list (current-buffer) "a" 12 20)))
        (romacs-complete--preview-draw romacs-complete--preview-state "first\n  code in a long line\nlast")
        (should (equal (buffer-string) "first\n  code in a…\nlast"))))))

(ert-deftest romacs-complete-preview-page-starts-at-the-headline ()
  (require 'romacs-page)
  (with-temp-buffer
    (insert "Headline\nIntro\n")
    (dotimes (_ 10) (insert "Action\n"))
    (romacs-page-mode 1)
    (goto-char (point-max))
    (should (string-search "Headline" (romacs-complete-file-tests--preview)))))

(defun romacs-complete-file-tests--docstring (coloured)
  (with-temp-buffer
    (emacs-lisp-mode)
    (insert "(defun here (x)\n  \"Starts.\n" (apply #'concat (make-list 12 "Docstring words\n"))
            "Near the end.\"\n  (when x (setq y 1)))\n(defvar z 1)\n" (make-string 22 ?\n))
    (goto-char (point-min))
    (search-forward "Near")
    (when coloured
      (font-lock-ensure 1 (pos-eol 3))
      (put-text-property 1 (pos-eol 3) 'fontified t))
    (let ((text (romacs-complete-file-tests--preview)))
      (should (eq (get-text-property (string-search "Near" text) 'face text) 'font-lock-doc-face))
      (should (eq (get-text-property (string-search "when" text) 'face text) 'font-lock-keyword-face)))))

(ert-deftest romacs-complete-preview-preserves-docstring-context ()
  (romacs-complete-file-tests--docstring t))

(ert-deftest romacs-complete-preview-cold-docstring ()
  (romacs-complete-file-tests--docstring nil))

(ert-deftest romacs-complete-preview-keeps-deep-org-heading ()
  (with-temp-buffer
    (org-mode)
    (insert (make-string 5000 ?x) (make-string 10 ?\n) "* Shown\nmore\n")
    (goto-char (point-min))
    (search-forward "Shown")
    (font-lock-ensure (pos-bol) (pos-eol))
    (put-text-property (pos-bol) (pos-eol) 'fontified t)
    (let ((text (romacs-complete-file-tests--preview)))
      (should (equal (get-text-property (1- (point)) 'face)
                     (get-text-property (string-search "Shown" text) 'face text))))))

(ert-deftest romacs-complete-preview-org-pretty-scripts ()
  (with-temp-buffer
    (insert "E = mc^2 and H_2O\n")
    (org-mode)
    (setq-local org-pretty-entities t)
    (font-lock-ensure)
    (put-text-property 1 (point-max) 'fontified t)
    (should (string-search "E = mc2 and H2O" (romacs-complete-file-tests--preview)))))

(ert-deftest romacs-complete-preview-org-title-at-point ()
  (require 'org-presentation-blocks)
  (with-temp-buffer
    (insert "#+title: An ordinary title" (propertize "private" 'romacs-secret t) "\n\n* Principles\n")
    (org-mode)
    (goto-char (point-min))
    (org-presentation-blocks--reveal)
    (set-buffer-modified-p nil)
    (let ((before (buffer-string)) (tick (buffer-modified-tick))
          (body (romacs-complete-file-tests--preview)))
      (should (string-search "#+title: An ordinary title\n" body))
      (should (eq (get-text-property (string-search "Principles" body) 'face body) 'org-level-1))
      (should (equal-including-properties before (buffer-string)))
      (should (= (point-min) (point)))
      (should-not (buffer-modified-p))
      (should (= tick (buffer-modified-tick))))))

(ert-deftest romacs-complete-preview-keeps-emphasis-across-a-wrap ()
  (with-temp-buffer
    (org-mode)
    (insert "The same paragraph can start with words on the first *line of this long\nsentence* and end here.\n")
    (let ((body (romacs-complete-file-tests--preview)))
      (should (string-search "long sentence" body))
      (should (get-text-property (string-search "sentence" body) 'face body)))))

(ert-deftest romacs-complete-preview-colours-past-the-first-line ()
  (require 'romacs-markdown-mode)
  (with-temp-buffer
    (romacs-markdown-mode)
    (insert (propertize "Introduction" 'face 'bold) "\n\n# Section\n")
    (goto-char (point-min))
    (put-text-property (point-min) (pos-bol 2) 'fontified t)
    (let ((body (romacs-complete-file-tests--preview)))
      (should (eq (get-text-property (string-search "Introduction" body) 'face body) 'bold))
      (should (get-text-property (string-search "Section" body) 'face body)))))

(ert-deftest romacs-complete-preview-colours-an-unseen-buffer ()
  (require 'org)
  (with-temp-buffer
    (org-mode)
    (insert (propertize "Title" 'face 'org-document-title) "\n* Principles\n\nA *bold* word.\n")
    (let ((before (buffer-string)) (tick (buffer-modified-tick)) romacs-complete--preview-job text
          (org-mode-hook (list (lambda () (error "Preview ran the mode hook")))))
      (romacs-complete--buffer-preview (buffer-name) 50 12 (lambda (s) (setq text s)))
      (should (string-search "Principles" text))
      (when romacs-complete--preview-job (isolate-await romacs-complete--preview-job))
      (should (eq (get-text-property (string-search "Title" text) 'face text) 'org-document-title))
      (should (eq (get-text-property (string-search "Principles" text) 'face text) 'org-level-1))
      (should (string-search "A *bold* word." text))
      (should (get-text-property (string-search "bold" text) 'face text))
      (should (equal-including-properties before (buffer-string)))
      (should (= tick (buffer-modified-tick))))))

(ert-deftest romacs-complete-preview-bounds-dired-rows ()
  (require 'dired)
  (with-temp-buffer
    (insert (propertize (make-string 50000 ?x) 'dired-filename t))
    (goto-char 4200)
    (let ((major-mode 'dired-mode))
      (should (< (length (romacs-complete-file-tests--preview)) 13000))
      (should (= (point-max) 50001)))))

(ert-deftest romacs-complete-preview-directory-rows-match-dired ()
  (require 'dired)
  (let ((dir (make-temp-file "picker" t))
        (romacs-icons-mode t) (romacs-icons--font t) (romacs-icons-ascii nil)
        (romacs-icons-source 'romacs) (romacs-icons-surfaces '(completion)))
    (unwind-protect
        (progn
          (make-directory (expand-file-name "menus" dir))
          (with-current-buffer (dired-noselect dir)
            (unwind-protect
                (should (string-search (concat (romacs-icons-for-completion 'file "menus/") "menus/")
                                       (romacs-complete-file-tests--preview)))
              (kill-buffer))))
      (delete-directory dir t))))

(ert-deftest romacs-complete-preview-label-follows-the-pane ()
  (with-temp-buffer
    (use-local-map romacs-complete-map)
    (let ((romacs-complete--provider #'ignore) (romacs-complete--preview-limit 12)
          (romacs-complete--count-ov (make-overlay 1 1)))
      (romacs-complete--display-count)
      (should (string-suffix-p "hide preview" romacs-complete-count-hint))
      (setq romacs-complete--preview-limit nil)
      (romacs-complete--display-count)
      (should (string-suffix-p "C-c C-p preview" romacs-complete-count-hint)))))

(ert-deftest romacs-complete-private-files-need-no-read ()
  (dolist (name '(".authinfo" ".netrc" ".env.local" "id_ed25519" "client.key" "client.pem" "notes.gpg"
                  "id_ed25519_sk" "id_ecdsa_sk" ".git-credentials" ".pgpass" ".my.cnf" ".aws/credentials"
                  ".ssh/id_work" "#.authinfo#" "client.key~" "client.key.~3~" ".aws/#credentials#"))
    (let (text romacs-complete--preview-job)
      (unwind-protect
          (progn
            (romacs-complete-preview-file name 48 10 (lambda (s) (setq text s)))
            (should-not romacs-complete--preview-job)
            (should (string-search (file-name-nondirectory name) text)))
        (romacs-complete--preview-stop)))))

(ert-deftest romacs-complete-command-preview-leaves-room-for-the-key ()
  (with-temp-buffer
    (let ((romacs-complete--candidates ["add-change-log-entry-other-window"])
          (romacs-complete--metadata '(metadata (category . command)
                                               (affixation-function . read-extended-command--affixation)))
          (romacs-complete--preview-limit 18) (romacs-complete--total 1) (romacs-complete--index 0)
          (romacs-icons-mode t) (romacs-icons--font t) (romacs-icons-ascii nil)
          (romacs-icons-source 'romacs) (romacs-icons-surfaces '(completion)))
      ;; One column for the right margin, one for the end of the line.
      (let ((row (car (romacs-complete--panel-lines (- (romacs-complete--list-width 140) 2)))))
        (should (string-search "add-change-log-entry-other-window" row))
        (should (string-search "C-x 4 a" row)))
      (save-window-excursion
        (switch-to-buffer (current-buffer))
        (emacs-lisp-mode)
        (let* ((romacs-complete--list-columns nil)
               (romacs-complete--candidates ["elisp-eval-region-or-buffer"])
               (row (car (romacs-complete--panel-lines (- (romacs-complete--list-width 92) 2)))))
          (should (string-search "elisp-eval-region-or-buffer" row))
          (should (string-search "C-c C-e" row)))))))

(ert-deftest romacs-complete-preview-pages-follow-the-selection ()
  "Scrolling in both directions and replacing the names must agree with a fresh page."
  (with-temp-buffer
    (let ((romacs-complete--metadata '(metadata (category . file)))
          (romacs-complete--candidates ["a" "ax" "b" "c" "cx" "d"])
          (romacs-complete--total 6))
      (dolist (start '(0 1 4 3 0))
        (setq romacs-complete--index (1+ start))
        (let ((page (romacs-complete--preview-page start 2 40)))
          (should (= (car page) 1))
          (should (equal (cdr page)
                         (let (romacs-complete--page)
                           (cdr (romacs-complete--preview-page start 2 40)))))))
      (setq romacs-complete--candidates ["ax" "cx"] romacs-complete--total 2)
      (should (string-match-p "cx\n" (nth 3 (romacs-complete--preview-page 0 2 40)))))))

(ert-deftest romacs-complete-placement-old-preview-cannot-replace-new ()
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (let ((romacs-complete--preview-window (selected-window))
            (romacs-complete--preview-state (list (current-buffer) "a" 80 20)))
        (romacs-complete--preview-draw romacs-complete--preview-state "new")
        ;; Back at the same name after going elsewhere.
        (romacs-complete--preview-draw (copy-sequence romacs-complete--preview-state) "old")
        (should (equal (buffer-string) "new"))))))

(ert-deftest romacs-complete-file-previews-an-open-image ()
  (require 'image-mode)
  (let ((file (make-temp-file "picker" nil ".svg"
                              "<svg xmlns='http://www.w3.org/2000/svg' width='50' height='20'/>"))
        romacs-complete--preview-job result)
    (unwind-protect
        (with-current-buffer (find-file-noselect file)
          (unwind-protect
              (let ((major-mode 'image-mode) (image-transform-resize nil))
                (image-toggle-display-image)
                (romacs-complete-preview-file file 48 10 (lambda (s) (setq result s)))
                (when romacs-complete--preview-job (isolate-await romacs-complete--preview-job))
                (should (eq (car-safe result) 'image))
                (set-buffer-modified-p t)
                (should (stringp (romacs-complete-file-tests--preview))))
            (set-buffer-modified-p nil)
            (kill-buffer)))
      (delete-file file))))

(ert-deftest romacs-complete-file-image-fits-pane ()
  "Constrain both axes and let the image keep its own aspect ratio."
  (let ((file (make-temp-file "picker" nil ".svg"
                              "<svg xmlns='http://www.w3.org/2000/svg' width='1600' height='800'/>")))
    (unwind-protect
        (dolist (size '((20 . 60) (60 . 8)))
          (let* ((frame (selected-frame))
                 (image (romacs-complete--image file 'svg frame (car size) (cdr size)))
                 (props (cdr image))
                 (width (* (car size) (frame-char-width frame)))
                 (height (* (1- (cdr size)) (frame-char-height frame))))
            (should (<= 1 (plist-get props :max-width) width))
            (should (<= 1 (plist-get props :max-height) height))
            (should-not (or (plist-get props :width) (plist-get props :height)))
            (when (display-graphic-p)
              (pcase-let ((`(,w . ,h) (image-size image t)))
                (should (and (<= w width) (<= h height) (<= (abs (- w (* 2 h))) 1)))))))
      (delete-file file))))

;;; romacs-complete-file-tests.el ends here
