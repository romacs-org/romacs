;;; romacs-ui-card-tests.el --- Cards and bubbles -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
(require 'ert)
(require 'cl-lib)
(require 'romacs-ui-card)

(defun romacs-ui-card-tests--blocks (text)
  "The distinct boxes in TEXT, in order."
  (let ((at 0) (blocks nil))
    (while (< at (length text))
      (let ((block (get-text-property at 'romacs-block text)))
        (when (and block (not (memq block blocks))) (push block blocks)))
      (setq at (next-single-property-change at 'romacs-block text (length text))))
    (nreverse blocks)))

(ert-deftest romacs-ui-card-is-one-box-of-plain-words ()
  (let ((card (romacs-ui-card "one\ntwo\nthree\n" :look 'success :head (romacs-ui-card-head "Build" :look 'success)
                              :footer "RET opens")))
    (should (equal (substring-no-properties card) "Build\none\ntwo\nthree\nRET opens\n"))
    ;; One record from its first character to its last, whatever its lines.
    (should (= 1 (length (romacs-ui-card-tests--blocks card))))
    (should (= (length card) (next-single-property-change 0 'romacs-block card (length card))))
    (should (equal (get-text-property 0 'wrap-prefix card) (get-text-property 0 'line-prefix card)))
    (let ((look (cdr (get-text-property 0 'romacs-block card))))
      (should (eq (plist-get look :face) 'romacs-ui-surface-success))
      (should (eq (plist-get look :rail) 'romacs-ui-success)))))

(ert-deftest romacs-ui-card-outline-has-no-rail ()
  (let ((look (cdr (get-text-property 0 'romacs-block (romacs-ui-card "sent" :outline t :look 'accent)))))
    (should (plist-get look :edge))
    (should-not (plist-get look :rail))))

;; Defect: an input opened in place of a field lies beside it, or over text
;; that is there while the field is scrolled away.
(ert-deftest romacs-ui-box-is-where-its-line-shows ()
  (let ((body '(14 43 1014 943))
        (field (romacs-ui-box :left 2 :inset-right '(30) :radius 14 :pad '(16 . 12))))
    (cl-flet ((place (boxes top) (romacs-ui-box--bounds boxes body (cons top 33) 10)))
      (should (equal (place (list field) 71) '(34 59 950 57 14)))
      ;; Beside the room of the boxes it is in, whichever way that is said.
      (should (equal (place (list (romacs-ui-box :pad '(5 16 7 16)) field) 71) '(39 59 938 57 14)))
      (should (equal (place (list (romacs-ui-box :pad 4) field) 71) '(38 59 942 57 14)))
      ;; Parts of a column, as larger text has them, are whole pixels.
      (should (equal (place (list (romacs-ui-box :left 2.87 :inset-right 2.87)) 71) '(42 71 944 33 nil)))
      ;; All of it in view, or no place.
      (should (place (list field) 55))
      (should-not (place (list field) 54))
      (should (place (list field) 898))
      (should-not (place (list field) 899)))))

(ert-deftest romacs-ui-block-keeps-the-boxes-inside ()
  ;; Outermost first, and what is inside stays the same object.
  (let* ((code (romacs-ui-block "code\n" :face 'romacs-ui-surface))
         (inner (get-text-property 0 'romacs-block code))
         (card (romacs-ui-card (concat "words\n" code) :look 'info))
         (nested (get-text-property (length "words\n") 'romacs-block card)))
    (should (eq (car nested) (get-text-property 0 'romacs-block card)))
    (should (eq (cadr nested) inner))
    ;; The text given is not written to.
    (should (eq (get-text-property 0 'romacs-block code) inner))))

(ert-deftest romacs-ui-bubble-fits-its-words ()
  (let ((look (cdr (get-text-property 0 'romacs-block (romacs-ui-bubble "hello" :look 'accent)))))
    (should (eq (plist-get look :extent) 'fit))))

(ert-deftest romacs-ui-surface-faces-exist-for-every-look ()
  (dolist (look (append (list nil) romacs-ui-surface-tones romacs-ui-who-faces nil))
    (should (facep (romacs-ui-surface-face look)))))

(ert-deftest romacs-ui-cards-side-by-side-and-narrow-stack ()
  (let* ((cards (list (list "BOOK" "First Title" "p. 12")
                      (list "FILM" "Second Title" "0:42")
                      (list "COURSE" "Third Title" "Lecture 3")))
         (wide (romacs-ui-cards cards :width 120 :min-width 28 :max-columns 3))
         (narrow (romacs-ui-cards cards :width 44 :min-width 28 :max-columns 3))
         (wide-blk (get-text-property 0 'romacs-block wide)))
    ;; Wide: 3 cards share one row of 3 visual lines, each with distinct :left.
    (should (= 3 (length (split-string (string-trim-right wide "\n") "\n"))))
    (should (= 3 (length wide-blk)))
    (should (< (plist-get (cdar wide-blk) :left)
               (plist-get (cdr (nth 1 wide-blk)) :left)
               (plist-get (cdr (nth 2 wide-blk)) :left)))
    ;; Narrow: stacks 1 per row with a blank line separating rows for bleed.
    (should (string-match-p "\n\n" narrow))
    (should (eq 'romacs-block (car (get-text-property 0 'romacs-block narrow))))))

(ert-deftest romacs-ui-cards-enforces-four-box-limit-and-truncates ()
  (let* ((tagged (list (list (romacs-ui-tag "book" :look 'accent) "Very Long Title That Should Be Cut Before Neighbor")
                       (list (romacs-ui-tag "film" :look 'info) "Two")
                       (list (romacs-ui-tag "course" :look 'success) "Three")
                       (list (romacs-ui-tag "paper" :look 'warning) "Four")))
         ;; Even if caller asks for 4 columns, inner tag forces <= 3 per row (total <= 4).
         (out (romacs-ui-cards tagged :width 180 :min-width 20 :max-columns 4)))
    (should (string-match-p "\n\n" out))
    (let ((at 0) (len (length out)))
      (while (< at len)
        (let* ((blk (get-text-property at 'romacs-block out))
               (depth (cond ((null blk) 0) ((eq (car blk) 'romacs-block) 1) (t (length blk)))))
          (should (<= depth 4)))
        (setq at (next-single-property-change at 'romacs-block out len))))
    ;; Text that has all four already has no room for the card's own.
    (let ((full (seq-reduce (lambda (text id) (romacs-ui-block text :id id)) '(1 2 3 4) "deep")))
      (should-error (romacs-ui-cards (list (list full)) :width 60)))
    ;; Long line truncated cleanly in a narrow card.
    (let ((cut (romacs-ui-cards (list (list "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")) :width 24 :left 2)))
      (should (string-match-p "…" (substring-no-properties cut))))))

(ert-deftest romacs-ui-tag-quiet-card-and-cards-highlight ()
  (let* ((tag (romacs-ui-tag "botany" :look 'info))
         (soft (romacs-ui-tag "botany" :edge nil :bleed '(0 . -3)))
         (sblk (get-text-property 0 'romacs-block soft))
         (quiet (romacs-ui-card "body" :look 'accent :quiet t :inset 2))
         (qblk (get-text-property 0 'romacs-block quiet)))
    ;; A tag that asks for nothing stays inside its line.
    (should (equal (get-text-property 0 'romacs-block tag)
                   '(romacs-block :face romacs-ui-surface-info :edge t :radius 9 :extent inline :bleed (0 . -1))))
    (should (equal (plist-get (cdr sblk) :bleed) '(0 . -3)))
    (should-not (plist-get (cdr sblk) :edge))
    (should (eq (plist-get (cdr qblk) :face) 'romacs-ui-surface))
    (should (eq (plist-get (cdr qblk) :rail) 'romacs-ui-accent))
    (should (eql (plist-get (cdr qblk) :left) 2))
    (should (eql (plist-get (cdr qblk) :inset-right) 2)))
  (let* ((row (romacs-ui-cards (list (list "One") (list "Two")) :width 100))
         (base (get-text-property 0 'romacs-block row))
         (hi (romacs-ui-cards-highlight base 1)))
    (should (eq (plist-get (cdr (nth 0 hi)) :face) 'romacs-ui-surface))
    (should (eq (plist-get (cdr (nth 1 hi)) :face) 'romacs-ui-surface-selected))
    ;; Original block is never mutated.
    (should (eq (plist-get (cdr (nth 1 base)) :face) 'romacs-ui-surface))))

(provide 'romacs-ui-card-tests)
;;; romacs-ui-card-tests.el ends here
