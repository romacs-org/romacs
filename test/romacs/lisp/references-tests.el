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
          (let* ((files (list file))
                 (rows (plist-get (references-rows files) :rows))
                 (child (references-entry files "child")))
            (should (equal (mapcar (lambda (r) (plist-get r :key)) rows) '("k" "k" "child")))
            (let ((matches (all-completions "" (org-cite-basic--key-completion-table))))
              (should (equal (sort (mapcar #'org-cite-basic--choice matches) #'string<)
                             '("child" "k"))))
            (should (equal (alist-get 'author child) "Müller, Ada"))
            (should (equal (alist-get 'publisher child) "Acme"))
            (should (equal (alist-get 'title child) "Ελληνικά"))
            (should (string-match-p "hidden" (alist-get 'title (references-entry files (plist-get (car rows) :id)))))
            (should (= (plist-get (car (references-problems files)) :line) 4))))
      (delete-file file))))

(ert-deftest references-recover-entry-after-stray-opener ()
  (dolist (entry '("@book{valid,title={A real book},author={Jones, Tom},year=2000}"
                   "@book(valid,title={A real book},author={Jones, Tom},year=2000)"))
    (let* ((file (make-temp-file "refs-" nil ".bib" (concat "@article{\n" entry)))
           (org-cite-global-bibliography (list file)))
      (unwind-protect
          (let ((out (org-export-string-as "[cite:@valid]\n\n#+print_bibliography:" 'ascii t)))
            (should (string-search "(Jones, Tom, 2000)" out))
            (should (string-search "A real book" out))
            (should (equal "A real book" (alist-get 'title (references-entry (list file) "valid"))))
            (should (equal '(1) (mapcar (lambda (p) (plist-get p :line))
                                        (references-problems (list file))))))
        (delete-file file)))))

(ert-deftest references-buffer-beats-outstanding-disk-read ()
  (let* ((file (make-temp-file "refs-" nil ".bib" "@book{k,title={Disk}}\n"))
         (files (list file))
         (org-cite-global-bibliography files)
         (alias (concat file ".link.bib"))
         (buffer (find-file-noselect file)))
    (unwind-protect
        (progn
          (references-open files 'refresh)
          (with-current-buffer buffer
            (goto-char (point-min))
            (search-forward "Disk")
            (replace-match "Draft"))
          (should (equal "Draft" (alist-get 'title (org-cite-basic--get-entry "k"))))
          (make-symbolic-link file alias)
          (should (equal "Draft" (alist-get 'title (references-entry (list alias) "k"))))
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
      (when (file-symlink-p alias) (delete-file alias))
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
            (cancel-timer org-cite-basic--timer)
            (org-cite-basic--refresh (current-buffer) 'refresh)
            (should (timerp org-cite-basic--timer))
            (dotimes (_ 2)
              (cancel-timer org-cite-basic--timer)
              (references-open (list file))
              (org-cite-basic--refresh (current-buffer))
              (font-lock-fontify-region (point-min) (point-max))
              (should (string-match-p "Disk" (get-text-property 12 'help-echo)))
              (goto-char (point-max))
              (insert "x")
              (font-lock-fontify-region (point-min) (point-max)))
            (should (= flushes 1))
            (references--trim 0 0)
            (font-lock-fontify-region (point-min) (point-max))
            (should (equal "Bibliography pending" (get-text-property 12 'help-echo)))
            (cancel-timer org-cite-basic--timer)
            (references-open (list file))
            (org-cite-basic--refresh (current-buffer))
            (should (= flushes 2))
            (font-lock-fontify-region (point-min) (point-max))
            (should (string-match-p "Disk" (get-text-property 12 'help-echo))))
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
          (let ((reads 0) (read-file (symbol-function 'insert-file-contents)))
            (cl-letf (((symbol-function 'insert-file-contents)
                       (lambda (&rest args) (cl-incf reads) (apply read-file args))))
              (dotimes (_ 2)
                (should (equal (alist-get 'title (references-entry (list file) "k")) "Ελληνικά"))))
            (should (= reads 1)))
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

(defun references-tests--byte (byte cookie expected)
  (let* ((file (make-temp-file "refs-" nil ".bib"))
         (org-cite-global-bibliography (list file)))
    (unwind-protect
        (progn
          (let ((coding-system-for-write 'no-conversion))
            (with-temp-file file
              (set-buffer-multibyte nil)
              (insert cookie)
              (dotimes (i 200)
                (insert (format "@book{k%d,author={A},year=2000,title={caf" i)
                        (if (= i 99) (unibyte-string byte) "e") "}}\n"))))
          (let* ((sources (references-open (list file)))
                 (issues (references-problems (list file))))
            (should (= (length (references-keys (car sources))) 200))
            (should (equal (alist-get 'title (references-lookup (car sources) "k99")) expected))
            (should (equal (plist-get (car issues) :line) 101)))
          (let ((warned 0) (original (symbol-function 'message)))
            (cl-letf (((symbol-function 'message)
                       (lambda (format &rest args)
                         (when (and format (string-search file (apply #'format format args)))
                           (cl-incf warned))
                         (apply original format args))))
              (should-not (string-search "??" (org-export-string-as "[cite:@k1] [cite:@k99] [cite:@k199]" 'ascii t))))
            (should (= warned 1))))
      (delete-file file))))

(ert-deftest references-bad-byte-keeps-neighbours ()
  (references-tests--byte 233 "% plain\n" "café")
  (references-tests--byte 233 "% Encoding: ISO8859_1\n" "café")
  (references-tests--byte 128 "% plain\n" "caf�")
  (references-tests--byte 0 "% plain\n" "caf�")
  (references-tests--byte 233 "% -*- coding: utf-8 -*-\n" "caf�"))

(ert-deftest references-handler-is-explicit-only ()
  (let* ((file "/remote:example.bib")
         (org-cite-global-bibliography (list file))
         (file-name-handler-alist
          file-name-handler-alist)
         (reads 0) blocked
         (handler (lambda (op &rest _)
                    (when blocked (ert-fail op))
                    (pcase op
                      ('file-attributes '(nil 1 1 1 nil 10 10 18 nil nil 1 2))
                      ('insert-file-contents (cl-incf reads) (insert "@book{k,title={Remote}}")
                                             (list file 23))
                      ('get-file-buffer nil)
                      (_ file)))))
    (push (cons "\\`/remote:" handler) file-name-handler-alist)
    (with-temp-buffer
      (insert "See [cite:@k].\n")
      (org-mode)
      (setq blocked t)
      (cl-letf (((symbol-function 'sleep-for) (lambda (&rest _) (ert-fail 'wait))))
        (let ((cite (car (org-element-map (org-element-parse-buffer) 'citation #'identity))))
          (org-cite-basic-activate cite)
          (cancel-timer org-cite-basic--timer)
          (org-cite-basic--refresh (current-buffer) 'refresh)
          (should-not org-cite-basic--timer)
          (org-cite-basic-activate cite)
          (should (equal (get-text-property 12 'help-echo)
                         "Not read yet: complete or export to read it"))
          (should-not (memq 'error (ensure-list (get-text-property 12 'face))))))
      (setq blocked nil)
      (dotimes (_ 2) (should (equal "Remote" (alist-get 'title (references-entry (list file) "k")))))
      (should (= reads 1)))))

(ert-deftest references-cursors-outlive-collection-and-eviction ()
  (let ((file (make-temp-file "refs-" nil ".bib")))
    (unwind-protect
        (progn
          (with-temp-file file
            (dotimes (i 80) (insert (format "@book{k%d,title={A%d}}\n" i i))))
          (let* ((page (with-temp-buffer (references-rows (list file))))
                 (id (plist-get (car (plist-get page :rows)) :id))
                 (cursor (plist-get page :cursor)))
            (garbage-collect)
            (should (equal "A0" (alist-get 'title (references-entry nil id))))
            (references--trim 0 0)
            (should (= 16 (length (plist-get (references-rows nil cursor) :rows))))
            (references--trim 0 0)
            (should (equal "A0" (alist-get 'title (references-entry nil id))))
            (with-temp-file file (insert "@book{k0,title={Changed}}"))
            (should-error (references-entry nil id) :type 'user-error)
            (should-error (references-rows nil cursor) :type 'user-error)))
      (delete-file file))))

(ert-deftest references-export-keeps-the-cited-text ()
  (let* ((file (make-temp-file "refs-" nil ".bib"
                               "@book{k,author={A},year=1}\n@book{b,author={Before},year=2}\n"))
         (org-cite-global-bibliography (list file))
         (change (lambda (&rest _)
                   (with-temp-file file (insert "@book{b,author={After},year=3}"))
                   (references-open (list file)))))
    (unwind-protect
        (progn
          (advice-add 'org-cite-basic-export-citation :after change)
          (should (string-search "Before" (org-export-string-as "[cite:@k] [cite:@b]" 'ascii t))))
      (advice-remove 'org-cite-basic-export-citation change)
      (delete-file file))))

(ert-deftest references-completion-follows-a-new-publication ()
  (let* ((file (make-temp-file "refs-" nil ".bib" "@book{k,title={Old}}"))
         (org-cite-global-bibliography (list file)))
    (unwind-protect
        (with-temp-buffer
          (org-mode)
          (let ((table (org-cite-basic--key-completion-table)))
            (should (string-search "Old" (car (all-completions "" table))))
            (with-temp-file file (insert "@book{k,title={New}}"))
            (references-open (list file))
            (should (string-search "New" (car (all-completions "" table))))))
      (delete-file file))))

(ert-deftest references-exact-key-does-not-hide-names-or-longer-keys ()
  (require 'romacs-fzf)
  (let* ((file (make-temp-file "refs-" nil ".bib"
                               "@book{knuth84,author={Smith, Ann and Jones, Bob}}\n@book{knuth,title={K}}"))
         (org-cite-global-bibliography (list file)))
    (unwind-protect
        (with-temp-buffer
          (org-mode)
          (let ((table (org-cite-basic--key-completion-table)))
            (should (equal (mapcar #'org-cite-basic--choice (all-completions "knuth" table))
                           '("knuth" "knuth84")))
            (should (test-completion "knuth" table))
            (should (equal "knuth" (try-completion "knuth" table)))
            (should (eq t (try-completion "knuth84" table)))
            (should (string-search "Smith, Ann and Jones, Bob"
                                   (car (all-completions "Smith, Ann" table))))
            (with-temp-file file
              (dotimes (i 92) (insert (format "@book{knuth%d,author={Knuth, Don}}\n" i)))
              (insert "@book{knuth,title={Very long title without a matching author}}"))
            (references-open (list file))
            (should (equal "knuth" (org-cite-basic--choice (car (all-completions "knuth" table)))))
            (let* ((completion-styles '(fzf))
                   (matches (completion-all-completions "knuth" table nil 5))
                   (metadata (completion-metadata "knuth" table nil)))
              (should (equal "knuth" (org-cite-basic--choice (car matches))))
              (should (string-search "Very long title"
                                     (funcall (completion-metadata-get metadata 'annotation-function)
                                              (car matches)))))))
      (delete-file file))))

(ert-deftest references-utf8-ignores-cookie-and-keeps-raw-edits ()
  (let* ((coding-system-for-write 'utf-8-with-signature)
         (file (make-temp-file "refs-" nil ".bib"
                               "% -*- coding: iso-8859-7 -*-\n@book{k,title={Ελλάδα}}\n"))
         (files (list file)) buffer)
    (unwind-protect
        (progn
          (should (equal "Ελλάδα" (alist-get 'title (references-entry files "k"))))
          (setq buffer (find-file-noselect file))
          (with-current-buffer buffer
            (erase-buffer)
            (insert "@book{k,title={A" (unibyte-string 128) "}}\n@book{b,title={B}}"))
          (should (equal "A�" (alist-get 'title (references-entry files "k"))))
          (should (equal "B" (alist-get 'title (references-entry files "b"))))
          (should (equal 1 (plist-get (car (references-problems files)) :line))))
      (when buffer
        (with-current-buffer buffer (set-buffer-modified-p nil))
        (kill-buffer buffer))
      (delete-file file))))

(ert-deftest references-json-reuses-rows-until-the-text-changes ()
  (let* ((file (make-temp-file "refs-" nil ".json" "[{\"id\":\"a\",\"title\":\"Old\"}]"))
         (files (list file)))
    (unwind-protect
        (let ((row (car (references-matches (references-open files) "Old"))))
          (should row)
          (should (eq row (car (references-matches (references-open files) "a"))))
          (with-temp-file file (insert "[{\"id\":\"a\",\"title\":\"New\"}]"))
          (should (equal "New" (plist-get (car (references-matches (references-open files) "a")) :title))))
      (delete-file file))))

(ert-deftest references-return-accepts-literal-candidates ()
  (require 'romacs-complete)
  (require 'romacs-fzf)
  (let ((on romacs-complete-mode) (completion-styles '(fzf))
        (titles '(("math" "Decay of $\\beta$") ("bang" "Hello !World") ("hat" "^Caret start")
                  ("papa2019" "[Kidney transplantation in Greece]")
                  ("Goldstein[85]" "Journal\n[revised]"))))
    (unwind-protect
        (cl-letf (((symbol-function 'frame-creation-function) #'romacs--create-frame))
          (romacs-complete-mode 1)
          (dolist (ext '(".bib" ".json"))
            (let* ((file (make-temp-file "refs-" nil ext))
                   (org-cite-global-bibliography (list file)))
              (unwind-protect
                  (with-temp-buffer
                    (with-temp-file file
                      (if (equal ext ".json")
                          (insert (json-encode
                                   (vconcat (mapcar (lambda (p) (list :id (car p) :title (cadr p)))
                                                    titles))))
                        (dolist (p titles) (insert (format "@book{%s,title={%s}}\n" (car p) (cadr p))))))
                    (org-mode)
                    (let ((table (org-cite-basic--key-completion-table)))
                      (should (= (length (all-completions "" table)) (length titles)))
                      (dolist (s (all-completions "" table))
                        (should (test-completion s table))
                        (should (eq t (try-completion s table))))
                      (dolist (pair '(("decay" "math") ("hello" "bang") ("start" "hat")
                                      ("kidney" "papa2019") ("journal" "Goldstein[85]")))
                        (let ((label (car (all-completions (car pair) table))))
                          (should (equal (org-cite-basic--choice label) (cadr pair)))
                          (should (equal (org-cite-basic--choice (substring-no-properties label)) (cadr pair))))
                        (let ((executing-kbd-macro t)
                              (unread-command-events (append (car pair) '(?\r ?\C-g))))
                          (should (equal (org-cite-basic--complete-key) (cadr pair)))))))
                (delete-file file)))))
      (unless on (romacs-complete-mode -1)))))

(ert-deftest references-damage-preserves-surrounding-utf8 ()
  (let* ((file (make-temp-file "refs-" nil ".bib"))
         (files (list file)) (coding-system-for-write 'no-conversion))
    (unwind-protect
        (progn
          (pcase-dolist (`(,title ,bytes ,header ,expected)
                         '(("Ελληνικά" "\351" "" "�")
                           ("Ελληνικά" "\0" "" "�")
                           ("Ελληνικά" "\0\e" "" "�\e")
                           ("Müller Ελληνικά" "\200" "% Encoding: ISO8859_7\n" "�")))
            (with-temp-file file
              (set-buffer-multibyte nil)
              (insert header (encode-coding-string (format "@book{k,title={%s}}\n" title) 'utf-8)
                      "@book{bad,title={before" bytes "after}}\n"))
            (should (equal title (alist-get 'title (references-entry files "k"))))
            (should (equal (concat "before" expected "after")
                           (alist-get 'title (references-entry files "bad"))))
            (should (equal (mapcar (lambda (p) (plist-get p :line)) (references-problems files))
                           (list (if (equal header "") 2 3)))))
          (let ((bytes (encode-coding-string "Ελληνική σύνταξη" 'iso-8859-7)))
            (with-temp-file file
              (set-buffer-multibyte nil)
              (insert "@book{k,title={" bytes "}}\n"))
            (should (equal (alist-get 'title (references-entry files "k"))
                           (with-temp-buffer
                             (insert-file-contents file)
                             (decode-coding-string bytes last-coding-system-used))))))
      (delete-file file))))

(ert-deftest references-legacy-cookies-and-utf8-majority ()
  (let* ((file (make-temp-file "refs-" nil ".bib"))
         (coding-system-for-write 'no-conversion))
    (unwind-protect
        ;; The title is Latin-1.  The author's bytes also form valid UTF-8.
        ;; Only a strict majority without an explicit cookie permits repair.
        (pcase-dolist (`(,author ,title ,header ,footer ,expected)
                       '(("é" "été" "" "" "été")
                         ("é" "café" "" "" "café")
                         ("éé" "café" "" "" "caf�")
                         ("éé" "café" "% -*- coding: iso-latin-1 -*-\n" "" "café")
                         ("éé" "café" "" "% Local Variables:\n% coding: iso-latin-1\n% End:\n" "café")))
          (with-temp-file file
            (set-buffer-multibyte nil)
            (insert header "@book{k,author={" (encode-coding-string author 'utf-8)
                    "},title={" (encode-coding-string title 'iso-latin-1) "}}\n" footer))
          (should (equal expected (alist-get 'title (references-entry (list file) "k")))))
      (delete-file file))))

(ert-deftest references-unavailable-export-and-stale-rows ()
  (pcase-dolist (`(,ext ,body)
                 '((".bib" "@book{k,author={Old},year=2000,title={Book}}")
                   (".json" "[{\"id\":\"k\",\"title\":\"Book\"}]")))
    (let* ((file (make-temp-file "refs-" nil ext))
           (org-cite-global-bibliography (list file)))
      (unwind-protect
          (progn
            (with-temp-file file (insert body))
            (should (references-entry (list file) "k"))
            (if (equal ext ".json") (with-temp-file file (insert "[{\"id\":")) (delete-file file))
            (let* ((page (references-rows (list file)))
                   (id (plist-get (car (plist-get page :rows)) :id)))
              (should (equal "Book" (alist-get 'title (references-entry nil id))))
              (should (plist-get page :stale)))
            (dotimes (_ 2)
              (should (equal "(??, ????)" (string-trim (org-export-string-as "[cite:@k]" 'ascii t))))
              (references--trim 0 0)))
        (when (file-exists-p file) (delete-file file))))))

(ert-deftest references-remote-checks-are-per-session ()
  (let* ((file "/remote:missing.bib") (org-cite-global-bibliography (list file))
         (stamp 0) (reads 0) missing
         (handler (lambda (op &rest _)
                    (pcase op
                      ('file-attributes (list nil 1 1 1 nil stamp stamp 18 nil nil 1 2))
                      ('insert-file-contents
                       (cl-incf reads)
                       (when missing (signal 'file-missing (list "gone" file)))
                       (cl-incf stamp)
                       (insert "@book{k,title={Remote}}")
                       (list file 23))
                      ('get-file-buffer nil)
                      (_ file))))
         (file-name-handler-alist (cons (cons "\\`/remote:" handler) file-name-handler-alist)))
    (with-temp-buffer
      (org-mode)
      (should (references-problems (list file)))
      (should-not (references-entry (list file) "k"))
      (setq missing t)
      (let ((table (org-cite-basic--key-completion-table))
            (before reads))
        (dolist (q '("a" "aa" "aaa")) (should-not (all-completions q table)))
        (should (= reads before))
        (org-cite-basic--key-completion-table)
        (should (> reads before))))))

(ert-deftest references-refresh-index-and-reject-old-source ()
  (let* ((file (make-temp-file "refs-" nil ".bib" "@book{a,title={Alpha}}\n@book{b,title={Beta}}"))
         (files (list file)) (org-cite-global-bibliography files))
    (unwind-protect
        (with-temp-buffer
          (org-mode)
          (let ((table (org-cite-basic--key-completion-table))
                (old (car (references-open files))))
            (should (equal "b" (org-cite-basic--choice (car (all-completions "Beta" table)))))
            (with-temp-file file
              (insert "@book{x,title={Xi}}\n@book{y,title={Other}}\n@book{b,title={Beta}}"))
            (references-open files)
            (should (equal "b" (org-cite-basic--choice (car (all-completions "Beta" table)))))
            (should-error (references-lookup old "a"))))
      (delete-file file))))

(ert-deftest references-stamps-cover-ctime-and-explicit-coding ()
  (let* ((file (make-temp-file "refs-" nil ".bib" "@book{k,title={AA}}"))
         (files (list file))
         (mtime (file-attribute-modification-time (file-attributes file))))
    (unwind-protect
        (progn
          (should (equal "AA" (alist-get 'title (references-entry files "k"))))
          (with-temp-buffer
            (insert "@book{k,title={BB}}")
            (write-region nil nil file nil 'silent))
          (set-file-times file mtime)
          (should (equal "BB" (alist-get 'title (references-entry files "k"))))
          (with-temp-file file (insert "@book{k,title={ü}}"))
          (should (equal "ü" (alist-get 'title (references-entry files "k"))))
          (let ((coding-system-for-read 'iso-latin-1))
            (should (equal "Ã¼" (alist-get 'title (references-entry files "k"))))))
      (delete-file file))))

(ert-deftest references-save-during-decode-rejects-torn-read ()
  (let* ((coding-system-for-write 'iso-8859-7)
         (file (make-temp-file "refs-" nil ".bib" "% -*- coding: iso-8859-7 -*-\n@book{k,title={Ελλάδα}}"))
         (read-file (symbol-function 'insert-file-contents)))
    (unwind-protect
        (cl-letf (((symbol-function 'insert-file-contents)
                   (lambda (&rest args)
                     (prog1 (apply read-file args)
                       (with-temp-file file (insert "@book{k,title={New}}"))))))
          (let ((source (car (references-open (list file)))))
            (should (plist-get (cdr source) :error))
            (should-not (references-lookup source "k"))))
      (delete-file file))))

(ert-deftest references-trim-protects-recent-and-stops-at-budget ()
  (let* ((body "@book{k,title={A}}")
         (files (mapcar (lambda (_) (make-temp-file "refs-" nil ".bib" body)) '(a b c))))
    (unwind-protect
        (progn
          (references--trim 0 0)
          (dolist (file files) (references-open (list file)))
          (references--trim 1 60)
          (dolist (file files) (should (gethash file references--cache)))
          (references-open (list (car files)) 'cached)
          (references--trim (* 2 (length body)) 0)
          (should (gethash (car files) references--cache))
          (should-not (gethash (cadr files) references--cache))
          (should (gethash (caddr files) references--cache)))
      (mapc #'delete-file files))))

(ert-deftest references-rank-across-json-and-bib-pages ()
  (let* ((bib (make-temp-file "refs-" nil ".bib"))
         (json (make-temp-file "refs-" nil ".json")))
    (unwind-protect
        (progn
          (with-temp-file bib
            (dotimes (i 80) (insert (format "@book{item%d,title={Müller}}\n" i)))
            (insert "@book{exact,title={A very long title with a late match}}"))
          (with-temp-file json
            (insert "[" (mapconcat (lambda (n) (format "{\"id\":\"j%d\",\"title\":\"exact\"}" n))
                                    (number-sequence 1 80) ",") "]"))
          (let* ((page (references-rows (list json)))
                 (cursor (plist-get page :cursor))
                 (sources (references-open (list json bib))))
            (should cursor)
            (should (= 16 (length (plist-get (references-rows nil cursor) :rows))))
            (references-prepare sources)
            (should (= 64 (length (references-matches (cdr sources) "muller"))))
            (let ((matches (references-matches sources "exact")))
              (should (= 64 (length matches)))
              (should (equal "exact" (plist-get (car matches) :key))))))
      (delete-file bib)
      (delete-file json))))

(ert-deftest references-nested-reader-survives-older-result-or-quit ()
  ;; The handler holds the first snapshot while the nested reader publishes.
  (dolist (finish '(quit return evict))
    (let* ((file (format "/remote:%s.bib" finish)) (files (list file))
           (reads 0) inner
           (handler (lambda (op &rest _)
                      (pcase op
                        ('file-attributes '(nil 1 1 1 nil 10 10 18 nil nil 1 2))
                        ('insert-file-contents
                         (if (= (cl-incf reads) 1)
                             (progn
                               (insert "@book{k,title={Old}}")
                               (setq inner (references-entry files "k"))
                               (when (eq finish 'evict) (references--trim 0 0))
                               (when (eq finish 'quit) (signal 'quit nil)))
                           (insert "@book{k,title={New}}"))
                         (list file 20))
                        ('get-file-buffer nil)
                        (_ file))))
           (file-name-handler-alist (cons (cons "\\`/remote:" handler) file-name-handler-alist))
           (outer (condition-case nil (references-entry files "k") (quit 'quit))))
      (should (equal "New" (alist-get 'title inner)))
      (if (eq finish 'quit) (should (eq outer 'quit))
        (should (equal "New" (alist-get 'title outer))))
      (let ((state (car (references-open files 'cached))))
        (should-not (plist-get (cdr state) :error))
        (should (equal "New" (alist-get 'title (references-lookup state "k"))))))))

(ert-deftest references-completion-follows-a-publisher-during-prepare ()
  (let* ((file (make-temp-file "refs-" nil ".bib" "@book{old,title={Old}}"))
         (org-cite-global-bibliography (list file))
         (prepare (symbol-function 'romacs--references-prepare)) published)
    (unwind-protect
        (with-temp-buffer
          (org-mode)
          (references-open (list file))
          (cl-letf (((symbol-function 'romacs--references-prepare)
                     (lambda (&rest args)
                       (prog1 (apply prepare args)
                         (unless published
                           (setq published t)
                           (with-temp-file file (insert "@book{new,title={New}}"))
                           (references-open (list file)))))))
            (let ((table (org-cite-basic--key-completion-table)))
              (should published)
              (should (equal '("new") (mapcar #'org-cite-basic--choice (all-completions "" table)))))))
      (delete-file file))))

(ert-deftest references-explicit-read-sees-a-save-during-a-background-read ()
  (let* ((file (make-temp-file "refs-" nil ".bib")) (files (list file)))
    (unwind-protect
        (progn
          (with-temp-file file
            (dotimes (i 20000) (insert (format "@book{k%d,author={A},title={T%d}}\n" i i)))
            (insert "@book{k,title={Old}}\n"))
          (references-open files 'refresh)
          (should (references-pending-p (references-open files 'cached)))
          (write-region "@book{k,title={New}}\n" nil file t 'silent)
          (should (equal "New" (alist-get 'title (references-entry files "k")))))
      (delete-file file))))

(ert-deftest references-edit-during-another-files-read ()
  (let* ((file (make-temp-file "refs-" nil ".bib" "@book{k,title={Disk}}"))
         (buffer (find-file-noselect file))
         (remote "/remote:edit.bib")
         (handler (lambda (op &rest _)
                    (pcase op
                      ('file-attributes '(nil 1 1 1 nil 10 10 18 nil nil 1 2))
                      ('insert-file-contents
                       (with-current-buffer buffer (erase-buffer) (insert "@book{k,title={Draft}}"))
                       (insert "@book{x,title={Other}}") (list remote 22))
                      ('get-file-buffer nil)
                      (_ remote))))
         (file-name-handler-alist (cons (cons "\\`/remote:" handler) file-name-handler-alist)))
    (unwind-protect
        (should (equal "Draft" (alist-get 'title (references-entry (list file remote) "k"))))
      (with-current-buffer buffer (set-buffer-modified-p nil))
      (kill-buffer buffer)
      (delete-file file))))

(defun references-tests--refresh-title (files)
  (let ((sources (references-open files 'refresh))
        (deadline (+ (float-time) 5)))
    (while (and (references-pending-p sources) (< (float-time) deadline))
      (setq sources (references-open files 'poll)))
    (should-not (references-pending-p sources))
    (alist-get 'title (references-lookup (car sources) "k"))))

(ert-deftest references-newer-refresh-survives-legacy-decode ()
  (let* ((coding-system-for-write 'iso-8859-7)
         (file (make-temp-file "refs-" nil ".bib" "% -*- coding: iso-8859-7 -*-\n@book{k,title={Παπά old}}"))
         (files (list file))
         (attributes (symbol-function 'references--attributes))
         (checks 0))
    (unwind-protect
        (cl-letf (((symbol-function 'references--attributes)
                   (lambda (path)
                     (prog1 (funcall attributes path)
                       ;; Save and refresh just after the decoder's last stamp check.
                       (when (= (cl-incf checks) 2)
                         (with-temp-file file (insert "% -*- coding: iso-8859-7 -*-\n@book{k,title={Παπά new}}"))
                         (references-open files 'refresh))))))
          (should (equal "Παπά new" (references-tests--refresh-title files))))
      (delete-file file))))

(ert-deftest references-refresh-after-save-and-successive-draft-edits ()
  (let* ((file (make-temp-file "refs-" nil ".bib" "@book{k,title={Disk}}"))
         (files (list file))
         (buffer (find-file-noselect file))
         (make-backup-files nil))
    (unwind-protect
        (with-current-buffer buffer
          (references-open files)
          (dolist (title '("Saved" "First" "Second"))
            (erase-buffer)
            (insert (format "@book{k,title={%s}}" title))
            (when (equal title "Saved") (save-buffer))
            (should (equal title (references-tests--refresh-title files)))))
      (with-current-buffer buffer (set-buffer-modified-p nil))
      (kill-buffer buffer)
      (delete-file file))))

(ert-deftest references-explicit-reader-keeps-its-own-result ()
  ;; The file disappears after the first read, while opening the second.
  (let* ((file (make-temp-file "refs-" nil ".bib" "@book{k,title={Disk}}"))
         (other (make-temp-file "refs-" nil ".bib" "@book{x,title={Other}}"))
         (read-file (symbol-function 'romacs--references-read)) later)
    (unwind-protect
        (cl-letf (((symbol-function 'romacs--references-read)
                   (lambda (path &rest args)
                     (when (equal path other)
                       (delete-file file)
                       (setq later (car (references-open (list file)))))
                     (apply read-file path args))))
          (let ((first (car (references-open (list file other)))))
            (should (plist-get (cdr later) :error))
            (should-not (plist-get (cdr first) :error))
            (should (equal "Disk" (alist-get 'title (references-lookup first "k"))))))
      (when (file-exists-p file) (delete-file file))
      (delete-file other))))

;;; references-tests.el ends here
