;;; elec-pair-near-tests.el --- Pairing asks the text near point -*- lexical-binding: t; -*-
;;; Commentary:
;; Whether a quote or an opener is paired depends on what follows point.  A
;; key must not propertize and parse all of that; what it learns of the text
;; nearby must be true, and leave nothing wrong behind.
;;; Code:
(require 'ert)
(require 'elec-pair)
(require 'perl-mode)

(defvar elec-pair-near-tests--calls nil
  "What the mode's propertizer was asked for: (END . NARROWED-P) each.")

(defun elec-pair-near-tests--type (char before after)
  "Type CHAR between BEFORE and AFTER in Perl mode, all before point parsed.
Return the characters inserted; the buffer stays current."
  (insert before)
  (save-excursion (insert after))
  (perl-mode)
  (electric-pair-local-mode 1)
  (add-function :before (local 'syntax-propertize-function)
                (lambda (_start end) (push (cons end (buffer-narrowed-p)) elec-pair-near-tests--calls)))
  (syntax-ppss)
  (setq elec-pair-near-tests--calls nil)
  (let ((start (point)) (size (buffer-size)) (last-command-event char))
    (self-insert-command 1)
    (buffer-substring-no-properties start (+ start (- (buffer-size) size)))))

(defun elec-pair-near-tests--syntax ()
  "The parse states and the properties of the buffer's text."
  (let (found (pos 1))
    (dolist (place (number-sequence 1 (point-max) 97))
      (let ((state (save-excursion (syntax-ppss place))))
        (push (list place (nth 0 state) (nth 1 state) (nth 3 state) (nth 4 state) (nth 8 state)) found)))
    (while (setq pos (next-single-property-change pos 'syntax-table))
      (push (cons pos (get-text-property pos 'syntax-table)) found))
    found))

(defconst elec-pair-near-tests--line "my $x = f('a', \"b\", { c => 1 });\n")

(defun elec-pair-near-tests--lines (count)
  "COUNT lines of balanced Perl."
  (apply #'concat (make-list count elec-pair-near-tests--line)))

(ert-deftest elec-pair-near-costs-what-is-near ()
  (dolist (char '(?\" ?\( ?{))
    (ert-info ((string char))
      (with-temp-buffer
        (let ((lines (elec-pair-near-tests--lines 2000)))
          (should (equal (elec-pair-near-tests--type char lines (concat "\n" lines))
                         (string char (or (matching-paren char) char))))
          (should (< (- (apply #'max (mapcar #'car elec-pair-near-tests--calls)) (point)) 10000)))))))

(ert-deftest elec-pair-near-answers ()
  (let ((lines (elec-pair-near-tests--lines 200)))
    (pcase-dolist (`(,char ,before ,after ,typed)
                   `((?\" "print \"abc" ,(concat ";\n" lines) "\"") ; Closes an open one.
                     ;; A string that reaches past the text looked at is none open.
                     (?\" "print " ,(concat ";\n$y = \"" (apply #'concat (make-list 100 "a string of lines, it is\n")) "\";\n" lines) "\"\"")
                     (?\( "f" ,(concat " 1);\n" lines) "(") ; Its closer is there.
                     (?\( "f" ,(concat ";\n" lines ");\n") "()"))) ; Far ones do not count.
      (ert-info ((format "%c after %S" char before))
        (with-temp-buffer
          (should (equal (elec-pair-near-tests--type char (concat lines before) after) typed)))))))

(ert-deftest elec-pair-near-leaves-the-buffer-s-syntax-true ()
  ;; What is known of the text to where the look ahead ended must hold for
  ;; the whole buffer: here a `q{' and a string reach over that end.
  (dolist (char '(?\" ?\())
    (dolist (over '("$z = q{%s};\n" "$z = \"%s\";\n" "=pod\n\n%s\n\n=cut\n"))
      (ert-info ((format "%c before %s" char over))
        (with-temp-buffer
          (elec-pair-near-tests--type
           char "f" (concat ";\n" (elec-pair-near-tests--lines 50)
                            (format over (mapconcat #'identity (make-list 100 "it's (a { b") "\n"))
                            (elec-pair-near-tests--lines 50)))
          (should elec-pair-near-tests--calls)
          (should-not (seq-some #'cdr elec-pair-near-tests--calls))
          (should-not (buffer-narrowed-p))
          (let ((text (buffer-string)))
            (should (equal (elec-pair-near-tests--syntax)
                           (with-temp-buffer
                             (insert text) (set-text-properties 1 (point-max) nil)
                             (perl-mode) (elec-pair-near-tests--syntax))))))))))

(provide 'elec-pair-near-tests)
;;; elec-pair-near-tests.el ends here
