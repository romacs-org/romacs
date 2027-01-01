;;; org-bibtex-first-use-tests.el --- Org without bibtex until a use of it  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; One test, as its order matters: the first use of bibtex loads it for
;; every use after.  Run compiled as well: only there do options bound by a
;; `let' in a file that does not declare them stay lexical.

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
  "Basic export leaves bibtex unloaded until Org builds a link description."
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
                     "Knuth & Lamport 1984: Literate Programming Large")))))

(provide 'org-bibtex-first-use-tests)
;;; org-bibtex-first-use-tests.el ends here
