;;; compile-filter-and-rust-tests.el --- Tests for compilation-filter order and rust regex -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ansi-color)
(require 'compile)
(require 'ert)
(require 'ert-x)
(require 'grep)

(defun compile-filter-and-rust-tests--first-message ()
  "Return (RULE TYPE FILE LINE COL) for the first compilation message."
  (let ((pos (text-property-not-all (point-min) (point-max) 'compilation-message nil)))
    (when pos
      (let* ((msg (get-text-property pos 'compilation-message))
             (loc (compilation--message->loc msg)))
        (list (compilation--message->rule msg)
              (compilation--message->type msg)
              (caar (compilation--loc->file-struct loc))
              (compilation--loc->line loc)
              (compilation--loc->col loc))))))

(defun compile-filter-and-rust-tests--feed (chunks)
  "Feed CHUNKS through `compilation-filter' using a live pipe process."
  (let ((proc (make-pipe-process :name "compile-filter-test"
                                 :buffer (current-buffer)
                                 :sentinel #'ignore
                                 :noquery t)))
    (unwind-protect
        (progn
          (set-marker (process-mark proc) (point-max))
          (dolist (chunk chunks)
            (compilation-filter proc chunk)))
      (delete-process proc))))

(ert-deftest grep-separates-line-numbers-only-on-display ()
  (require 'grep)
  (require 'hl-line)
  (dolist (separator '(":" "\0"))
    (with-temp-buffer
      (grep-mode)
      (let ((inhibit-read-only t) (text (concat "main.c" separator "3:Review\n")))
        (insert text)
        (compilation--ensure-parse (point-max))
        (should (equal text (buffer-string)))
        (goto-char (point-min))
        (search-forward "3:")
        (let ((display (get-char-property (1- (point)) 'display)))
          (should (equal ": " display))
          (dolist (face '(hl-line region isearch))
            (let* ((space (get-text-property 1 'face display))
                   (merged (face-attributes-as-vector (list space face 'underline))))
              (should (equal (aref merged 10) (face-background face nil t)))
              (should-not (aref merged 7)))))
        (should-not (get-char-property (point) 'display))))))

(ert-deftest grep-context-agrees-with-the-matching-line ()
  (require 'grep)
  (dolist (separator '("-" "\0"))
    (with-temp-buffer
      (grep-mode)
      (let ((inhibit-read-only t))
        (insert "file.txt" separator "6-before\nfile.txt" (if (equal separator "-") ":" separator) "7:hit-2-more\n")
        (compilation--ensure-parse (point-max))
        (font-lock-ensure)
        (goto-char 1)
        (search-forward "6-")
        (should (equal "- " (get-char-property (1- (point)) 'display)))
        (search-forward "7:")
        (should (equal ": " (get-char-property (1- (point)) 'display)))
        (search-forward "hit-2-")
        (should-not (get-char-property (1- (point)) 'display))))))

(ert-deftest grep-pads-only-unambiguous-result-separators ()
  (dolist (row '(("2024-01-02-notes.txt\0006-before" "-" "- ")
                 ("2024-01-02-notes.txt-6-before")
                 ("ab-1-2-before")
                 ("file:12:name.txt:7:hit")
                 ("file:12:name.txt\0007:hit" ":" ": ")
                 ("file:12:name.txt\0006-before" "-" "- ")
                 ("file.txt-6-before-7-more")
                 ("file.txt=6=function" "= ")))
    (with-temp-buffer
      (grep-mode)
      (let ((inhibit-read-only t))
        (compilation-insert-annotation "grep -nH hit notes-12-old.txt\n")
        (compilation-insert-annotation "grep --null -nH -C1 -e 'line 7' a.txt 2024-01-02-notes.txt\n")
        (insert (car row) "\n"))
      (compilation--ensure-parse (point-max))
      (font-lock-ensure)
      (ert-info ((car row))
        (when (member "- " (cdr row))
          (should-not (compile-filter-and-rust-tests--first-message)))
        (should (equal (cdr row)
                       (cl-loop for i from (point-min) below (point-max)
                                for display = (get-text-property i 'display)
                                when display collect display)))))))

;; Red when the parser of a user's own list matches nothing at all, for ever.
(ert-deftest grep-takes-a-list-that-starts-with-no-regexp ()
  (dolist (own '(nil (gnu) (("^\\([^:\n]+\\):\\([0-9]+\\):" 1 2))))
    (with-temp-buffer
      (let ((grep-regexp-alist own)) (grep-mode))
      (dolist (entry compilation-error-regexp-alist)
        (when (consp entry) (should-not (string-match-p (car entry) ""))))
      (let ((inhibit-read-only t)) (insert "one.el:3:text\n"))
      (compilation--ensure-parse (point-max))
      (should (eq (and own t) (and (get-text-property (point-min) 'compilation-message) t))))))

;; Red when a row can be joined to the next, whose text then went to the file,
;; or when a line of context can be edited, which no file gets.  A narrowed
;; buffer is no way round it, and a replacement passes context by and keeps to
;; one line.
(ert-deftest grep-edit-keeps-each-row-to-itself ()
  (require 'grep)
  (let* ((dir (file-name-as-directory (make-temp-file "grep-edit" t)))
         (file (expand-file-name "one.txt" dir))
         (source (progn (write-region "first\nneedle a\nneedle b\nlast\n" nil file nil 'quiet)
                        (find-file-noselect file)))
         (rows "one.txt:2:needle a\none.txt:3:needle b\none.txt-4-last\n"))
    (unwind-protect
        (with-temp-buffer
          (setq default-directory dir)
          (grep-mode)
          (let ((inhibit-read-only t)) (insert rows))
          (compilation--ensure-parse (point-max))
          (narrow-to-region (point-min) (+ (point-min) (length "one.txt:2:needle a")))
          (grep-change-to-grep-edit-mode)
          (widen)
          (dolist (row '("needle a" "needle b" "last"))
            (goto-char (point-min)) (search-forward row)
            (should-error (delete-char 1) :type 'text-read-only))
          (should-error (delete-char -1) :type 'text-read-only)
          (should-error (delete-region (point-min) (point-max)) :type 'text-read-only)
          (should (equal (buffer-substring-no-properties (point-min) (point-max)) rows))
          (dolist (row '("needle a" "needle b"))
            (goto-char (point-min)) (search-forward row)
            (insert "!"))
          (should (equal (with-current-buffer source (buffer-string)) "first\nneedle a!\nneedle b!\nlast\n"))
          (goto-char (point-min)) (search-forward "needle")
          (save-restriction
            (narrow-to-region (point-min) (point))
            (insert "s"))
          (should (equal (with-current-buffer source (buffer-string)) "first\nneedles a!\nneedle b!\nlast\n"))
          (goto-char (point-min))
          (perform-replace "\\(needle\\|last\\)" "pin\nX" nil t nil)
          (should (equal (with-current-buffer source (buffer-string)) "first\npins a!\npin b!\nlast\n"))
          (should (string-suffix-p "last\n" (buffer-string)))
          (grep-edit-save-changes)
          (should-not (text-property-any (point-min) (point-max) 'read-only t)))
      (with-current-buffer source (set-buffer-modified-p nil))
      (kill-buffer source)
      (delete-directory dir t))))

;; Red when a row that is not its file's line any more is written over that line.
(ert-deftest grep-edit-changes-only-rows-as-in-their-file ()
  (require 'grep)
  (let* ((dir (file-name-as-directory (make-temp-file "grep-edit" t)))
         (file (expand-file-name "one.txt" dir)) said)
    (write-region "first\nneedle here\nneedle now\n" nil file nil 'quiet)
    (unwind-protect
        (dolist (case '((nil "needle here!") ((gnu) "needle here")))
          (with-current-buffer (find-file-noselect file)
            (erase-buffer) (insert "first\nneedle here\nneedle now\n") (set-buffer-modified-p nil))
          (with-temp-buffer
            (setq default-directory dir)
            (let ((grep-regexp-alist (or (car case) grep-regexp-alist))) (grep-mode))
            (let ((inhibit-read-only t)) (insert "one.txt:2:needle here\none.txt:3:needle then\n"))
            (compilation--ensure-parse (point-max))
            (cl-letf (((symbol-function 'message) (lambda (&rest args) (setq said (apply #'format args)))))
              (grep-change-to-grep-edit-mode))
            (dolist (row '("needle here" "needle then"))
              (goto-char (point-min))
              (search-forward row)
              (condition-case nil (insert "!") (text-read-only nil))))
          (should (equal (with-current-buffer (find-file-noselect file) (buffer-string))
                         (format "first\n%s\nneedle now\n" (cadr case))))
          (should (string-search (if (car case) "2 rows" "1 row ") said)))
      (when-let* ((buffer (find-buffer-visiting file)))
        (with-current-buffer buffer (set-buffer-modified-p nil)) (kill-buffer buffer))
      (delete-directory dir t))))

;; Red when an edit lands on text the row was not read from: a narrowed file,
;; a line changed since, or a row kept from an earlier edit.
(ert-deftest grep-edit-writes-only-over-the-line-it-read ()
  (require 'grep)
  (let* ((dir (file-name-as-directory (make-temp-file "grep-edit" t)))
         (file (expand-file-name "one.txt" dir))
         (source (progn (write-region "first\nneedle here\nlast\n" nil file nil 'quiet)
                        (find-file-noselect file)))
         (edit (lambda (text)
                 (goto-char (point-min)) (search-forward "one.txt:2:")
                 (condition-case nil (insert text) (text-read-only nil))))
         (line (lambda (text)
                 (with-current-buffer source
                   (save-restriction
                     (widen) (goto-char (point-min)) (forward-line)
                     (delete-region (point) (pos-eol)) (insert text))))))
    (unwind-protect
        (with-temp-buffer
          (setq default-directory dir)
          (grep-mode)
          (let ((inhibit-read-only t)) (insert "one.txt:2:needle here\n"))
          (compilation--ensure-parse (point-max))
          (grep-change-to-grep-edit-mode)
          (with-current-buffer source (narrow-to-region 1 5))
          (funcall edit "a") (funcall edit "b")
          (with-current-buffer source
            (should (equal (buffer-string) "firs"))
            (widen)
            (should (equal (buffer-string) "first\nbaneedle here\nlast\n")))
          (funcall line "newer")
          (funcall edit "c")
          (grep-edit-save-changes)
          (grep-change-to-grep-edit-mode)
          (funcall edit "d")
          (should (equal (with-current-buffer source (buffer-string)) "first\nnewer\nlast\n"))
          (grep-edit-save-changes)
          (funcall line "cbaneedle here")
          (grep-change-to-grep-edit-mode)
          (funcall edit "e")
          (should (equal (with-current-buffer source (buffer-string)) "first\necbaneedle here\nlast\n")))
      (with-current-buffer source (set-buffer-modified-p nil))
      (kill-buffer source)
      (delete-directory dir t))))

;; Red when the second row of one line writes over the first's edit, or when
;; undoing a yank of several lines leaves some of it.
(ert-deftest grep-edit-of-one-line-shown-twice-and-its-undo ()
  (require 'grep)
  (let* ((dir (file-name-as-directory (make-temp-file "grep-edit" t)))
         (file (expand-file-name "one.txt" dir))
         (source (progn (write-region "needle here\n" nil file nil 'quiet) (find-file-noselect file)))
         (text (lambda () (with-current-buffer source (buffer-string)))))
    (unwind-protect
        (with-temp-buffer
          (setq default-directory dir)
          (grep-mode)
          (let ((inhibit-read-only t)) (insert "one.txt:1:needle here\none.txt:1:needle here\n"))
          (compilation--ensure-parse (point-max))
          (grep-change-to-grep-edit-mode)
          (goto-char (point-min)) (search-forward "needle")
          (undo-boundary)
          (insert "X\nY\nZ")
          (should (equal (funcall text) "needleX here\n"))
          (undo-boundary)
          (let ((last-command nil)) (undo))
          (should (equal (funcall text) "needle here\n"))
          (should (equal (buffer-substring-no-properties (point-min) (pos-eol)) "one.txt:1:needle here"))
          (undo-boundary)
          (let ((last-command nil)) (undo))
          (should (equal (funcall text) "needleX here\n"))
          (goto-char (point-max)) (search-backward "needle") (forward-char 6)
          (insert "SECOND")
          (should (equal (funcall text) "needleX here\n")))
      (with-current-buffer source (set-buffer-modified-p nil))
      (kill-buffer source)
      (delete-directory dir t))))

(ert-deftest grep-edit-keeps-cr-out-of-decoded-source ()
  (require 'grep)
  (let* ((dir (file-name-as-directory (make-temp-file "grep-edit" t)))
         (file (expand-file-name "one.txt" dir))
         (source (progn (write-region "needle\n" nil file nil 'quiet) (find-file-noselect file))))
    (unwind-protect
        (with-temp-buffer
          (setq default-directory dir)
          (grep-mode)
          (let ((inhibit-read-only t)) (insert "one.txt:1:needle\r\n"))
          (compilation--ensure-parse (point-max))
          (grep-change-to-grep-edit-mode)
          (goto-char (point-min)) (end-of-line) (insert "!") (insert "?")
          (should (equal (with-current-buffer source (buffer-string)) "needle!?\n"))
          ;; The number of a pasted row can still be edited on the next entry.
          (insert-for-yank (buffer-substring (pos-bol) (pos-eol)))
          (grep-edit-save-changes)
          (grep-change-to-grep-edit-mode)
          (goto-char (pos-eol)) (search-backward ":needle") (insert "0")
          (should (equal (with-current-buffer source (buffer-string))
                         "needle!?one.txt:10:needle!?\n")))
      (with-current-buffer source (set-buffer-modified-p nil))
      (kill-buffer source)
      (delete-directory dir t))))

(ert-deftest compile-finished-has-the-status-face ()
  (with-temp-buffer
    (compilation-mode)
    (let ((inhibit-read-only t)) (insert "Compilation finished\n"))
    (font-lock-ensure)
    (should (eq (get-text-property 14 'face) 'compilation-mode-line-exit))))

(ert-deftest compile-status-describes-the-result ()
  (dolist (case '((compilation-mode exit 0 "success")
                  (compilation-mode exit 2 "failed · exit 2")
                  (compilation-mode exit 0 "success · 1 warning" 0 1)
                  (compilation-mode signal 9 "killed · SIGKILL")
                  (compilation-mode signal 15 "killed · SIGTERM")
                  (compilation-mode signal 99 "killed · signal 99")
                  (compilation-mode exit 1 "failed · 1 error · 2 warnings" 1 2)
                  (grep-mode exit 0 "4 matches" 4)
                  (grep-mode exit 1 "no matches")
                  (grep-mode exit 123 "no matches")
                  (grep-mode exit 123 "failed" 0)
                  (grep-mode exit 123 "3 matches" 3)
                  (grep-mode exit 1 "3 matches" 3)
                  (grep-mode exit 2 "1 match · failed" 1)
                  (grep-mode exit 2 "failed")))
    (pcase-let ((`(,mode ,state ,code ,expected ,count ,warnings) case))
      (with-temp-buffer
        (funcall mode)
        (let ((noninteractive nil)
              (compilation--start-time (float-time))
              (compilation-num-errors-found (or count 0))
              (compilation-num-warnings-found (or warnings 0)))
          (when (eq mode 'grep-mode)
            (setq-local compilation-exit-message-function #'grep-exit-message
                        grep-num-matches-found 0)
            (set-buffer-modified-p (and count t)))
          (compilation-handle-exit state code "finished")
          (when (and (eq mode 'grep-mode) (string-suffix-p "failed" expected))
            (let ((label (cadr mode-line-process)))
              (should (get-text-property (string-search "failed" label) 'romacs-pane-reserve label))))
          (should (equal (string-trim (format-mode-line mode-line-process)) expected)))))))

(ert-deftest compile-status-keeps-custom-counts ()
  (with-temp-buffer
    (compilation-mode)
    (let ((noninteractive nil) (compilation--start-time (float-time)))
      (setq-local compilation-mode-line-errors '("E=" (:eval (number-to-string compilation-num-errors-found)) " 100%%")
                  compilation-num-errors-found 2)
      (compilation-handle-exit 'exit 1 "failed")
      (should (string-search "E=2 100%" (format-mode-line mode-line-process nil nil (current-buffer))))
      (setq compilation-num-errors-found 3)
      (should (string-search "E=3" (format-mode-line mode-line-process nil nil (current-buffer)))))))

(ert-deftest compile-rust-regexp-matches-leading-spaces ()
  "The `rust' rule matches diagnostics with zero or more leading spaces."
  (let ((cases
         '(("  error: expected expression, found `}`\n    --> src/lib.rs:24:3\n"
            (rust 2 "src/lib.rs" 24 3) (1 0 0))
           ("   error[E0308]: arguments to this function are incorrect\n     --> src/lib.rs:33:3\n"
            (rust 2 "src/lib.rs" 33 3) (1 0 0))
           ("  warning: unused variable\n    --> src/lib.rs:10:5\n"
            (rust 1 "src/lib.rs" 10 5) (0 1 0))
           ("   note: required by a bound\n     --> src/lib.rs:12:8\n"
            (rust 0 "src/lib.rs" 12 8) (0 0 1))
           ("error[E0277]: `Foo` is not an iterator\n  --> src/main.rs:4:16\n"
            (rust 2 "src/main.rs" 4 16) (1 0 0)))))
    (dolist (case cases)
      (with-temp-buffer
        (compilation-mode)
        (let ((inhibit-read-only t))
          (insert (car case)))
        (compilation--ensure-parse (point-max))
        (should (equal (compile-filter-and-rust-tests--first-message) (nth 1 case)))
        (should (equal (list compilation-num-errors-found
                             compilation-num-warnings-found
                             compilation-num-infos-found)
                       (nth 2 case)))))))

(ert-deftest compile-rust-regexp-leading-spaces-with-omake ()
  "The `rust' rule with leading spaces stays intact when `omake' is enabled."
  (with-temp-buffer
    (compilation-mode)
    (setq-local compilation-error-regexp-alist
                (cons 'omake compilation-error-regexp-alist))
    (let ((inhibit-read-only t))
      (insert "  error: expected expression, found `}`\n    --> src/lib.rs:24:3\n"))
    (compilation--ensure-parse (point-max))
    (should (equal (compile-filter-and-rust-tests--first-message)
                   '(rust 2 "src/lib.rs" 24 3)))
    (should (= compilation-num-errors-found 1))))

(ert-deftest compile-filter-drains-after-process-exit ()
  "An exited process can still deliver a warning in pieces."
  (with-temp-buffer
    (compilation-mode)
    (let ((proc (make-process :name "compile-drain" :buffer (current-buffer)
                              :command '("true") :sentinel #'ignore :noquery t))
          (compilation--start-time (float-time))
          (noninteractive nil))
      (while (process-live-p proc) (accept-process-output proc))
      (should (eq (process-status proc) 'exit))
      (compilation-filter proc "a.c:237:2:")
      (compilation--ensure-parse (point-max))
      (should (zerop compilation-num-errors-found))
      (compilation-filter proc " warning: first\na.c:238:2: warning: last")
      (should (= compilation-num-warnings-found 1))
      (compilation-handle-exit 'exit 0 "finished")
      (should (equal (format-mode-line mode-line-process nil nil (current-buffer))
                     "success · 2 warnings"))
      (compilation--ensure-parse (point-max))
      (should (= compilation-num-warnings-found 2)))))

(ert-deftest compile-eshell-finds-diagnostics-while-running ()
  "Eshell advances its own output marker while the process mark stays put."
  (require 'esh-mode)
  (require 'esh-proc)
  (with-temp-buffer
    (eshell-mode)
    (compilation-shell-minor-mode 1)
    (let ((proc (make-pipe-process :name "compile-eshell" :buffer (current-buffer)
                                   :sentinel #'ignore :noquery t)))
      (unwind-protect
          (progn
            (set-marker (process-mark proc) (point-max))
            (eshell-interactive-process-filter proc "\na.c:3:4: error: x\nb.c:5:4: warning: y\n")
            (should (process-live-p proc))
            (should (< (process-mark proc) (point-max)))
            (font-lock-ensure)
            (should (= compilation-num-errors-found 1))
            (should (= compilation-num-warnings-found 1))
            (should (equal (compile-filter-and-rust-tests--first-message)
                           '(gnu 2 "a.c" 3 4))))
        (delete-process proc)))))

(ert-deftest compile-comint-counts-complete-lines-before-exit ()
  "A hidden interactive build should have only its last line left at exit."
  (let* ((buffer (save-window-excursion (compilation-start "cat" t)))
         (proc (get-buffer-process buffer)))
    (unwind-protect
        (with-current-buffer buffer
          (goto-char (point-max))
          (insert " warning: unsent input\nfake.c:1:2: error: unsent")
          (goto-char (point-min))
          (funcall (process-filter proc) proc "a.c:1:2: warning: first\n")
          (should (zerop compilation-num-warnings-found))
          (funcall (process-filter proc) proc
                   (concat (make-string 8192 ?Θ) "\na.c:2:2:"))
          (should (= compilation-num-warnings-found 1))
          (should (zerop compilation-num-errors-found))
          (let ((noninteractive nil))
            (should (equal (format-mode-line mode-line-process nil nil buffer) "running · 1 warning")))
          (funcall (process-filter proc) proc (concat " warning: last" (make-string 16384 ?x)))
          (font-lock-ensure)
          (should (= compilation-num-warnings-found 1))
          (process-send-eof proc)
          (while (get-buffer-process buffer) (accept-process-output proc))
          (should (= compilation-num-warnings-found 2))
          (should (zerop compilation-num-errors-found)))
      (when (process-live-p proc) (delete-process proc))
      (kill-buffer buffer))))

(ert-deftest compile-comint-finds-output-before-fontified-input ()
  "Fontifying unsent input must not skip the next diagnostic or its link."
  (let* ((buffer (save-window-excursion (compilation-start "cat" t)))
         (proc (get-buffer-process buffer)))
    (unwind-protect
        (with-current-buffer buffer
          (goto-char (point-max))
          (insert "typed ahead while waiting for the build")
          (font-lock-ensure)
          (funcall (process-filter proc) proc "a.c:1:2: warning: first\n")
          (font-lock-ensure)
          (should (= compilation-num-warnings-found 1))
          (should (equal (compile-filter-and-rust-tests--first-message)
                         '(gnu 1 "a.c" 1 2))))
      (when (process-live-p proc) (delete-process proc))
      (kill-buffer buffer))))

(defun compile-filter-and-rust-tests--truncated-count (chunks)
  "Count warnings in CHUNKS with a three-line comint scrollback."
  (let* ((buffer (save-window-excursion (compilation-start "cat" t)))
         (proc (get-buffer-process buffer)))
    (unwind-protect
        (with-current-buffer buffer
          (setq-local comint-buffer-maximum-size 3)
          (add-hook 'comint-output-filter-functions #'comint-truncate-buffer nil t)
          (dolist (chunk chunks)
            (funcall (process-filter proc) proc chunk))
          (process-send-eof proc)
          (while (get-buffer-process buffer) (accept-process-output proc))
          compilation-num-warnings-found)
      (when (process-live-p proc) (delete-process proc))
      (kill-buffer buffer))))

(ert-deftest compile-comint-counts-truncated-output-once ()
  "Truncating the top must not recount retained lines or lose earlier ones."
  (let ((lines (mapcar (lambda (n) (format "a.c:%d:2: warning: x\n" n)) (number-sequence 1 8))))
    (should (= (compile-filter-and-rust-tests--truncated-count lines) 8))
    (should (= (compile-filter-and-rust-tests--truncated-count (list (string-join lines))) 8))))

(ert-deftest compile-comint-ignores-output-after-kill ()
  "Output already queued for a killed build must be harmless."
  (let* ((buffer (save-window-excursion (compilation-start "cat" t)))
         (proc (get-buffer-process buffer))
         (filter (process-filter proc)))
    (set-process-query-on-exit-flag proc nil)
    (kill-buffer buffer)
    (funcall filter proc "a.c:1:2: warning: late\n")))

(ert-deftest grep-batches-report-errors-beside-hits ()
  "An empty batch and a missing file can give xargs the same exit status."
  (ert-with-temp-directory dir :suffix "-grep"
    (let ((default-directory dir) (grep (executable-find "grep")))
      (with-temp-file "hit" (insert "grep: found dir/grep: x\n"))
      (with-temp-file "empty" (insert "nothing here\n"))
      (dolist (other '("empty" "missing"))
        (with-temp-buffer
          (insert "hit\n" other "\n")
          (let ((code (call-process-region nil nil "xargs" t t nil "-n" "1" grep "-nH" "found")))
            (should (memq code '(1 123)))
            (grep-mode)
            (let ((compilation-exit-message-function #'grep-exit-message)
                  (grep-num-matches-found 0)
                  (compilation--start-time (float-time))
                  (noninteractive nil))
              (compilation-handle-exit 'exit code "finished")
              (should (equal (format-mode-line mode-line-process nil nil (current-buffer))
                             (if (equal other "missing") "1 match · failed" "1 match")))))))))
  (dolist (tool '("grep" "egrep" "fgrep" "zgrep" "ggrep"))
    (with-temp-buffer
      (insert tool ": missing: No such file or directory\n")
      (let ((grep-num-matches-found 1))
        (should (equal (cdr (grep-exit-message 'exit 1 "finished")) "1 match · failed"))))))

(ert-deftest compile-filter-grep-counts-unterminated-match ()
  "Grep's exit function sees the last match before it formats the result."
  (with-temp-buffer
    (grep-mode)
    (let ((compilation-exit-message-function #'grep-exit-message)
          (grep-num-matches-found 0)
          (compilation--start-time (float-time))
          (noninteractive nil))
      (compile-filter-and-rust-tests--feed '("a.c:1:first\na.c:2:last"))
      (compilation-handle-exit 'exit 0 "finished")
      (should (equal (format-mode-line mode-line-process nil nil (current-buffer)) "2 matches"))
      (compilation--ensure-parse (point-max))
      (should (= compilation-num-errors-found 2)))))

(ert-deftest compile-filter-runs-ansi-color-before-parse ()
  "`ansi-color-compilation-filter' runs before parsing so errors count once."
  (with-temp-buffer
    (compilation-mode)
    (add-hook 'compilation-filter-hook #'ansi-color-compilation-filter nil t)
    (compile-filter-and-rust-tests--feed
     '("src/main.c:10:5: \033[31merror\033[0m: boom\n"))
    (should (= compilation-num-errors-found 1))
    (should (= compilation--parsed (point-max)))
    (compilation--ensure-parse (point-max))
    (should (= compilation-num-errors-found 1))))

(ert-deftest compile-filter-parses-ansi-colored-rust-error-once ()
  "ANSI-prefixed Rust diagnostics are stripped before parsing as `rust'."
  (with-temp-buffer
    (compilation-mode)
    (add-hook 'compilation-filter-hook #'ansi-color-compilation-filter nil t)
    (compile-filter-and-rust-tests--feed
     '("\033[1;31merror[E0308]\033[0m: mismatched types\n  --> src/lib.rs:12:4\n"))
    (should (= compilation-num-errors-found 1))
    (should (equal (compile-filter-and-rust-tests--first-message)
                   '(rust 2 "src/lib.rs" 12 4)))
    (compilation--ensure-parse (point-max))
    (should (= compilation-num-errors-found 1))))

(ert-deftest compile-filter-runs-grep-filter-before-parse ()
  "`grep-filter' strips escapes before parsing so matches count once."
  (with-temp-buffer
    (grep-mode)
    (compile-filter-and-rust-tests--feed
     '("src/main.c:10:\033[01;31m\033[Kfoo\033[m\033[K bar\n"))
    (should (equal (buffer-string) "src/main.c:10:foo bar\n"))
    (should (= compilation-num-errors-found 1))
    (compilation--ensure-parse (point-max))
    (should (= compilation-num-errors-found 1))))

(ert-deftest compile-filter-runs-grep-headings-before-parse ()
  "`grep--heading-filter' inserts headings before parsing without recounting."
  (let ((grep-use-headings t))
    (with-temp-buffer
      (grep-mode)
      (let ((inhibit-read-only t))
        (insert "Grep started\n\n"))
      (compile-filter-and-rust-tests--feed
       '("src/main.c:10:\033[01;31m\033[Kfoo\033[m\033[K bar\n"))
      (should (string-match-p "^src/main\\.c\n" (buffer-string)))
      (should (= compilation-num-errors-found 1))
      (compilation--ensure-parse (point-max))
      (should (= compilation-num-errors-found 1)))))

(ert-deftest compile-filter-uses-process-mark-when-hook-moves-point ()
  "`compilation-filter' parses to `process-mark' even if a hook moves point."
  (let (saw-message-in-hook)
    (with-temp-buffer
      (compilation-mode)
      (add-hook 'compilation-filter-hook
                (lambda ()
                  (setq saw-message-in-hook
                        (and (text-property-not-all (point-min) (point-max)
                                                    'compilation-message nil)
                             t))
                  (goto-char (point-min)))
                nil t)
      (compile-filter-and-rust-tests--feed
       '("  error: expected expression\n    --> src/lib.rs:24:3\n"))
      (should-not saw-message-in-hook)
      (should (= compilation-num-errors-found 1))
      (should (equal (compile-filter-and-rust-tests--first-message)
                     '(rust 2 "src/lib.rs" 24 3))))))

(ert-deftest compile-header-shows-the-directory-and-saves-the-mode ()
  "A saved run opens in its mode again, though only its directory shows.
Text copied out of it is what it says there."
  (let* ((default-directory "/tmp/") (setter "-*- mode: compilation; default-directory: \"/tmp/\" -*-")
         (buffer (compilation-start "true")))
    (unwind-protect
        (with-current-buffer buffer
          (should (equal (get-char-property (point-min) 'display) "/tmp/"))
          (goto-char (point-min))
          (should (eq (alist-get 'mode (hack-local-variables-prop-line)) 'compilation))
          (should (invisible-p (search-forward "started at")))
          (should-not (invisible-p (search-forward "\ntrue")))
          (let ((copied (buffer-substring (point-min) (point-max))))
            (with-temp-buffer
              (insert-for-yank copied)
              (goto-char (point-min))
              (should (looking-at-p (regexp-quote setter)))
              (should-not (get-char-property (point) 'display)))))
      (when-let* ((process (get-buffer-process buffer))) (delete-process process))
      (kill-buffer buffer))))

;;; compile-filter-and-rust-tests.el ends here
