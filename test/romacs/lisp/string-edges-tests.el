;;; string-edges-tests.el --- Strings over the edge of a syntax slice -*- lexical-binding: t; -*-
;;; Commentary:
;; `syntax-propertize' works in slices, and redisplay asks chunk by chunk.
;; A string that begins in one and ends in another must read as in one run,
;; or all the text after it is taken for a string.
;;; Code:
(require 'ert)
(require 'cl-lib)
(require 'perl-mode)
(require 'sh-script)

(defconst string-edges-tests--texts
  '((perl-mode "$x =~ s\"one\ntwo\nthree\"four\nfive\nsix\";\n"
               "$x =~ s'one\n$two\nthree'four\n$five$\nsix$';\n"
               "$x =~ tr\"one\ntwo\\\"\"four\nfive\n\"d;\n"
               "$x = q\n{it's\none};\n" "$x = qw\n\n (it's\none);\n"
               "$x =~ s{it's\none}\n{it's\ntwo};\n" "$x =~ s/it's\none/it's\ntwo/;\n"
               "$x = <<'EOF';\nit's\none\nEOF\n")
    (sh-mode "x=\"one\ntwo\n$(echo \"it's\")\nthree\n$(echo \"it's\n\" \"four\")\"\n"
             "x=\"one\ntwo `echo \"it's\"`\nthree\"\n"
             "x=\"one \\\ntwo\n$(echo \"it's\")\"\n"
             "x=\"one\n$(echo '\"' \"$(echo \"it's\n\")\"\n)\"\n"
             "cat <<EOF\nit's\n\"one\nEOF\n"))
  "By mode, statements over several lines, each complete.")

(defun string-edges-tests--syntax (text mode edges)
  "What TEXT in MODE reads as, propertized to each of EDGES and then on."
  (with-temp-buffer
    (insert text)
    (funcall mode)
    (let ((syntax-propertize-chunk-size 1) (pos (point-min)) found)
      (mapc #'syntax-propertize edges)
      (push (cons (nth 0 (syntax-ppss (point-max))) (nth 8 (syntax-ppss (point-max)))) found)
      (while (< pos (point-max))
        (let ((value (get-text-property pos 'syntax-table)))
          (when value (push (cons pos value) found)))
        (setq pos (1+ pos)))
      (nreverse found))))

(ert-deftest string-edges-read-as-one-run ()
  (let ((inhibit-message t))
    (pcase-dolist (`(,mode . ,texts) string-edges-tests--texts)
      (dolist (text texts)
        (ert-info ((format "%S" text))
          (let* ((text (concat "a b;\n" text "c d;\n"))
                 (edges (number-sequence 1 (length text)))
                 (whole (string-edges-tests--syntax text mode nil)))
            (should (equal (car whole) '(0 . nil)))
            (should (equal (string-edges-tests--syntax text mode edges) whole))
            (dolist (edge edges)
              (should (equal (cons edge (string-edges-tests--syntax text mode (list edge)))
                             (cons edge whole))))))))))

(provide 'string-edges-tests)
;;; string-edges-tests.el ends here
