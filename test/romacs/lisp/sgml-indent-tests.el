;;; sgml-indent-tests.el --- Indenting markup keeps preformatted text -*- lexical-binding: t; -*-

(require 'ert)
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

;;; sgml-indent-tests.el ends here
