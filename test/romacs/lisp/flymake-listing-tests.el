;;; flymake-listing-tests.el --- The lists of diagnostics  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'flymake)

(defun flymake-listing-tests--find (source places)
  "Report in SOURCE a diagnostic for each of PLACES, (LINE . MESSAGE)."
  (with-current-buffer source
    (romacs-problems-show)
    (let ((diags (mapcar (lambda (place)
                           (pcase-let ((`(,beg . ,end) (flymake-diag-region source (car place))))
                             (flymake-make-diagnostic source beg end (if (cl-evenp (car place)) :warning :error)
                                                      (cdr place))))
                         places)))
      (flymake--settle-looks diags)
      (romacs-problems-publish 'tests diags))))

(defun flymake-listing-tests--row () (buffer-substring-no-properties (pos-bol) (pos-eol)))

(defmacro flymake-listing-tests--with (&rest body)
  "Run BODY in the listing of a source with diagnostics on lines 2 to 6.
Those on 3 and 5 say the same."
  `(save-window-excursion
     (let ((source (generate-new-buffer "source")) (listing nil))
       (unwind-protect
           (progn
             (with-current-buffer source
               (insert (mapconcat (lambda (n) (format "line %d" n)) (number-sequence 1 9) "\n"))
               (setq flymake-mode t)
               (flymake-listing-tests--find
                source '((2 . "two") (3 . "same") (4 . "four") (5 . "same") (6 . "six")))
               (switch-to-buffer source)
               (flymake-show-buffer-diagnostics)
               (setq listing (get-buffer (flymake--diagnostics-buffer-name))))
             (select-window (get-buffer-window listing))
             ,@body)
         (when listing (kill-buffer listing))
         (with-current-buffer source (setq flymake-mode nil))
         (kill-buffer source)))))

(ert-deftest flymake-listing-stays-on-its-diagnostic ()
  "Lines and diagnostics that come above leave point on its row, one of
two that say the same too."
  (flymake-listing-tests--with
   (tabulated-list-sort 0)
   (dolist (row '((3 "4" "four") (4 "5" "same")))
     (goto-char (point-min))
     (forward-line (1- (car row)))
     (should (string-match-p (format "\\` *%s .*%s" (nth 1 row) (nth 2 row)) (flymake-listing-tests--row)))
     (with-current-buffer source (save-excursion (goto-char (point-min)) (insert "above\n")))
     (revert-buffer)
     (should (string-match-p (format "\\` *%d .*%s" (1+ (string-to-number (nth 1 row))) (nth 2 row))
                             (flymake-listing-tests--row)))
     (with-current-buffer source (save-excursion (goto-char (point-min)) (delete-line)))
     (revert-buffer))
   ;; Found anew, with one more above.
   (goto-char (point-min))
   (search-forward "six")
   (flymake-listing-tests--find
    source '((1 . "one") (2 . "two") (3 . "same") (4 . "four") (5 . "same") (6 . "six")))
   (revert-buffer)
   (should (string-match-p "six" (flymake-listing-tests--row)))
   (should (= (line-number-at-pos) 6))))

(ert-deftest flymake-listing-stays-put-while-its-source-is-edited ()
  "An update leaves a listing's windows on their diagnostics, where they
were in the window; one that is gone leaves its line."
  (flymake-listing-tests--with
   (let ((window (selected-window)))
     (cl-flet ((row () (with-current-buffer listing
                         (save-excursion (goto-char (window-point window)) (flymake-listing-tests--row))))
               (top () (with-current-buffer listing (line-number-at-pos (window-start window)))))
       (goto-char (point-min))
       (search-forward "four")
       (set-window-point window (point))
       (set-window-start window (save-excursion (goto-char (point-min)) (pos-bol 2)))
       (select-window (get-buffer-window source))
       (with-current-buffer listing (goto-char (point-min)))
       (save-excursion (goto-char (point-min)) (insert "above\n"))
       (flymake--update-diagnostics-listings source)
       (should (string-match-p "four" (row)))
       (should (= (top) 2))
       (flymake-listing-tests--find source '((2 . "two") (3 . "same") (6 . "six")))
       (flymake--update-diagnostics-listings source)
       (should (string-match-p "six" (row)))))))

(ert-deftest flymake-listing-sorts-and-visits ()
  "Sorting goes by line and by severity, and rows lead to their lines."
  (flymake-listing-tests--with
   (cl-flet ((lines () (mapcar #'string-to-number (split-string (buffer-string) "\n" t)))
             (at () (with-current-buffer source (line-number-at-pos (window-point (get-buffer-window source))))))
     (tabulated-list--sort-by-column-name "Line")
     (should (equal (lines) '(2 3 4 5 6)))
     (tabulated-list--sort-by-column-name "Line")
     (should (equal (lines) '(6 5 4 3 2)))
     (tabulated-list--sort-by-column-name "Type")
     (should (equal (mapcar #'cl-evenp (lines)) '(t t t nil nil)))
     (tabulated-list--sort-by-column-name "Line")
     (with-current-buffer source (save-excursion (goto-char (point-min)) (insert "above\n")))
     (revert-buffer)
     (goto-char (point-min))
     (next-error 1 t)
     (let ((first (at)))
       (should (= first (with-current-buffer listing (car (lines)))))
       (next-error 1)
       (should (= (at) (with-current-buffer listing (nth 1 (lines)))))))))

(ert-deftest flymake-listing-takes-one-whose-place-is-gone ()
  "A diagnostic whose mark is gone lists with the others, leading nowhere."
  (flymake-listing-tests--with
   (let* ((diags (with-current-buffer source (flymake-diagnostics)))
          (gone (seq-find (lambda (diag) (equal (flymake-diagnostic-message diag) "four")) diags)))
     (delete-overlay (flymake--diag-overlay gone))
     (setf (flymake--diag-beg gone) nil)
     (cl-letf (((symbol-function 'flymake--diag-orig-beg) #'ignore))
       (flymake--tabulated-setup-1 diags nil))
     (dolist (key '(nil ("Line") ("Type")))
       (setq tabulated-list-sort-key key)
       (tabulated-list-print)
       (should (= (count-lines (point-min) (point-max)) 5)))
     (goto-char (point-min))
     (search-forward "four")
     (should-error (flymake-show-diagnostic (point)) :type 'user-error))))

(provide 'flymake-listing-tests)
;;; flymake-listing-tests.el ends here
