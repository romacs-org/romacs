;;; replace-matching-lines-tests.el --- Tests for bulk matching-line copy/kill -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(require 'replace)

(ert-deftest occur-results-undo ()
  "Swapping in generated results must leave user edits undoable."
  (save-window-excursion
    (with-temp-buffer
      (insert "foo\n")
      (dolist (collect '(nil "\\&"))
        (let ((name (generate-new-buffer-name "*Occur undo*")))
          (unwind-protect
              (progn
                (occur-1 "foo" collect (list (current-buffer)) name)
                (with-current-buffer name
                  (if collect (setq buffer-read-only nil) (occur-edit-mode))
                  (goto-char (point-max))
                  (skip-chars-backward "\n")
                  (let ((before (buffer-string)))
                    (insert "!")
                    (undo-boundary)
                    (undo)
                    (should (equal (buffer-string) before)))))
            (when (get-buffer name) (kill-buffer name))))))))

;; Red when an edit in Occur joins two lines, whose text then goes to one of them.
;; What is copied out of the buffer is not protected with it.
(ert-deftest occur-edit-keeps-lines-apart ()
  (let ((source (generate-new-buffer "source")) (text "hit first\ntail second\nhit third\ntail fourth\n"))
    (unwind-protect
        (save-window-excursion
          (with-current-buffer source (insert text) (occur "hit .*\ntail .*"))
          (with-current-buffer "*Occur*"
            (occur-edit-mode)
            (goto-char (point-min)) (search-forward "1:")
            (should-error (upcase-region (point) (search-forward "tail")) :type 'text-read-only)
            (dolist (row '("first" "second"))
              (goto-char (point-min)) (search-forward row)
              (should-error (delete-char 1) :type 'text-read-only))
            (goto-char (point-min)) (search-forward "1:hit") (insert "s")
            (end-of-line) (insert "!")
            (occur-cease-edit)
            (should-not (get-text-property (pos-eol) 'read-only)))
          (should (equal (with-current-buffer source (buffer-string))
                         "hits first!\ntail second\nhit third\ntail fourth\n")))
      (kill-buffer source)
      (when (get-buffer "*Occur*") (kill-buffer "*Occur*")))))

;; Red when the row of a blank line can be joined to the next.
(ert-deftest occur-edit-keeps-a-blank-line-apart ()
  (let ((source (generate-new-buffer "source")))
    (unwind-protect
        (save-window-excursion
          (with-current-buffer source (insert "one\n\nthree\n") (occur "^"))
          (with-current-buffer "*Occur*"
            (occur-edit-mode)
            (goto-char (point-min)) (search-forward "2:")
            (should-error (delete-char 1) :type 'text-read-only)
            (search-forward "three") (insert "!"))
          (should (equal (with-current-buffer source (buffer-string)) "one\n\nthree!\n")))
      (kill-buffer source)
      (when (get-buffer "*Occur*") (kill-buffer "*Occur*")))))

(defun occur-tests--edit (source regexp edit)
  (unwind-protect
      (save-window-excursion
        (with-current-buffer source (occur regexp))
        (with-current-buffer "*Occur*"
          (occur-edit-mode)
          (goto-char (point-min))
          (funcall edit source)))
    (when (get-buffer "*Occur*") (kill-buffer "*Occur*"))))

(ert-deftest occur-edit-change-across-rows-keeps-every-row ()
  (with-temp-buffer
    (insert "foo a\nfoo b\nfoo c\n")
    (occur-tests--edit
     (current-buffer) "foo"
     (lambda (src)
       (forward-line)
       (let ((inhibit-read-only t) (rows (buffer-string))
             (tick (buffer-chars-modified-tick src)) said)
         (undo-boundary)
         (cl-letf (((symbol-function 'message) (lambda (&rest args) (setq said (apply #'format args)))))
           (upcase-region (point) (point-max)))
         (should (equal (with-current-buffer src (buffer-string)) "foo a\nfoo b\nfoo c\n"))
         (should (equal (count-lines (point-min) (point-max)) 4))
         (should (string-search "Not written" said))
         (undo-boundary)
         (let ((last-command nil)) (undo))
         (should (equal rows (buffer-string)))
         (should (= tick (buffer-chars-modified-tick src))))))))

(ert-deftest occur-edit-undo-cannot-adopt-an-independent-source-edit ()
  (with-temp-buffer
    (insert "foo a\n")
    (occur-tests--edit
     (current-buffer) "foo"
     (lambda (src)
       (search-forward "foo a") (undo-boundary) (insert "!") (undo-boundary)
       (with-current-buffer src (goto-char (point-min)) (search-forward "!") (delete-char -1))
       (let ((last-command nil)) (undo))
       (let (said)
         (cl-letf (((symbol-function 'message) (lambda (&rest args) (setq said (apply #'format args)))))
           (end-of-line) (insert "?")
           (should (equal (with-current-buffer src (buffer-string)) "foo a\n"))
           (should (string-search "Not written" said))
           (occur-cease-edit)
           (should (string-search "1 row not written" said))))))))

(ert-deftest occur-edit-undo-cannot-adopt-a-displaced-blank ()
  (with-temp-buffer
    (insert "one\nfoo a\n\nnext\n")
    (occur-tests--edit
     (current-buffer) "foo"
     (lambda (src)
       (forward-line) (search-forward ":")
       (let ((kill-ring nil) (kill-ring-yank-pointer nil) (interprogram-cut-function nil))
         (undo-boundary) (kill-line) (undo-boundary) (insert "bar") (undo-boundary))
       (with-current-buffer src
         (goto-char (point-min)) (forward-line) (delete-region (point) (pos-bol 2)))
       (let ((last-command nil)) (undo))
       (insert "typed")
       (should (equal (with-current-buffer src (buffer-string)) "one\n\nnext\n"))))))

(ert-deftest occur-edit-source-column-and-markers ()
  (with-temp-buffer
    (insert "foo alpha beta\n")
    (let ((tail (copy-marker 12)))
      (occur-tests--edit
       (current-buffer) "foo"
       (lambda (src)
         (search-forward "alpha") (insert "!")
         (should (= (marker-position tail) 13))
         (should (= 8 (with-selected-window (get-buffer-window src) (current-column)))))))))

(ert-deftest occur-edit-kill-line-cannot-adopt-a-displaced-blank ()
  (with-temp-buffer
    (insert "one\nfoo a\n\nnext\n")
    (occur-tests--edit
     (current-buffer) "foo"
     (lambda (src)
       (with-current-buffer src
         (goto-char (point-min)) (forward-line) (delete-region (point) (pos-bol 2)))
       (forward-line) (search-forward ":")
       (let ((kill-ring nil) (kill-ring-yank-pointer nil) (interprogram-cut-function nil) said)
         (cl-letf (((symbol-function 'message) (lambda (&rest args) (setq said (apply #'format args)))))
           (kill-line) (insert "new text")
           (should (equal (with-current-buffer src (buffer-string)) "one\n\nnext\n"))
           (should (string-search "Not written" said))
           (occur-cease-edit)
           (should (string-search "1 row not written" said))))))))

(ert-deftest occur-edit-yank-protected-rows ()
  (pcase-dolist (`(,count ,move ,format)
                 '((1 end-of-line "foo c%s") (2 end-of-line "foo c%s")
                   (1 ignore "%sfoo c") (2 ignore "%sfoo c")))
    (with-temp-buffer
      (insert "foo a\nfoo b\nfoo c\n")
      (occur-tests--edit
       (current-buffer) "foo"
       (lambda (src)
         (forward-line)
         (let* ((kill-ring nil) (kill-ring-yank-pointer nil)
                (interprogram-cut-function nil) (interprogram-paste-function nil)
                (rows (buffer-string))
                (text (lambda () (with-current-buffer src (buffer-string))))
                (row (format format (buffer-substring-no-properties (point) (pos-eol))))
                (written (concat "foo a\nfoo b\n" row "\n")))
           (copy-region-as-kill (point) (if (= count 1) (pos-eol) (pos-bol 3)))
           (forward-line 2) (search-forward ":") (funcall move)
           (undo-boundary) (yank) (undo-boundary)
           (should (= (count-lines (point-min) (point-max)) 4))
           (let ((pasted (buffer-string)))
             (should (equal (funcall text) written))
             (let ((last-command nil)) (undo))
             (should (equal (buffer-string) rows))
             (should (equal (funcall text) "foo a\nfoo b\nfoo c\n"))
             (undo-boundary) (undo-redo)
             (should (equal (buffer-string) pasted))
             (should (equal (funcall text) written))
             (goto-char (point-min)) (search-forward "foo a") (insert "?")
             (should (equal (funcall text) (concat "foo a?" (substring written 5))))
             (goto-char (point-max)) (forward-line -1) (end-of-line) (insert "!")
             (setq written (concat "foo a?\nfoo b\n" row "!\n"))
             (should (equal (funcall text) written))
             ;; Past the last row the copy is a line of its own.
             (goto-char (point-max)) (yank) (search-backward "foo") (insert "?")
             (should (equal (funcall text) written)))))))))

(ert-deftest occur-edit-deleted-line ()
  (with-temp-buffer
    (insert "one\nfoo alpha\nthree\n")
    (occur-tests--edit
     (current-buffer) "foo"
     (lambda (src)
       (with-current-buffer src
         (goto-char (point-min)) (forward-line) (delete-region (point) (pos-bol 2)))
       (search-forward "foo alpha") (insert "!")
       (should (equal (with-current-buffer src (buffer-string)) "one\nthree\n"))))))

(ert-deftest occur-edit-reverted-file ()
  "A revert can strand the marker on an unrelated line."
  (let* ((file (make-temp-file "occur" nil ".txt" "one\nfoo alpha\nthree\n"))
         (source (find-file-noselect file))
         (new "zero\none\nfoo alpha\nthree\nlast\n"))
    (unwind-protect
        (occur-tests--edit
         source "foo"
         (lambda (src)
           (write-region new nil file)
           (with-current-buffer src (revert-buffer t t))
           (search-forward "foo alpha") (insert "!")
           (should (member (with-current-buffer src (buffer-string))
                           (list new "zero\none\nfoo alpha!\nthree\nlast\n")))))
      (with-current-buffer source (set-buffer-modified-p nil))
      (kill-buffer source)
      (delete-file file))))

(ert-deftest occur-edit-counts-unwritten-rows-after-replace ()
  (with-temp-buffer
    (insert "foo a\nfoo b\nfoo c\n")
    (occur-tests--edit
     (current-buffer) "foo"
     (lambda (src)
       (with-current-buffer src
         (goto-char (point-min)) (search-forward "foo b") (insert " newer"))
       (forward-line)
       (perform-replace "foo" "bar" nil nil nil)
       (should (equal (with-current-buffer src (buffer-string)) "bar a\nfoo b newer\nbar c\n"))
       (goto-char (point-min))
       (should (search-forward "bar b"))
       (let (said)
         (cl-letf (((symbol-function 'message) (lambda (&rest args) (setq said (apply #'format args)))))
           (occur-cease-edit))
         (should (string-match-p "1 row.*not written" said)))))))

(ert-deftest occur-edit-protected-text-refuses-the-whole-change ()
  (with-temp-buffer
    (insert "foo abc\n")
    (occur-tests--edit
     (current-buffer) "foo"
     (lambda (src)
       (search-forward "foo abc")
       (with-current-buffer src (put-text-property 1 3 'read-only t))
       (upcase-region (- (point) 7) (point))
       (should (equal (with-current-buffer src (buffer-string)) "foo abc\n"))))))

(ert-deftest occur-edit-checks-after-display-and-undo-clears-the-count ()
  (with-temp-buffer
    (insert "foo a\n")
    (occur-tests--edit
     (current-buffer) "foo"
     (lambda (src)
       (search-forward "foo a")
       (undo-boundary)
       (let ((display (symbol-function 'display-buffer)) said)
         (cl-letf (((symbol-function 'display-buffer)
                    (lambda (&rest args)
                      (prog1 (apply display args)
                        (with-current-buffer src (goto-char (point-min)) (end-of-line) (insert "!"))))))
           (insert "?"))
         (should (equal (with-current-buffer src (buffer-string)) "foo a!\n"))
         (undo-boundary)
         (let ((last-command nil)) (undo))
         (cl-letf (((symbol-function 'message) (lambda (&rest args) (setq said (apply #'format args)))))
           (occur-cease-edit))
         (should-not (string-search "not written" said)))))))

(ert-deftest occur-edit-refusal-leaves-the-next-row-writable ()
  (dolist (reason '(blank killed protected retry))
    (with-temp-buffer
      (insert "first\n\nthird\n")
      (let ((other (generate-new-buffer "other")))
        (unwind-protect
            (save-window-excursion
              (with-current-buffer other (insert "good\n"))
              (occur-1 "^" nil (list (current-buffer) other) "*Occur*")
              (let ((src (current-buffer)) said)
                (with-current-buffer "*Occur*"
                  (occur-edit-mode)
                  (goto-char (point-min))
                  (search-forward (if (eq reason 'blank) "2:" "first"))
                  (with-current-buffer src
                    (pcase reason
                      ('killed (kill-buffer src))
                      ('protected (put-text-property 1 6 'read-only t))
                      ('retry (setq buffer-read-only t))))
                  (cl-letf (((symbol-function 'message) (lambda (&rest args) (setq said (apply #'format args)))))
                    (insert "!")
                    (should (string-match-p "Not written" said))
                    (when (eq reason 'retry)
                      (with-current-buffer src (setq buffer-read-only nil))
                      (insert "?")
                      (should (equal (with-current-buffer src (buffer-string)) "first!?\n\nthird\n")))
                    (goto-char (point-min)) (search-forward "good") (insert "!")
                    (should (equal (with-current-buffer other (buffer-string)) "good!\n"))
                    (occur-cease-edit)
                    (should (eq (eq reason 'retry) (not (string-search "not written" said))))))))
          (kill-buffer other)
          (when (get-buffer "*Occur*") (kill-buffer "*Occur*")))))))

(ert-deftest occur-empty-match-boundaries ()
  "An empty match cannot start a row beyond the searched lines."
  (with-temp-buffer
    (let ((src (current-buffer)) (inhibit-read-only t))
      (with-temp-buffer
        (should (zerop (occur-engine "^$" (list src) (current-buffer) 0 nil nil nil nil nil))))
      (insert "foo\nbar\n")
      (dolist (target (list src (make-overlay 1 5)))
        (with-temp-buffer
          (occur-engine "^" (list target) (current-buffer) 0 nil nil nil nil nil)
          (should (= (count-lines (point-min) (point-max)) (if (overlayp target) 2 3))))))))

(ert-deftest occur-newlines-keep-independent-targets ()
  "A match on a continuation line must not swallow the following row."
  (with-temp-buffer
    (insert "a\nb\nc\nd\n")
    (let ((src (current-buffer)) (inhibit-read-only t))
      (with-temp-buffer
        (occur-engine "\n" (list src) (current-buffer) 0 nil nil nil 'match t)
        (forward-line 4)
        (should (looking-at "      3:c"))
        (should (= 6 (marker-position (occur-mode-find-occurrence))))))))

(ert-deftest occur-source-anchors-and-targets ()
  "Copied lines must not invent buffer boundaries or lose real targets."
  (with-temp-buffer
    (insert "nothing\nabc xyz abc\nlast\n")
    (let ((source (current-buffer))
          (inhibit-read-only t)
          (list-matching-lines-jump-to-current-line nil))
      (with-temp-buffer
        (should (= 1 (occur-engine "\\`abc\\|xyz\\|abc\\'" (list source)
                                   (current-buffer) 0 nil nil nil 'match t)))
        (forward-line 1)
        (let ((target (occur-mode-find-occurrence)))
          (should (eq source (marker-buffer target)))
          (should (= 13 (marker-position target))))
        (search-forward "xyz")
        (should (get-text-property (1- (point)) 'occur-match))
        (should-not (get-text-property (point) 'occur-match))))))

(ert-deftest replace-regexp-adjacent-match-respects-region ()
  (dolist (case '((".." "abcd" "XX" 4 "XXcd")
                  ("..\\|." "abcd" "XX" 4 "XXXXd")
                  ("\\(ab\\)*" "ababab" "X" 6 "Xab")))
    (pcase-let ((`(,regexp ,text ,replacement ,limit ,expected) case))
      (with-temp-buffer
        (insert text)
        (perform-replace regexp replacement nil t nil nil nil 1 limit)
        (should (equal (buffer-string) expected))))))

(ert-deftest replace-kill-matching-lines-modification-hooks ()
  "A hook attached to a later span must not transform earlier kills."
  (dolist (kind '(overlay property))
    (with-temp-buffer
      (insert "hit1\nhit2\n")
      (goto-char (point-min))
      (let ((kill-ring (list "old"))
            (kill-ring-yank-pointer nil)
            (last-command 'other)
            (interprogram-cut-function nil)
            (kill-transform-function nil)
            (hooks (list (lambda (&rest _)
                           (setq kill-transform-function #'ignore)))))
        (if (eq kind 'overlay)
            (overlay-put (make-overlay 6 11) 'modification-hooks hooks)
          (put-text-property 6 11 'modification-hooks hooks))
        (should (= 2 (kill-matching-lines "^hit")))
        (should (eq kill-transform-function #'ignore))
        (should (equal kill-ring '("hit1\n" "old")))))))

(ert-deftest replace-kill-matching-lines-native-group ()
  "The ordinary plan groups later spans for undo when no hooks can intervene."
  (with-temp-buffer
    (insert "hit1\nkeep\nhit2\nkeep\nhit3\n")
    (goto-char (point-min))
    (let ((buffer-undo-list nil)
          (kill-ring nil)
          (kill-ring-yank-pointer nil)
          (last-command 'other)
          (interprogram-cut-function nil))
      (should (= 3 (kill-matching-lines "^hit")))
      (should (equal (car kill-ring) "hit1\nhit2\nhit3\n"))
      (when (fboundp 'romacs--line-events)
        (should (cl-find-if
                 (lambda (entry)
                   (and (eq (car-safe entry) 'apply)
                        (eq (nth 3 entry) 'undo--wrap-and-run-primitive-undo)))
                 buffer-undo-list))))))

(ert-deftest replace-kill-matching-lines-late-transform ()
  "A later transform must leave already committed kills intact."
  (with-temp-buffer
    (insert "hit1\nhit2\n")
    (goto-char (point-min))
    (let* ((kill-ring (list "old"))
           (kill-ring-yank-pointer nil)
           (last-command 'other)
           (interprogram-cut-function nil)
           (kill-transform-function nil)
           (calls 0)
           (after-change-functions
            (list (lambda (&rest _)
                    (when (= (cl-incf calls) 2)
                      (setq kill-transform-function #'ignore))))))
      (should (= 2 (kill-matching-lines "^hit")))
      (should (= calls 2))
      (should (equal kill-ring '("hit1\n" "old"))))))

(ert-deftest replace-copy-matching-lines-basic-and-properties ()
  "Ordinary `copy-matching-lines' preserves text, properties, region edges and state."
  (with-temp-buffer
    (insert (propertize "hit α\n" 'face 'bold)
            "miss\n"
            (propertize "hit β\n" 'face 'italic 'custom-prop 42)
            "tail\n")
    (goto-char (point-min))
    (let ((kill-ring (list "older"))
          (kill-ring-yank-pointer nil)
          (last-command 'other)
          (this-command 'my-cmd)
          (deactivate-mark nil)
          (interprogram-cut-function nil)
          (interprogram-paste-function nil))
      (should (= 2 (copy-matching-lines "^hit")))
      (should (equal-including-properties
               (car kill-ring)
               (concat (propertize "hit α\n" 'face 'bold)
                       (propertize "hit β\n" 'face 'italic 'custom-prop 42))))
      (should (equal (cdr kill-ring) '("older")))
      (should (eq kill-ring-yank-pointer kill-ring))
      (should (eq last-command 'kill-region))
      (should (eq this-command 'my-cmd))
      (should (eq deactivate-mark t))
      (should (= (point) (point-min)))))
  ;; Single match leaves `last-command' untouched; zero matches leaves everything untouched.
  (with-temp-buffer
    (insert "hit1\nmiss\n")
    (goto-char (point-min))
    (let ((kill-ring (list "older"))
          (last-command 'other)
          (this-command 'my-cmd)
          (deactivate-mark nil)
          (interprogram-cut-function nil))
      (should (= 0 (copy-matching-lines "^nope")))
      (should (equal kill-ring '("older")))
      (should (eq last-command 'other))
      (should (eq this-command 'my-cmd))
      (should-not deactivate-mark)
      (should (= 1 (copy-matching-lines "^hit")))
      (should (equal kill-ring '("hit1\n" "older")))
      (should (eq last-command 'other))
      (should (eq this-command 'my-cmd))
      (should (eq deactivate-mark t))))
  ;; Reversed rstart/rend and partial-line region bounds.
  (with-temp-buffer
    (insert "pre hit1\nmid hit2\npost hit3\n")
    (let ((kill-ring nil)
          (last-command nil)
          (interprogram-cut-function nil))
      (should (= 1 (copy-matching-lines "hit2" 18 10)))
      (should (equal kill-ring '("mid hit2\n"))))))

(ert-deftest replace-kill-matching-lines-basic-undo-and-properties ()
  "Ordinary `kill-matching-lines' batches changes and preserves undo and properties."
  (with-temp-buffer
    (buffer-enable-undo)
    (let ((original (concat "hold\n"
                            (propertize "hit1\n" 'face 'bold)
                            "keep\n"
                            (propertize "hit2\n" 'face 'italic)
                            "stay\n"
                            (propertize "hit3\n" 'face 'underline)))
          (changes 0))
      (insert original)
      (setq buffer-undo-list nil)
      (goto-char 3)
      (let ((kill-ring (list "older"))
            (last-command 'other)
            (this-command 'my-cmd)
            (deactivate-mark nil)
            (interprogram-cut-function nil)
            (interprogram-paste-function nil)
            (after-change-functions
             (list (lambda (&rest _) (setq changes (1+ changes))))))
        (should (= 3 (kill-matching-lines "^hit")))
        (should (equal (buffer-string) "hold\nkeep\nstay\n"))
        (should (equal-including-properties
                 (car kill-ring)
                 (concat (propertize "hit1\n" 'face 'bold)
                         (propertize "hit2\n" 'face 'italic)
                         (propertize "hit3\n" 'face 'underline))))
        (should (equal (cdr kill-ring) '("older")))
        (should (eq last-command 'kill-region))
        (should (eq this-command 'kill-region))
        (should (eq deactivate-mark t))
        (should (= (point) 3))
        (should (= changes 3))
        ;; Undo entries carry positive positions like `buffer-substring--filter',
        ;; including entries grouped by `combine-change-calls'.
        (let ((del-entries nil))
          (cl-labels ((walk (entries)
                        (dolist (e entries)
                          (cond
                           ((and (consp e) (stringp (car e)))
                            (push e del-entries))
                           ((and (consp e)
                                 (eq (car e) 'apply)
                                 (eq (nth 3 e) 'undo--wrap-and-run-primitive-undo))
                            (walk (nth 6 e)))))))
            (walk buffer-undo-list))
          (should (= 3 (length del-entries)))
          (should (cl-every (lambda (e) (> (cdr e) 0)) del-entries)))
        (undo-boundary)
        (undo)
        (should (equal-including-properties (buffer-string) original))))))

(ert-deftest replace-matching-lines-append-and-duplicates ()
  "Appending to a prior kill and `kill-do-not-save-duplicates' match GNU."
  (dolist (fn '(copy-matching-lines kill-matching-lines))
    (with-temp-buffer
      (insert "hit1\nmiss\nhit2\n")
      (goto-char (point-min))
      (let ((kill-ring (list "prev\n" "older"))
            (last-command 'kill-region)
            (interprogram-cut-function nil))
        (should (= 2 (funcall fn "^hit")))
        (should (equal kill-ring '("prev\nhit1\nhit2\n" "older")))))
    ;; Duplicate-suppression cases verified against GNU Emacs.
    (dolist (row '((("hit\n" "old") . ("hit\nhit\n" "old"))
                   (("hit\nhit\n" "old") . ("hit\nhit\n" "hit\nhit\n" "old"))
                   (("other" "old") . ("hit\nhit\n" "other" "old"))))
      (with-temp-buffer
        (insert "hit\nhit\n")
        (goto-char (point-min))
        (let ((kill-ring (copy-sequence (car row)))
              (last-command nil)
              (kill-do-not-save-duplicates t)
              (interprogram-cut-function nil))
          (should (= 2 (funcall fn "^hit")))
          (should (equal kill-ring (cdr row))))))))

(ert-deftest replace-matching-lines-yank-handler ()
  "`yank-handler' on the leading kill character keeps GNU's per-append ring entries."
  (when (fboundp 'replace--batch-kill-p)
    (let ((interprogram-cut-function nil))
      (should (replace--batch-kill-p t))
      (should (replace--batch-kill-p nil))))
  (dolist (fn '(copy-matching-lines kill-matching-lines))
    (with-temp-buffer
      (insert (propertize "hit1\n" 'yank-handler '(insert)) "hit2\nhit3\n")
      (goto-char (point-min))
      (let ((kill-ring nil)
            (last-command nil)
            (interprogram-cut-function nil))
        (should (= 3 (funcall fn "^hit")))
        (should (= 3 (length kill-ring)))
        (should (equal-including-properties
                 (nth 0 kill-ring)
                 (concat (propertize "hit1\n" 'yank-handler '(insert)) "hit2\nhit3\n")))
        (should (equal-including-properties
                 (nth 1 kill-ring)
                 (concat (propertize "hit1\n" 'yank-handler '(insert)) "hit2\n")))
        (should (equal-including-properties
                 (nth 2 kill-ring)
                 (propertize "hit1\n" 'yank-handler '(insert))))))))

(ert-deftest replace-matching-lines-user-clipboard-hook-preserved ()
  "User `interprogram-cut-function' and variable watchers observe GNU's exact calls."
  (dolist (fn '(copy-matching-lines kill-matching-lines))
    (with-temp-buffer
      (dotimes (_ 32) (insert "hit\nmiss\n"))
      (goto-char (point-min))
      (let* ((calls 0)
             (chars 0)
             (kill-ring nil)
             (last-command nil)
             (interprogram-paste-function nil)
             (interprogram-cut-function
              (lambda (s &rest _)
                (setq calls (1+ calls)
                      chars (+ chars (length s))))))
        (should (= 32 (funcall fn "^hit")))
        (should (= calls 32))
        (should (= chars 2112))
        (should (= (length (car kill-ring)) 128)))))
  ;; Shipped Romacs interactive clipboard path (`romacs-clipboard-select-text')
  ;; is eligible when unwritten, while `save-interprogram-paste-before-kill' or
  ;; a non-nil `window-system' with `gui-select-text' falls back conservatively.
  (when (fboundp 'replace--batch-kill-p)
    (let ((interprogram-cut-function 'romacs-clipboard-select-text))
      (when (and (not (romacs--written-p 'romacs-clipboard-select-text))
                 (not (romacs--written-p 'romacs--clipboard-set)))
        (should (replace--batch-kill-p t))
        (should (replace--batch-kill-p nil))))
    (let ((interprogram-cut-function nil)
          (save-interprogram-paste-before-kill t))
      (should-not (replace--batch-kill-p t))
      (should-not (replace--batch-kill-p nil)))
    (let ((window-system 'pgtk)
          (interprogram-cut-function #'gui-select-text))
      (should-not (replace--batch-kill-p t))
      (should-not (replace--batch-kill-p nil))))
  ;; Watching `gui--last-selected-text-clipboard' under `gui-select-text' observes every match.
  (when (fboundp 'add-variable-watcher)
    (let* ((watched 0)
           (watcher (lambda (&rest _) (setq watched (1+ watched)))))
      (add-variable-watcher 'gui--last-selected-text-clipboard watcher)
      (unwind-protect
          (with-temp-buffer
            (insert "hit1\nhit2\n")
            (goto-char (point-min))
            (let ((kill-ring nil)
                  (last-command nil)
                  (select-enable-clipboard t)
                  (interprogram-cut-function #'gui-select-text)
                  (interprogram-paste-function nil))
              (should (= 2 (copy-matching-lines "^hit")))
              (should (= watched 2))))
        (remove-variable-watcher 'gui--last-selected-text-clipboard watcher)))))

(ert-deftest replace-matching-lines-filters-and-kill-hooks ()
  "Custom substring filters, dynamic filter installs, transforms, and merge-undo hold."
  ;; Custom `filter-buffer-substring-function' observes updated `(car kill-ring)' on match 2.
  (dolist (fn '(copy-matching-lines kill-matching-lines))
    (with-temp-buffer
      (insert "hit1\nhit2\n")
      (goto-char (point-min))
      (let* ((heads nil)
             (kill-ring (list "old"))
             (last-command nil)
             (interprogram-cut-function nil)
             (filter-buffer-substring-function
              (lambda (beg end &optional delete)
                (push (car kill-ring) heads)
                (buffer-substring--filter beg end delete))))
        (should (= 2 (funcall fn "^hit")))
        (should (equal (nreverse heads) '("old" "hit1\n")))
        (should (equal kill-ring '("hit1\nhit2\n" "old"))))))
  ;; A `before-change-functions' hook installing a filter on the second match
  ;; sees the updated kill ring and does not duplicate callbacks or filter match 2.
  (with-temp-buffer
    (insert "hit1\nkeep\nhit2\n")
    (goto-char (point-min))
    (let* ((seen nil)
           (kill-ring (list "old"))
           (last-command nil)
           (interprogram-cut-function nil)
           (before-change-functions
            (list (lambda (beg _end)
                    (push (cons beg (car kill-ring)) seen)
                    (when (= beg 6)
                      (setq-local filter-buffer-substring-function
                                  (lambda (b e &optional d)
                                    (upcase (buffer-substring--filter b e d)))))))))
      (should (= 2 (kill-matching-lines "^hit")))
      (should (equal (buffer-string) "keep\n"))
      (should (equal (car kill-ring) "hit1\nhit2\n"))
      (should (equal (nreverse seen) '((1 . "old") (6 . "hit1\n"))))))
  ;; Installing a custom uppercase filter from the first deletion's `after-change-functions'
  ;; takes effect on subsequent matches (both native line-plan and multiline paths).
  (dolist (spec '(("hit1\nhit2\nhit3\n" "^hit" 3 "hit1\nHIT2\nHIT3\n")
                  ("hit\ncont1\nhit\ncont2\n" "hit\ncont" 2 "hit\ncont1\nHIT\nCONT2\n")))
    (with-temp-buffer
      (insert (nth 0 spec))
      (goto-char (point-min))
      (let* ((installed nil)
             (kill-ring (list "old"))
             (last-command nil)
             (interprogram-cut-function nil)
             (after-change-functions
              (list (lambda (&rest _)
                      (unless installed
                        (setq installed t)
                        (setq-local filter-buffer-substring-function
                                    (lambda (beg end &optional delete)
                                      (upcase (buffer-substring--filter beg end delete)))))))))
        (should (= (nth 2 spec) (kill-matching-lines (nth 1 spec))))
        (should (equal (buffer-string) ""))
        (should (equal (car kill-ring) (nth 3 spec))))))
  ;; Custom `filter-buffer-substring-function' returning nil on match 0 then string on match 1.
  (with-temp-buffer
    (insert "hit0\nhit1\n")
    (goto-char (point-min))
    (let* ((calls 0)
           (kill-ring (list "prev\n"))
           (last-command 'other)
           (this-command 'my-cmd)
           (interprogram-cut-function nil)
           (filter-buffer-substring-function
            (lambda (beg end &optional delete)
              (setq calls (1+ calls))
              (let ((s (if delete (delete-and-extract-region beg end)
                         (buffer-substring beg end))))
                (if (= calls 1) nil (upcase s))))))
      (should (= 2 (kill-matching-lines "^hit")))
      (should (= calls 2))
      (should (equal (buffer-string) ""))
      (should (equal kill-ring '("prev\nHIT1\n")))
      (should (eq this-command 'kill-region))))
  ;; `kill-transform-function' observes each growing prefix.
  (with-temp-buffer
    (insert "hit1\nhit2\nhit3\n")
    (goto-char (point-min))
    (let* ((seen nil)
           (kill-ring nil)
           (last-command nil)
           (interprogram-cut-function nil)
           (kill-transform-function (lambda (s) (push s seen) s)))
      (should (= 3 (copy-matching-lines "^hit")))
      (should (equal (nreverse seen) '("hit1\n" "hit1\nhit2\n" "hit1\nhit2\nhit3\n")))))
  ;; `kill-append-merge-undo' merges prior undo boundaries on each append.
  (with-temp-buffer
    (buffer-enable-undo)
    (insert "hit1\n")
    (undo-boundary)
    (insert "hit2\n")
    (undo-boundary)
    (insert "hit3\n")
    (goto-char (point-min))
    (let ((kill-ring nil)
          (last-command nil)
          (kill-append-merge-undo t)
          (interprogram-cut-function nil))
      (should (= 3 (copy-matching-lines "^hit")))
      (should (= 0 (cl-count nil buffer-undo-list))))))

(ert-deftest replace-matching-lines-read-only-eof-and-hooks ()
  "Read-only lines, zero-length EOF matches, multiline regexps and mutating hooks match GNU."
  ;; Read-only second line with `kill-read-only-ok' nil and t.
  (dolist (ro-ok '(nil t))
    (with-temp-buffer
      (let ((inhibit-read-only t))
        (insert "hit1\n" (propertize "hit2\n" 'read-only t) "hit3\n"))
      (goto-char (point-min))
      (let ((kill-ring nil)
            (last-command nil)
            (this-command nil)
            (kill-read-only-ok ro-ok)
            (interprogram-cut-function nil)
            (inhibit-message t))
        (if ro-ok
            (progn
              (should (= 3 (kill-matching-lines "^hit")))
              (should (equal (buffer-string) "hit2\n"))
              (should (equal-including-properties
                       (car kill-ring)
                       (concat "hit1\n" (propertize "hit2\n" 'read-only t) "hit3\n"))))
          (should-error (kill-matching-lines "^hit") :type 'text-read-only)
          (should (equal (buffer-string) "hit2\nhit3\n"))
          (should (equal-including-properties
                   (car kill-ring)
                   (concat "hit1\n" (propertize "hit2\n" 'read-only t))))
          (should (eq this-command 'kill-region))
          (should (eq last-command 'kill-region))))))
  ;; Zero-length EOF match after newline.
  (dolist (fn '(copy-matching-lines kill-matching-lines))
    (with-temp-buffer
      (insert "x\n")
      (goto-char (point-min))
      (let ((kill-ring (list "prev"))
            (last-command nil)
            (this-command nil)
            (deactivate-mark nil)
            (interprogram-cut-function nil))
        (should (= 1 (funcall fn "\\'")))
        (should (equal kill-ring '("" "prev")))
        (should (eq deactivate-mark t))
        (should (eq this-command (if (eq fn 'kill-matching-lines) 'kill-region nil))))))
  ;; Multiline regexp exercises shared accumulation loop (declined by native line plan).
  (with-temp-buffer
    (insert "hit\ncont1\nkeep\nhit\ncont2\n")
    (goto-char (point-min))
    (let ((kill-ring nil) (last-command nil) (interprogram-cut-function nil))
      (should (= 2 (kill-matching-lines "hit\ncont")))
      (should (equal (buffer-string) "keep\n"))
      (should (equal kill-ring '("hit\ncont1\nhit\ncont2\n")))))
  ;; Mutating `after-change-functions' on first deletion resumes cleanly.
  (with-temp-buffer
    (insert "zap\nzap\n")
    (goto-char (point-min))
    (let* ((fired nil)
           (kill-ring nil)
           (last-command nil)
           (interprogram-cut-function nil)
           (after-change-functions
            (list (lambda (&rest _)
                    (unless fired
                      (setq fired t)
                      (save-excursion
                        (goto-char (point-min))
                        (when (looking-at "zap")
                          (replace-match "keep"))))))))
      (should (= 1 (kill-matching-lines "zap")))
      (should (equal (buffer-string) "keep\n"))
      (should (equal kill-ring '("zap\n")))))
  ;; A change hook moving point to `point-max' on first deletion still kills all matches.
  (with-temp-buffer
    (insert "hit1\nhit2\nhit3\n")
    (goto-char (point-min))
    (let ((kill-ring nil)
          (last-command nil)
          (interprogram-cut-function nil)
          (after-change-functions
           (list (lambda (&rest _) (goto-char (point-max))))))
      (should (= 3 (kill-matching-lines "^hit")))
      (should (equal (buffer-string) ""))
      (should (equal kill-ring '("hit1\nhit2\nhit3\n"))))))

(ert-deftest replace-matching-lines-z-advice-fallback ()
  "Advising kill/copy/selection functions disables batching and observes every call.
Named last alphabetically because advising marks symbols written for the session."
  ;; 1. Overriding `gui-backend-set-selection' disables only the cut-function guard.
  (let ((seen 0))
    (cl-letf (((symbol-function 'gui-backend-set-selection)
               (lambda (&rest _) (setq seen (1+ seen)) nil)))
      (with-temp-buffer
        (insert "hit1\nhit2\nhit3\n")
        (goto-char (point-min))
        (let ((kill-ring nil)
              (last-command nil)
              (interprogram-cut-function #'gui-select-text)
              (interprogram-paste-function nil))
          (when (fboundp 'replace--unwritten-p)
            (should-not (replace--ordinary-cut-function-p))
            (should (replace--unwritten-p 'copy-region-as-kill))
            (should (replace--unwritten-p 'kill-new)))
          (should (= 3 (copy-matching-lines "^hit")))
          (should (= seen 3))))))
  ;; 2. Advised `copy-region-as-kill' runs when `kill-matching-lines' hits a read-only line.
  (let ((copied 0))
    (let ((spy (lambda (&rest _) (setq copied (1+ copied)))))
      (advice-add 'copy-region-as-kill :before spy)
      (unwind-protect
          (with-temp-buffer
            (let ((inhibit-read-only t))
              (insert "hit1\n" (propertize "hit2\n" 'read-only t) "hit3\n"))
            (goto-char (point-min))
            (let ((kill-ring nil)
                  (last-command nil)
                  (kill-read-only-ok t)
                  (interprogram-cut-function nil)
                  (inhibit-message t))
              (when (fboundp 'replace--unwritten-p)
                (should-not (replace--unwritten-p 'copy-region-as-kill))
                (should-not (replace--batch-kill-p nil))
                (should (replace--unwritten-p 'kill-new)))
              (should (= 3 (kill-matching-lines "^hit")))
              (should (= copied 1))))
        (advice-remove 'copy-region-as-kill spy))))
  ;; 3. Advising `kill-new' marks `kill-new' written and observes every match.
  (let ((seen 0))
    (let ((spy (lambda (&rest _) (setq seen (1+ seen)))))
      (advice-add 'kill-new :before spy)
      (unwind-protect
          (with-temp-buffer
            (insert "hit1\nhit2\nhit3\n")
            (goto-char (point-min))
            (let ((kill-ring nil) (last-command nil) (interprogram-cut-function nil))
              (when (fboundp 'replace--unwritten-p)
                (should-not (replace--unwritten-p 'kill-new))
                (should-not (replace--batch-kill-p t)))
              (should (= 3 (copy-matching-lines "^hit")))
              (should (= seen 3))))
        (advice-remove 'kill-new spy)))))

(provide 'replace-matching-lines-tests)
;;; replace-matching-lines-tests.el ends here
