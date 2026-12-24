;;; newcomment-tests.el --- Tests for uncommenting  -*- lexical-binding: t; -*-

(require 'ert)
(require 'newcomment)
(require 'treesit)

(defvar newcomment-tests--parses 0)

(defun newcomment-tests--parsed (&rest _)
  (setq newcomment-tests--parses (1+ newcomment-tests--parses)))

(ert-deftest newcomment-uncomments-a-region-with-one-parse ()
  "The comments lay bare a triple quote, which must not hide later ones."
  (with-temp-buffer
    (insert "# x = \"\"\"\n# it's in\n")
    (dotimes (i 50) (insert (format "# y%d = 1  # kept\n" i)))
    (python-ts-mode)
    (should treesit-primary-parser)
    (treesit-buffer-root-node)
    (treesit-parser-add-notifier treesit-primary-parser
                                 'newcomment-tests--parsed)
    (setq newcomment-tests--parses 0)
    (uncomment-region (point-min) (point-max))
    (treesit-buffer-root-node)
    (should (= newcomment-tests--parses 1))
    (goto-char (point-min))
    (should (looking-at "x = \"\"\"\nit's in\ny0 = 1  # kept\n"))
    (should-not (re-search-forward "^#" nil t))))

(ert-deftest newcomment-uncomments-mixed-comments-in-order ()
  "Positions, markers, an overlay, a property and undo after many deletions.
The spaces before the tab go by the column the first comment left, so
the order of the edits shows in the text."
  (with-temp-buffer
    (c-mode)
    (insert "int k;\n/* a */  /*\tb */ y;\n/* c /\\* in *\\/ d */ x; // tail\n/* e */\n")
    (let* ((text (buffer-string))
           (at (lambda (string) (goto-char (point-min))
                 (search-forward string) (match-beginning 0)))
           (before (copy-marker (funcall at "in")))
           (after (copy-marker (funcall at "tail") t))
           (overlay (make-overlay (funcall at "d */") (funcall at " x;")))
           (last (funcall at "/* e")))
      (put-text-property (funcall at "tail") (point) 'mine t)
      (buffer-enable-undo)
      (setq buffer-undo-list nil)
      (uncomment-region (funcall at "/* a") last)
      (should (equal (buffer-substring-no-properties (point-min) (point-max))
                     "int k;\na\tb y;\nc /* in */ d x; tail\n/* e */\n"))
      (should (= before (funcall at "in")))
      (should (= after (funcall at "tail")))
      (should (get-text-property after 'mine))
      (should (equal (buffer-substring-no-properties (overlay-start overlay)
                                                     (overlay-end overlay))
                     "d"))
      (undo-boundary)
      (let ((last-command nil)) (undo))
      (should (equal (substring-no-properties text)
                     (buffer-substring-no-properties
                      (point-min) (point-max)))))))

(ert-deftest newcomment-uncomments-while-a-hook-edits ()
  "Positions found beforehand would be stale once a change hook moves text."
  (with-temp-buffer
    (emacs-lisp-mode)
    (insert ";; a\n;; b\n;; c\n")
    (let ((comment-combine-change-calls nil) (done nil))
      (add-hook 'after-change-functions
                (lambda (&rest _)
                  (unless done
                    (setq done t)
                    (save-restriction
                      (widen)
                      (save-excursion (goto-char (point-min))
                                      (search-forward ";; b")
                                      (insert "bbbb")))))
                nil t)
      (uncomment-region (point-min) (point-max))
      (should (equal (buffer-string) "a\nbbbbb\nc\n")))))

(ert-deftest newcomment-uncomments-while-the-first-change-edits ()
  "`combine-change-calls' holds back the other hooks, not this one."
  (with-temp-buffer
    (emacs-lisp-mode)
    (insert ";; a\n;; b\n")
    (set-buffer-modified-p nil)
    (add-hook 'first-change-hook
              (lambda ()
                (save-excursion
                  (save-restriction
                    (widen)
                    (goto-char (point-max))
                    (insert "XXXX"))))
              nil t)
    (uncomment-region (point-min) (point-max))
    (should (equal (buffer-string) "a\nb\nXXXX"))))

(provide 'newcomment-tests)
;;; newcomment-tests.el ends here
