;;; visual-line-bidi-tests.el --- Logical ends of visual rows  -*- lexical-binding: t -*-

(require 'ert)

(defun romacs-test-first-row-limit ()
  "Locate the first glyph increasing measured height, without moving point."
  (let ((height (cdr (window-text-pixel-size nil 1 2)))
        (lo 2)
        (hi (point-max)))
    (while (< lo hi)
      (let ((mid (/ (+ lo hi) 2)))
        (if (> (cdr (window-text-pixel-size nil 1 (1+ mid))) height)
            (setq hi mid)
          (setq lo (1+ mid)))))
    (should (< lo (point-max)))
    ;; Prefix measurement can omit a word's tail.  Locate the beginning
    ;; of the row containing this first overflowing character.
    (save-excursion
      (goto-char lo)
      (vertical-motion 0)
      (point))))

(defun romacs-test-visual-row-end (text continued &optional last-width)
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (insert text)
      (buffer-enable-undo)
      (visual-line-mode 1)
      (goto-char 2)
      (let* ((kill-ring nil)
             (kill-whole-line nil)
             (last-command nil)
             (end (if continued (romacs-test-first-row-limit) (line-end-position)))
             (caret (if continued (- end (or last-width 1)) end)))
        (should (> end (point)))
        (call-interactively (key-binding "\C-e"))
        (should (= (point) caret))
        (call-interactively (key-binding "\C-a"))
        (should (= (point) 1))
        (when continued
          (call-interactively (key-binding "\C-e"))
          (call-interactively (key-binding "\C-k"))
          (should (equal (car kill-ring) (substring text (1- caret) (1- end))))
          (undo-boundary)
          (undo 1)
          (should (equal (buffer-string) text)))
        (goto-char 2)
        (let ((expected (buffer-substring 2 end)))
          (call-interactively (key-binding "\C-k"))
          (should (equal (car kill-ring) expected))
          (should (equal (buffer-string)
                         (concat (substring text 0 1) (substring text (1- end))))))))))

(ert-deftest romacs-visual-row-rtl-short ()
  (dolist (text '("אבג" "سلام\nnext" "אבג 123 ABC\n" "abc"))
    (romacs-test-visual-row-end text nil)))

(ert-deftest romacs-visual-row-rtl-continued ()
  (dolist (word '("אבג " "سلام " "אבג 123 ABC " "abc "))
    (romacs-test-visual-row-end
     (apply #'concat (make-list (window-width) word)) t)))

(ert-deftest romacs-visual-row-rtl-marked-wrap ()
  (dolist (word '("אּ" "بَ"))
    (romacs-test-visual-row-end
     (apply #'concat (make-list (* 2 (window-width)) word)) t 2)))

;;; visual-line-bidi-tests.el ends here
