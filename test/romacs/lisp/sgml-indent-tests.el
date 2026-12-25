;;; sgml-indent-tests.el --- Indenting markup keeps preformatted text -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(require 'sgml-mode)

(defun sgml-indent-tests--reindent (mode text)
  "Return TEXT with every line indented in MODE."
  (with-temp-buffer
    (insert text)
    (funcall mode)
    (let ((inhibit-message t))
      (indent-region (point-min) (point-max)))
    (buffer-string)))

(ert-deftest sgml-indent-tests-html-keeps-preformatted-text ()
  "Lines inside <pre> or <textarea>, in any case, stay; the others move."
  (should (equal (sgml-indent-tests--reindent
                  'html-mode
                  (concat "<div>\n<PRE>\n     a\n <b>\n   c\n</b>\n</PRE>\n"
                          "<textarea\nrows=2>\n    d\n</textarea>\n<i>\ne\n</i>\n</div>\n"))
                 (concat "<div>\n  <PRE>\n     a\n <b>\n   c\n </b>\n</PRE>\n"
                         "  <textarea\nrows=2>\n    d\n</textarea>\n"
                         "  <i>\n    e\n  </i>\n</div>\n"))))

(defun sgml-indent-tests--calls (function mode text &optional unfontified)
  "Count calls to FUNCTION, without arguments, to indent TEXT's last line.
MODE is the major mode.  With UNFONTIFIED leave font lock off."
  (with-temp-buffer
    (insert text)
    (funcall mode)
    (unless unfontified
      (font-lock-mode 1)
      (font-lock-fontify-region (point-min) (point-max)))
    (goto-char (point-max))
    (forward-line -1)
    (let ((calls 0) (original (symbol-function function)))
      (cl-letf (((symbol-function function)
                 (lambda (&rest args)
                   (unless args (incf calls))
                   (apply original args))))
        (sgml-indent-line))
      calls)))

(ert-deftest sgml-indent-tests-no-context-without-preformatted-tags ()
  "Only the walk for the column, which passes `empty', asks for context."
  (dolist (mode '(xml-mode html-mode))
    (should (= 0 (sgml-indent-tests--calls
                  'sgml-get-context mode "<div>\n<b>x</b>\n<i>y</i>\n")))))

(ert-deftest sgml-indent-tests-closed-elements-cost-no-parse ()
  "Siblings after a closed or commented <pre> are not parsed one by one."
  (dolist (before '("<pre>old</pre>" "<prefix></prefix>" "<!-- <pre> -->"
                    "<textarea>a</textarea><PRE>\nb</pre>"))
    (dolist (unfontified '(nil t))
      (let ((calls (lambda (n)
                     (sgml-indent-tests--calls
                      'sgml-parse-tag-backward 'html-mode
                      (concat "<div>\n" before "\n"
                              (apply #'concat (make-list n "<p>text</p>\n"))
                              "<b>x</b>\n")
                      unfontified))))
        (should (= (funcall calls 20) (funcall calls 80)))))))

(ert-deftest sgml-indent-tests-nameless-tag-around-line ()
  "A processing instruction after a bare < holds the line but has no name."
  (should (equal (sgml-indent-tests--reindent
                  'html-mode "<pre>\na < b\n<?php $c->d ?>\n")
                 "<pre>\na < b\n    <?php $c->d ?>\n")))

;;; sgml-indent-tests.el ends here
