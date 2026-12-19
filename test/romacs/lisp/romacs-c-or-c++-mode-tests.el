;;; romacs-c-or-c++-mode-tests.el --- C/C++ header detection tests -*- lexical-binding: t; -*-

(require 'ert)
(require 'c-ts-mode)

(defun romacs-c-or-c++-mode-tests--detect (content)
  "Return `major-mode' selected by `c-or-c++-mode' for CONTENT."
  (with-temp-buffer
    (insert content)
    (c-or-c++-mode)
    major-mode))

(ert-deftest romacs-c-or-c++-mode-namespace-newline-selects-cpp ()
  "`c-or-c++-mode' recognizes newline-separated namespace braces as C++."
  (dolist (content '("namespace\n{\n}\n"
                     "namespace\n\t {\n}\n"
                     "namespace foo\n{\n}\n"
                     "namespace foo::bar\n\t {\n}\n"
                     "inline namespace foo\n{\n}\n"
                     "inline namespace foo::bar\n\t {\n}\n"
                     "  namespace \t foo \n\n  {\n}\n"
                     "namespace {\n}\n"))
    (should (eq (romacs-c-or-c++-mode-tests--detect content) 'c++-ts-mode))))

(ert-deftest romacs-c-or-c++-mode-namespace-non-matches-stay-c ()
  "`c-or-c++-mode' keeps comments and non-namespace C headers in C mode."
  (dolist (content '("// namespace\n{\n}\n"
                     " * namespace\n\t {\n}\n"
                     "int namespace_x;\n{\n}\n"
                     "namespace_t\n{\n}\n"
                     "int f(int namespace)\n{\n  return namespace;\n}\n"
                     "struct Blah_42\n{\n  int x;\n};\n"
                     "#include <string.h>\n"))
    (should (eq (romacs-c-or-c++-mode-tests--detect content) 'c-ts-mode))))

(ert-deftest romacs-c-or-c++-mode-header-auto-mode-alist ()
  "Visiting `.h' files via `auto-mode-alist' dispatches `c-or-c++-mode'."
  (let ((dir (make-temp-file "romacs-c-or-cpp-" t))
        (buffers nil))
    (unwind-protect
        (dolist (case '(("cpp.h" "namespace\n\t {\nint x;\n}\n" c++-ts-mode)
                        ("c.h" "int x;\n" c-ts-mode)))
          (let ((file (expand-file-name (nth 0 case) dir)))
            (with-temp-file file
              (insert (nth 1 case)))
            (let ((buf (find-file-noselect file)))
              (push buf buffers)
              (with-current-buffer buf
                (should (eq major-mode (nth 2 case)))))))
      (dolist (buf buffers)
        (when (buffer-live-p buf)
          (kill-buffer buf)))
      (delete-directory dir t))))

;;; romacs-c-or-c++-mode-tests.el ends here
