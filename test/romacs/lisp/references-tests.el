;;; references-tests.el --- Bibliography through Org  -*- lexical-binding: t; -*-

(require 'ert)
(require 'org)
(require 'oc-basic)
(require 'ox-html)
(require 'ox-ascii)

(ert-deftest references-recover-duplicates-and-resolve ()
  (let* ((file (make-temp-file "refs-" nil ".bib"
                               (concat "@book{k,title={one\n@book{hidden,title={two}}\nend}}\n"
                                       "@book{broken,title={unclosed\n"
                                       "@string{p=\"Ac\" # {me}}\n"
                                       "@book{k,author={M{\\\"u}ller, Ada},publisher=p}\n"
                                       "@inbook{child,title={Ελληνικά},crossref={k}}\n")))
         (org-cite-global-bibliography (list file)))
    (unwind-protect
        (with-temp-buffer
          (org-mode)
          (should (member "child" (org-cite-basic--all-keys)))
          (let* ((files (list file))
                 (rows (plist-get (references-rows files) :rows))
                 (child (references-entry files "child")))
            (should (equal (mapcar (lambda (r) (plist-get r :key)) rows) '("k" "k" "child")))
            (should (equal (alist-get 'author child) "Ada Müller"))
            (should (equal (alist-get 'publisher child) "Acme"))
            (should (equal (alist-get 'title child) "Ελληνικά"))
            (should (string-match-p "hidden" (alist-get 'title (references-entry files (plist-get (car rows) :id)))))
            (should (= (plist-get (car (references-problems files)) :line) 4))))
      (delete-file file))))

(ert-deftest references-buffer-beats-outstanding-disk-read ()
  (let* ((file (make-temp-file "refs-" nil ".bib" "@book{k,title={Disk}}\n"))
         (files (list file))
         (org-cite-global-bibliography files)
         (buffer (find-file-noselect file)))
    (unwind-protect
        (progn
          (references-open files 'refresh)
          (with-current-buffer buffer
            (goto-char (point-min))
            (search-forward "Disk")
            (replace-match "Draft"))
          (should (equal "Draft" (alist-get 'title (org-cite-basic--get-entry "k"))))
          (let ((id (plist-get (car (plist-get (references-rows files) :rows)) :id)))
            (with-current-buffer buffer
              (goto-char (point-min))
              (search-forward "Draft")
              (replace-match "Revised"))
            (should (equal "Revised" (alist-get 'title (references-entry files "k"))))
            (with-current-buffer buffer (set-buffer-modified-p nil))
            (should-error (references-entry files id))
            (should (equal "Disk" (alist-get 'title (references-entry files "k"))))
            (delete-file file)
            (should (references-problems files))
            (should (equal "Disk" (alist-get 'title (references-entry files "k"))))))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer (set-buffer-modified-p nil))
        (kill-buffer buffer))
      (when (file-exists-p file) (delete-file file)))))

(ert-deftest references-activation-pending-then-absent ()
  (let* ((file (make-temp-file "refs-" nil ".bib" "@book{k,title={Disk}}\n"))
         (org-cite-global-bibliography (list file)))
    (unwind-protect
        (with-temp-buffer
          (insert "See [cite:@missing].\n")
          (org-mode)
          (let* ((cite (car (org-element-map (org-element-parse-buffer) 'citation #'identity)))
                 (beg (car (org-cite-key-boundaries (car (org-cite-get-references cite))))))
            (org-cite-basic-activate cite)
            (should-not (memq 'error (ensure-list (get-text-property beg 'face))))
            (should (equal (get-text-property beg 'help-echo) "Bibliography pending"))
            (cancel-timer org-cite-basic--timer)
            (references-open (list file))
            (org-cite-basic--refresh (current-buffer))
            (org-cite-basic-activate cite)
            (should-not (equal (get-text-property beg 'help-echo) "Bibliography pending"))
            (should (memq 'error (ensure-list (get-text-property beg 'face))))))
      (delete-file file))))

(ert-deftest references-json-precedence-and-tied-completions ()
  (let* ((bib (make-temp-file "refs-" nil ".bib"
                              "@book{k,title={Old}}\n@book{b,title={Same}}\n"))
         (json (make-temp-file "refs-" nil ".json" "[{\"id\":\"k\",\"title\":\"Same\"}]"))
         (org-cite-global-bibliography (list bib json)))
    (unwind-protect
        (with-temp-buffer
          (org-mode)
          (should (equal (alist-get 'title (org-cite-basic--get-entry "k")) "Same"))
          (let* ((table (org-cite-basic--key-completion-table))
                 (matches (all-completions "" table)))
            (should (try-completion "Sam" table))
            (should (test-completion (car matches) table))
            (should (= 2 (length matches)))
            (should (equal (sort (mapcar #'org-cite-basic--choice matches) #'string<) '("b" "k")))))
      (delete-file bib)
      (delete-file json))))

(ert-deftest references-basic-export ()
  (let* ((file (make-temp-file "refs-" nil ".bib"
                               (concat "@string{pub = \"Acme\"}\n"
                                       "@book{k, author={M{\\\"u}ller, Ada and Beta, John}, "
                                       "title={A {Book} Ελληνικά}, publisher=pub, year=2020}\n"
                                       "@article{b, author={Smith, Bob}, title=\"Research\", year=2021}\n")))
         (org-cite-global-bibliography (list file))
         (org-cite-export-processors '((t basic)))
         (text "A [cite:@k;@b].\n\n#+print_bibliography:\n"))
    (unwind-protect
        (progn
          (should (equal (org-export-string-as text 'ascii t)
                         (concat "A (M{\\\"u}ller, Ada and Beta, John, 2020, Smith, Bob, 2021).\n\n"
                                 "M{\\\"u}ller, Ada and Beta, John (2020). /A Book Ελληνικά/, Acme.\n\n"
                                 "Smith, Bob (2021). /Research/.\n")))
          (should (equal (org-export-string-as text 'html t)
                         (concat "<p>\nA (M{\\\"u}ller, Ada and Beta, John, 2020, Smith, Bob, 2021).\n</p>\n\n"
                                 "<p>\nM{\\\"u}ller, Ada and Beta, John (2020). <i>A Book Ελληνικά</i>, Acme.</p>\n\n"
                                 "<p>\nSmith, Bob (2021). <i>Research</i>.</p>\n"))))
      (delete-file file))))

(ert-deftest references-coding-and-dialect ()
  (let* ((body "% -*- coding: iso-latin-1 -*-\r\n@online{web,title={café}}\r\n")
         (coding-system-for-write 'iso-latin-1-unix)
         (bib (make-temp-file "refs-" nil ".bib" body))
         (tex (make-temp-file "refs-" nil ".bibtex" body))
         (org-cite-global-bibliography (list bib tex)))
    (unwind-protect
        (with-temp-buffer
          (org-mode)
          (should (equal "café" (alist-get 'title (org-cite-basic--get-entry "web"))))
          (let ((rows (plist-get (references-rows (list bib)) :rows)))
            (should (= (plist-get (car rows) :line) 2))
            (should (equal (plist-get (car rows) :title) "café")))
          (should-not (references-entry (list tex) "web")))
      (delete-file bib)
      (delete-file tex))))

(ert-deftest references-cursor-and-completion-cross-page-boundary ()
  (require 'romacs-fzf)
  (let* ((file (make-temp-file "refs-" nil ".bib"))
         (org-cite-global-bibliography (list file)))
    (unwind-protect
        (with-temp-buffer
          (org-mode)
          (with-temp-file file
            (dotimes (i 150)
              (insert (format "@book{key%d,author={Author%d},year=%d,title={Number %d}}\n"
                              i i (+ 1800 i) i))))
          (let ((page (references-rows (list file))) keys)
            (while page
              (dolist (row (plist-get page :rows)) (push (plist-get row :key) keys))
              (setq page (and (plist-get page :cursor)
                              (references-rows nil (plist-get page :cursor)))))
            (should (= (length keys) 150))
            (should (equal (car keys) "key149")))
          (let ((table (org-cite-basic--key-completion-table)))
            (dolist (pair '((fzf "Author149") (fzf "Number 149") (fzf "1949")
                            (substring "thor149") (flex "Athr149") (fzf "key149")))
              (let* ((completion-styles (list (car pair)))
                     (q (cadr pair))
                     (hits (completion-all-completions q table nil (length q))))
                (should (equal (org-cite-basic--choice (car hits)) "key149"))))))
      (delete-file file))))

(ert-deftest references-font-lock-flushes-on-publication ()
  (let* ((file (make-temp-file "refs-" nil ".bib" "@book{k,title={Disk}}\n"))
         (org-cite-global-bibliography (list file))
         (flushes 0))
    (unwind-protect
        (with-temp-buffer
          (insert "See [cite:@k].\n")
          (org-mode)
          (setq-local org-romacs-native-engine nil)
          (font-lock-set-defaults)
          (font-lock-fontify-region (point-min) (point-max))
          (should (equal (get-text-property 12 'help-echo) "Bibliography pending"))
          (cl-letf (((symbol-function 'font-lock-flush)
                     (lambda (&rest _) (cl-incf flushes))))
            (dotimes (_ 2)
              (cancel-timer org-cite-basic--timer)
              (references-open (list file))
              (org-cite-basic--refresh (current-buffer))
              (font-lock-fontify-region (point-min) (point-max))
              (should (string-match-p "Disk" (get-text-property 12 'help-echo)))
              (goto-char (point-max))
              (insert "x")
              (font-lock-fontify-region (point-min) (point-max)))
            (should (= flushes 1)))
          (when org-cite-basic--timer (cancel-timer org-cite-basic--timer)))
      (delete-file file))))

(ert-deftest references-decoding-follows-file-reader ()
  (dolist (coding '(iso-8859-7 windows-1253 utf-16le-with-signature))
    (let* ((coding-system-for-write coding)
           (file (make-temp-file "refs-" nil ".bib"
                                 (concat (when (eq coding 'iso-8859-7)
                                           "% -*- coding: iso-8859-7 -*-\r\n")
                                         "@book{k,title={Ελληνικά}}\r\n")))
           (file-coding-system-alist (and (eq coding 'windows-1253)
                                          '(("\\.bib\\'" . windows-1253)))))
      (unwind-protect
          (should (equal (alist-get 'title (references-entry (list file) "k")) "Ελληνικά"))
        (delete-file file)))))

(ert-deftest references-broken-reload-retains-the-last-publication ()
  (let* ((file (make-temp-file "refs-" nil ".bib" "@book{k,title={Disk}}\n"))
         (files (list file)))
    (unwind-protect
        (progn
          (should (references-entry files "k"))
          (with-temp-file file (insert "@book{k,title={Broken\n"))
          (should (references-problems files))
          (should (equal "Disk" (alist-get 'title (references-entry files "k")))))
      (delete-file file))))

;;; references-tests.el ends here
