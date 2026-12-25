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

(defun elec-pair-near-tests--reach (char before after typed)
  "How far past point typing CHAR between BEFORE and AFTER looks.
TYPED is what it should insert."
  (let* ((ends nil) (note (lambda (_start end &rest _) (push end ends))))
    (with-temp-buffer
      (advice-add 'parse-partial-sexp :before note)
      (unwind-protect
          (should (equal (elec-pair-near-tests--type char before after) typed))
        (advice-remove 'parse-partial-sexp note))
      (- (apply #'max (append (mapcar #'car elec-pair-near-tests--calls)
                              (seq-filter #'numberp ends)))
         (point)))))

(ert-deftest elec-pair-near-costs-what-is-near ()
  (let ((lines (elec-pair-near-tests--lines 2000)))
    (dolist (char '(?\" ?\( ?{))
      (ert-info ((string char))
        (should (< (elec-pair-near-tests--reach
                    char lines (concat "\n" lines) (string char (or (matching-paren char) char)))
                   10000))))
    ;; No quote ahead ends the string left open, so whether one is stays
    ;; unknown, and the quote is paired.
    (ert-info ("open string")
      (should (< (elec-pair-near-tests--reach
                  ?\" (concat lines "print \"abc") (concat ";\n" (string-replace "\"" "" lines)) "\"\"")
                 10000)))))

(ert-deftest elec-pair-near-answers ()
  (let ((lines (elec-pair-near-tests--lines 200)))
    (pcase-dolist (`(,char ,before ,after ,typed)
                   `((?\" "print \"abc" ,(concat ";\n" lines) "\"") ; Closes an open one.
                     ;; A string that reaches past the text looked at is none open.
                     (?\" "print " ,(concat ";\n$y = \"" (apply #'concat (make-list 100 "a string of lines, it is\n")) "\";\n" lines) "\"\"")
                     ;; Two strings over the ends of lines, 2,000 characters apart.
                     (?\" "$x = " ,(let ((far (elec-pair-near-tests--lines 58)))
                                     (concat ";\n" far "$y = \"a\nb\n\nc\nd\ne\nf\ng\nh\ni\nj\nk\n" (make-string 60 ?l) "\n\";\n"
                                             far "$z = \"" (apply #'concat (make-list 20 "a\nb\nc\nd\n")) "\";\n" lines))
                          "\"\"")
                     ;; One too long to follow, before point and round it.
                     (?\" "$x = " ,(concat ";\n$y = \"" (apply #'concat (make-list 900 "aaaaaaaaa\n")) "\";\n") "\"\"")
                     (?\" "$y = \"a" ,(concat (apply #'concat (make-list 900 "aaaaaaaaa\n")) "\";\n") "\"\"")
                     ;; One long line of strings.
                     (?\" "$x = " ,(concat "; " (apply #'concat (make-list 2000 "\"aaaaaaa\", ")) "\n") "\"\"")
                     (?\( "f" ,(concat " 1);\n" lines) "(") ; Its closer is there.
                     (?\( "f" ,(concat ";\n" lines ");\n") "()"))) ; Far ones do not count.
      (ert-info ((format "%c after %S" char before))
        (with-temp-buffer
          (should (equal (elec-pair-near-tests--type char (concat lines before) after) typed)))))))

(ert-deftest elec-pair-near-leaves-the-buffer-s-syntax-true ()
  ;; What the questions leave known of the text up to where they looked must
  ;; hold for the whole buffer: here a `q{' and a string reach over that
  ;; place.  No edit follows them, which would drop it all.
  (dolist (over '("$z = q{%s};\n" "$z = \"%s\";\n" "=pod\n\n%s\n\n=cut\n"))
    (dolist (ask (list (lambda () (electric-pair--unbalanced-strings-p ?\"))
                       (lambda () (electric-pair--balance-info 1 nil))))
      (ert-info ((format "%s" over))
        (with-temp-buffer
          (elec-pair-near-tests--type
           ?x "f" (concat ";\n" (elec-pair-near-tests--lines 50)
                          (format over (mapconcat #'identity (make-list 100 "it's (a { b") "\n"))
                          (elec-pair-near-tests--lines 50)))
          (save-excursion (funcall ask))
          (should elec-pair-near-tests--calls)
          (should-not (seq-some #'cdr elec-pair-near-tests--calls))
          (should-not (buffer-narrowed-p))
          (let ((text (buffer-string)) (found (elec-pair-near-tests--syntax)))
            (should (equal found (with-temp-buffer
                                   (insert text) (set-text-properties 1 (point-max) nil)
                                   (perl-mode) (elec-pair-near-tests--syntax))))))))))

(provide 'elec-pair-near-tests)
;;; elec-pair-near-tests.el ends here
