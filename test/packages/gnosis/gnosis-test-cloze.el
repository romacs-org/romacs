;;; gnosis-test-cloze.el --- Cloze extraction tests  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Free Software Foundation, Inc.

;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Tests for cloze extraction, tag removal, and Anki-like syntax
;; ({{cN::answer::hint}}).  All tested functions are pure.

;;; Code:

(require 'ert)
(require 'gnosis)
(require 'gnosis-export-import)

(require 'gnosis-test-helpers)

;; (TEXT ANSWERS HINTS CLEAN), groups in order of first appearance.
(defconst gnosis-test-cloze--rows
  '(("The {{c1::mitochondria}} is the {{c2::powerhouse}} of the cell"
     (("mitochondria") ("powerhouse")) ((nil) (nil))
     "The mitochondria is the powerhouse of the cell")
    ("{c1:Penicillin}" (("Penicillin")) ((nil)) "Penicillin")
    ("{{c1::rapid::rapid or slow}}-onset food poisoning"
     (("rapid")) (("rapid or slow")) "rapid-onset food poisoning")
    ("{{c2::cleft lip::face}} and {{c2::cleft palate::face}}"
     (("cleft lip" "cleft palate")) (("face" "face"))
     "cleft lip and cleft palate")
    ("treat acute {{c2::mania}}?\n{{c1::Both :)}}"
     (("mania") ("Both :)")) ((nil) (nil)) "treat acute mania?\nBoth :)")
    ("A {{c1::α\n2*3*4::first\nhint}} B {{c2::5 mg/kg/day}} C {{c1::gene_alpha_beta::last}}"
     (("α\n2*3*4" "gene_alpha_beta") ("5 mg/kg/day"))
     (("first\nhint" "last") (nil))
     "A α\n2*3*4 B 5 mg/kg/day C gene_alpha_beta")
    ("A {c1:α\n2*3*4::first\nhint} B {c2:5 mg/kg/day} C {c1:gene_alpha_beta::last}"
     (("α\n2*3*4" "gene_alpha_beta") ("5 mg/kg/day"))
     (("first\nhint" "last") (nil))
     "A α\n2*3*4 B 5 mg/kg/day C gene_alpha_beta")
    ;; The first separator splits; the hint keeps the rest.
    ("{{c1::x::second::third}} {{c2::y::\n}}"
     (("x") ("y")) (("second::third") ("\n")) "x y")
    ("No clozes here" nil nil "No clozes here")))

(ert-deftest gnosis-test-cloze-syntax ()
  "Answers, hints and the clean sentence come apart from Anki-like markup."
  (pcase-dolist (`(,text ,answers ,hints ,clean) gnosis-test-cloze--rows)
    (ert-info (text)
      (let* ((before (copy-sequence text))
             (contents (gnosis-cloze-extract-contents text))
             (snapshot (copy-tree contents t)))
        (should (equal (gnosis-cloze-extract-answers contents) answers))
        (should (equal (gnosis-cloze-extract-hints contents) hints))
        (should (equal (gnosis-cloze-remove-tags text) clean))
        (should (equal contents snapshot))
        (should (equal text before))))))

(ert-deftest gnosis-test-cloze-check ()
  "Every answer must be present in the sentence."
  (pcase-dolist (`(,answers ,expected) '((("Penicillin" "infections") t)
                                         (("Penicillin" "Amoxicillin" "infections") nil)
                                         (nil t)))
    (ert-info ((format "%S" answers))
      (should (eq expected (not (not (gnosis-cloze-check
                                      "Penicillin treats infections" answers))))))))

(provide 'gnosis-test-cloze)

;;; gnosis-test-cloze.el ends here
