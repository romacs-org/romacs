;;; org-bibtex-first-use-tests.el --- Org without bibtex until a use of it  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Unload bibtex between callers so each must initialize its own dialect.
;; Run compiled as well to check the dynamic bindings of BibTeX and Imenu
;; options in libraries that load before them.

;;; Code:

(require 'ert)
(require 'ert-x)
(require 'org)
(require 'ol-bibtex)
(require 'oc-basic)
(require 'ox-ascii)

(defconst org-bibtex-first-use-tests--entry
  "@string{jm = \"Journal of Machines\"}\n
@Article{knuth84,
  author = {Knuth, Donald and Lamport, Leslie},
  title = {Literate Programming in the Large},
  journal = jm,
  year = 1984\n}\n")

(ert-deftest org-bibtex-first-use-loads-bibtex ()
  "Basic export leaves bibtex unloaded.  Each Org caller works on first use."
  (should-not (featurep 'bibtex))
  (ert-with-temp-file bibliography
    :suffix ".bib"
    :text org-bibtex-first-use-tests--entry
    (with-temp-buffer
      (insert "#+bibliography: " bibliography "\n#+cite_export: basic\n"
              "See [cite:@knuth84].\n\n#+print_bibliography:\n")
      (org-mode)
      ;; The native bibliography reader expands @string itself.
      (should (string-search "Journal of Machines" (org-export-as 'ascii nil nil t))))
    (should-not (featurep 'bibtex))
    (with-temp-buffer
      (insert org-bibtex-first-use-tests--entry)
      (search-backward "author")
      (should (equal (org-create-file-search-in-bibtex) "knuth84"))
      (should (equal org-bibtex-description
                     "Knuth & Lamport 1984: Literate Programming Large"))))
  (unload-feature 'bibtex)
  (with-temp-buffer
    (org-mode)
    (insert "* Literate Programming\n:PROPERTIES:\n:BTYPE: article\n"
            ":AUTHOR: Knuth, Donald\n:YEAR: 1984\n:JOURNAL: Computing\n:END:\n")
    (goto-char (point-min))
    (let ((org-bibtex-autogen-keys t)) (org-bibtex-autokey))
    (should (string-prefix-p "knuth84" (org-entry-get nil "CUSTOM_ID"))))
  (unload-feature 'bibtex)
  (with-temp-buffer
    (text-mode)
    (setq-local bibtex-dialect 'biblatex
                imenu-generic-expression '((nil "^Title" 0))
                imenu-case-fold-search nil)
    ;; Only biblatex recognizes @Online.
    (insert "@Online{web, title={Literate Programming}}")
    (search-backward "title")
    (should (equal "web" (cdr (assq :key (car (org-bibtex-read))))))
    (should (equal imenu-generic-expression '((nil "^Title" 0))))
    (should-not imenu-case-fold-search)))

(provide 'org-bibtex-first-use-tests)
;;; org-bibtex-first-use-tests.el ends here
