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

(defun romacs-test-wrap-click ()
  "Click the trailing quarter of the space ending the first row."
  (goto-char 3)
  (romacs--mouse-caret
   (list (selected-window) 3 '(0 . 0) 0 nil 3 '(2 . 0) nil '(3 . 0) '(4 . 1)))
  (should (= (point) 4)))

(ert-deftest romacs-visual-row-trailing-click ()
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (insert "aא " (make-string (* 3 (window-width)) ?ב))
      (goto-char 1)
      (visual-line-mode 1)
      (set-window-start nil 1)
      (should (= (vertical-motion 1) 1))
      (should (= (point) 4))
      (romacs-test-wrap-click)
      (call-interactively (key-binding "\C-a"))
      (should (= (point) 1))
      (romacs-test-wrap-click)
      (should (= (vertical-motion 1) 1))
      (should (= (point) 4))
      (vertical-motion 0)
      (should (= (point) 4))
      (romacs-test-wrap-click)
      (let ((noninteractive nil)
            (last-command nil)
            (temporary-goal-column nil))
        (call-interactively (key-binding "\C-n")))
      (vertical-motion 0)
      (should (= (point) 4)))))

(ert-deftest romacs-visual-row-direct-kill-at-trailing-click ()
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (let ((text (concat "aא " (make-string (* 3 (window-width)) ?ב)))
            (kill-ring '("saved"))
            (kill-whole-line nil)
            (last-command nil))
        (insert text)
        (visual-line-mode 1)
        (set-window-start nil 1)
        (romacs-test-wrap-click)
        (call-interactively (key-binding "\C-k"))
        (should (equal (buffer-string) text))
        (should (equal kill-ring '("saved")))
        (should (= (point) 4))
        (vertical-motion 0)
        (should (= (point) 4))))))

(ert-deftest romacs-visual-row-direct-kill-at-newline ()
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (insert "א\nب")
      (visual-line-mode 1)
      (goto-char 2)
      (let ((kill-ring nil)
            (kill-whole-line nil)
            (last-command nil))
        (call-interactively (key-binding "\C-k"))
        (should (equal (buffer-string) "אب"))
        (should (equal (car kill-ring) "\n"))))))

(defun romacs-test-wrap-kill (head sep tail caret)
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (when (= sep #x200b) (setq-local glyphless-char-display nil))
      (let ((text (concat head (string sep) (make-string (* 3 (window-width)) tail)))
            (kill-ring nil)
            (kill-whole-line nil)
            (last-command nil))
        (insert text)
        (buffer-enable-undo)
        (visual-line-mode 1)
        (set-window-start nil 1)
        (goto-char 1)
        (vertical-motion 1)
        (should (= (point) 4))
        (goto-char 1)
        (when (= sep ?\s) (romacs-test-wrap-click))
        (call-interactively (key-binding "\C-e"))
        (should (= (point) caret))
        (call-interactively (key-binding "\C-k"))
        (should (equal (car kill-ring) (substring text (1- caret) 3)))
        (should (equal (buffer-string)
                       (concat (substring text 0 (1- caret)) (substring text 3))))
        (undo-boundary)
        (undo 1)
        (should (equal (buffer-string) text))))))

(ert-deftest romacs-visual-row-kill-after-trailing-click ()
  (romacs-test-wrap-kill "aא" ?\s ?ב 3))

(ert-deftest romacs-visual-row-kill-after-zero-width-break ()
  (romacs-test-wrap-kill "aא" #x200b ?ב 2))

(ert-deftest romacs-visual-row-ltr-zero-width-break ()
  (romacs-test-wrap-kill "aa" #x200b ?b 2))

(ert-deftest romacs-visual-row-trailing-directional-mark ()
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (insert "a" (make-string (* 3 (window-width)) ?ב))
      (visual-line-mode 1)
      (goto-char 1)
      (set-window-start nil 1)
      (vertical-motion 1)
      (let ((limit (point)))
        (insert #x200f)
        (goto-char 1)
        (vertical-motion 1)
        (should (= (point) (1+ limit)))
        (goto-char 1)
        (call-interactively (key-binding "\C-e"))
        (should (= (point) (1- limit)))))))

(ert-deftest romacs-visual-row-hidden-tail ()
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (insert "aא" (propertize "hidden" 'invisible t))
      (setq-local buffer-invisibility-spec t)
      (visual-line-mode 1)
      (goto-char 1)
      (call-interactively (key-binding "\C-e"))
      (should (= (point) (point-max))))))

;;; visual-line-bidi-tests.el ends here
