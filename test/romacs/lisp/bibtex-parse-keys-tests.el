;;; bibtex-parse-keys-tests.el --- The keys BibTeX completion offers -*- lexical-binding: t; -*-

(require 'ert)
(require 'bibtex)

(ert-deftest bibtex-parse-keys-once-each-in-order ()
  "Entries come first in buffer order, then the crossrefs no entry defines.
A key given twice counts once, and an entry stays an entry when it is also
a crossref.  Both parsers agree."
  (with-temp-buffer
    (insert "@String{jj = {Journal}}\n"
            "@article{b, crossref = {parent}, title = {T}}\n"
            "@article{a, crossref = {zed}, title = {T}}\n"
            "@article{b, crossref = {later}, title = {T}}\n"
            "@article{B, crossref = {zed}, title = {T}}\n"
            "@book{parent, title = {T}}\n")
    (bibtex-mode)
    (dolist (bibtex-parse-keys-fast '(t nil))
      (should (equal (bibtex-parse-keys)
                     '(("b" . t) ("a" . t) ("B" . t) ("parent" . t)
                       ("later") ("zed")))))))

;;; bibtex-parse-keys-tests.el ends here
