;;; compile-filter-and-rust-tests.el --- Tests for compilation-filter order and rust regex -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ansi-color)
(require 'compile)
(require 'ert)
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

;;; compile-filter-and-rust-tests.el ends here
