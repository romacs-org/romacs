;;; gnosis-test-cloze.el --- Cloze extraction tests  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Free Software Foundation, Inc.

;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Tests for cloze extraction, tag removal, and Anki-like syntax
;; ({{cN::answer::hint}}).  All tested functions are pure — no database needed.

;;; Code:

(require 'ert)
(require 'gnosis)
(require 'gnosis-export-import)

(require 'gnosis-test-helpers)

(ert-deftest gnosis-test-cloze-extract-single-brace ()
  "Extract a single cloze with single braces and single colon."
  (let ((result (gnosis-cloze-extract-contents "{c1:Penicillin}")))
    (should (equal result '(("Penicillin"))))))

(ert-deftest gnosis-test-cloze-extract-no-cloze ()
  "Plain text without clozes returns empty list."
  (should (null (gnosis-cloze-extract-contents "No clozes here"))))

(ert-deftest gnosis-test-cloze-remove-single-brace ()
  "Single-brace cloze tags are removed."
  (should (string= (gnosis-cloze-remove-tags "{c1:drug}")
                   "drug")))

(ert-deftest gnosis-test-cloze-check-missing ()
  "Cloze check returns nil when an answer is not in the sentence."
  (should-not (gnosis-cloze-check "Penicillin treats infections"
                                  '("Amoxicillin"))))

(ert-deftest gnosis-test-cloze-pipeline-multi-group ()
  "Full pipeline: two cX groups, one with hint."
  (let* ((text "{{c1::Enterotoxins::Which exotoxin}} from {{c2::Staph aureus}}")
         (contents (gnosis-cloze-extract-contents text))
         (answers (gnosis-cloze-extract-answers contents))
         (hints (gnosis-cloze-extract-hints contents))
         (clean (gnosis-cloze-remove-tags text)))
    (should (= (length answers) 2))
    (should (equal (nth 0 answers) '("Enterotoxins")))
    (should (equal (nth 1 answers) '("Staph aureus")))
    (should (equal (nth 0 hints) '("Which exotoxin")))
    (should (equal (nth 1 hints) '(nil)))
    (should (string= clean "Enterotoxins from Staph aureus"))
    (should (gnosis-cloze-check clean (nth 0 answers)))
    (should (gnosis-cloze-check clean (nth 1 answers)))))

(ert-deftest gnosis-test-cloze-pipeline-same-group-with-hints ()
  "Full pipeline: same cX group, multiple clozes each with hint."
  (let* ((text "associated with {{c2::cleft lip::face}} and {{c2::cleft palate::face}}")
         (contents (gnosis-cloze-extract-contents text))
         (answers (gnosis-cloze-extract-answers contents))
         (hints (gnosis-cloze-extract-hints contents))
         (clean (gnosis-cloze-remove-tags text)))
    (should (= (length answers) 1))
    (should (equal (car answers) '("cleft lip" "cleft palate")))
    (should (equal (car hints) '("face" "face")))
    (should (string= clean "associated with cleft lip and cleft palate"))
    (should (gnosis-cloze-check clean (car answers)))))

(ert-deftest gnosis-test-cloze-pipeline-colon-in-content ()
  "Full pipeline: multi-line cloze with colon in content (smiley)."
  (let* ((text "Is valproate used to prevent relapse or treat acute {{c2::mania}} in bipolar disorder?\n{{c1::Both :)}}")
         (contents (gnosis-cloze-extract-contents text))
         (answers (gnosis-cloze-extract-answers contents))
         (hints (gnosis-cloze-extract-hints contents))
         (clean (gnosis-cloze-remove-tags text)))
    (should (= (length answers) 2))
    (should (equal (nth 0 answers) '("mania")))
    (should (equal (nth 1 answers) '("Both :)")))
    (should (equal (nth 0 hints) '(nil)))
    (should (equal (nth 1 hints) '(nil)))
    (should (string= clean "Is valproate used to prevent relapse or treat acute mania in bipolar disorder?\nBoth :)"))
    (should (gnosis-cloze-check clean (nth 0 answers)))
    (should (gnosis-cloze-check clean (nth 1 answers)))))

(ert-deftest gnosis-test-cloze-pipeline-multiline-members ()
  "Keep multiline members, group order, punctuation and aligned hints."
  (dolist (text '("A {{c1::α\n2*3*4::first\nhint}} B {{c2::5 mg/kg/day}} C {{c1::gene_alpha_beta::last}}"
                  "A {c1:α\n2*3*4::first\nhint} B {c2:5 mg/kg/day} C {c1:gene_alpha_beta::last}"))
    (let* ((before (copy-sequence text))
           (contents (gnosis-cloze-extract-contents text))
           (snapshot (copy-tree contents t)))
      (should (equal contents '(("α\n2*3*4::first\nhint" "gene_alpha_beta::last")
                                ("5 mg/kg/day"))))
      (should (equal (gnosis-cloze-extract-answers contents)
                     '(("α\n2*3*4" "gene_alpha_beta") ("5 mg/kg/day"))))
      (should (equal (gnosis-cloze-extract-hints contents)
                     '(("first\nhint" "last") (nil))))
      (should (equal (gnosis-cloze-remove-tags text)
                     "A α\n2*3*4 B 5 mg/kg/day C gene_alpha_beta"))
      (should (equal contents snapshot))
      (should (equal text before)))))

(ert-deftest gnosis-test-cloze-multiline-hint-split ()
  "Split at the first hint separator and preserve the entire multiline hint."
  (let* ((contents '(("α\n2*3*4::first\nsecond::third" "gene_alpha_beta::\n")
                     ("5 mg/kg/day\n/_*")))
         (before (copy-tree contents t)))
    (should (equal (gnosis-cloze-extract-answers contents)
                   '(("α\n2*3*4" "gene_alpha_beta") ("5 mg/kg/day\n/_*"))))
    (should (equal (gnosis-cloze-extract-hints contents)
                   '(("first\nsecond::third" "\n") (nil))))
    (should (equal contents before))))

(provide 'gnosis-test-cloze)

;;; gnosis-test-cloze.el ends here
