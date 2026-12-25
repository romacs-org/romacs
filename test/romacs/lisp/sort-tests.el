;;; sort-tests.el --- Tests for reversing lines  -*- lexical-binding: t; -*-

(require 'ert)
(require 'sort)

(ert-deftest sort-reverse-region-edits-twice ()
  "One deletion and one insertion: each edit walks what a tree still holds.
Only whole lines move, with their properties, and the last needs no newline."
  (with-temp-buffer
    (insert "head\none\n" (propertize "two" 'mine t) "\n\nfour")
    (let* ((changes 0)
           (after-change-functions
            (list (lambda (&rest _) (setq changes (1+ changes))))))
      (reverse-region 3 (point-max))
      (should (= changes 2)))
    (should (equal (buffer-substring-no-properties (point-min) (point-max))
                   "head\nfour\n\ntwo\none"))
    (goto-char (point-min))
    (search-forward "two")
    (should (get-text-property (match-beginning 0) 'mine))
    ;; The end inside the last line leaves that line out.
    (reverse-region (point-min) (1- (point-max)))
    (should (equal (buffer-substring-no-properties (point-min) (point-max))
                   "two\n\nfour\nhead\none"))
    (should-error (reverse-region 2 3) :type 'user-error)))

(provide 'sort-tests)
;;; sort-tests.el ends here
