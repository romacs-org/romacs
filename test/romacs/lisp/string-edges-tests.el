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
               "$x =~ s'one\ntwo$'three\nfour';\n"
               "$x =~ tr\"one\ntwo\\\"\"four\nfive\n\"d;\n"
               "$x = q\n{it's\none};\n" "$x = qw\n\n (it's\none);\n"
               "$x =~ s{it's\none}\n{it's\ntwo};\n" "$x =~ s/it's\none/it's\ntwo/;\n"
               "$x =~ s{it's\none}\n{f(\"it's\")\n}e;\n"
               "$x = <<'EOF';\nit's\none\nEOF\n"
               ;; No operators.
               "%x = (y\n=> 1);\n" "$h{\ns\n} = 1;\n" "$o->q\n(1);\n" "sub y\n{ 1; }\n"
               "foo_s\n(1);\n" "# q\n{ 1; }\n" "f(S\n(1), $s\n);\n"
               "=pod\n\nit's s\n\n=cut\n\n(1);\n"
               "=pod\n\nSee sub s\n\n=cut\n\n(1);\n"
               "# see sub q\n/it's/;\n" "$x = \"see sub s\n$\";\n"
               "sub s {\n1; }\n" "sub tr\n{ 1; }\n"
               ;; A regexp, or a division, on a line of its own.
               "%h = (k =>\n/it's/\n);\n" "$a &&\n/it's/;\n" "$a ||\n\n/it's/;\n"
               "@x = grep {\n/it's/ } @y;\n" "$x = $a +\n/it's/;\n"
               "$x = $a\n/ 2;\n" "$x = f($a)\n/ 2;\n" "$x = $h{a}\n/ 2;\n" "$x++\n/ 2;\n"
               ;; What the edge must leave alone: it depends on the lines above.
               ("sub foo\n($) # s\n" . "{ 1; }\n")
               ("my %h = ( k =>\n /it's/ # s\n" . ");\n")
               ("my %h = ( k =>\n /it's/, k => q\n" . "{it's});\n"))
    (sh-mode "x=\"one\ntwo\n$(echo \"it's\")\nthree\n$(echo \"it's\n\" \"four\")\"\n"
             "x=\"one\ntwo `echo \"it's\"`\nthree\"\n"
             "x=\"one \\\ntwo\n$(echo \"it's\")\"\n"
             "x=\"one\n$(echo '\"' \"$(echo \"it's\n\")\"\n)\"\n"
             "x=\"one\n\\$(two \\\"\n\\` $((1 + 2))\n$x $(echo \"it's\")\"\n"
             "cat <<EOF\nit's\n\"one\nEOF\n"
             ("x=\"it's \\" . "$(one\"\n") ("x=\"it's \\" . "\" $(echo \"it's\")\"\n")))
  "By mode, statements over several lines, each complete.
One in two halves is cut between them only.")

(defun string-edges-tests--syntax (text mode size &optional edges)
  "What TEXT in MODE reads as, propertized to each of EDGES and then on.
SIZE is that of the first slice of each call."
  (with-temp-buffer
    (insert text)
    (funcall mode)
    (let ((syntax-propertize-chunk-size 1) (syntax-propertize-slice-size size)
          (pos (point-min)) found)
      (mapc #'syntax-propertize edges)
      (push (cons (nth 0 (syntax-ppss (point-max))) (nth 8 (syntax-ppss (point-max)))) found)
      (while (< pos (point-max))
        (let ((value (get-text-property pos 'syntax-table)))
          (when value (push (cons pos value) found)))
        (setq pos (1+ pos)))
      (nreverse found))))

(defun string-edges-tests--check (text mode edges)
  "Check that TEXT in MODE reads the same cut at each of EDGES as in one run."
  (let ((whole (string-edges-tests--syntax text mode 16000)))
    (should (equal (car whole) '(0 . nil)))
    (should (equal (string-edges-tests--syntax text mode 16000 edges) whole))
    (dolist (edge edges)
      (should (equal (cons edge (string-edges-tests--syntax text mode 16000 (list edge)))
                     (cons edge whole)))
      ;; In one call the states known at the edge are kept.
      (should (equal (list 'one-call edge (string-edges-tests--syntax text mode (1- edge)))
                     (list 'one-call edge whole))))))

(ert-deftest string-edges-read-as-one-run ()
  (let ((inhibit-message t))
    (pcase-dolist (`(,mode . ,texts) string-edges-tests--texts)
      (dolist (text texts)
        (ert-info ((format "%S" text))
          (if (stringp text)
              (string-edges-tests--check (concat "a b;\n" text "c d;\n") mode
                                         (number-sequence 2 (+ 10 (length text))))
            ;; Lines too long are cut anywhere.
            (let ((syntax-wholeline-max 1))
              (string-edges-tests--check (concat (car text) (cdr text) "c d;\n") mode
                                         (list (1+ (length (car text))))))))))))

(provide 'string-edges-tests)
;;; string-edges-tests.el ends here
