;;; buffer-snapshot-tests.el --- Snapshot text integrity  -*- lexical-binding: t -*-

(require 'ert)

(ert-deftest buffer-snapshot-rejects-hook-edits-before-body ()
  (with-temp-buffer
    (text-mode)
    (insert "abc")
    (let* ((snapshot (buffer-snapshot))
           (ran nil)
           (text-mode-hook (list (lambda () (goto-char 1) (insert "!")))))
      (should-error (with-snapshot-buffer snapshot (setq ran t)))
      (should-not ran)
      (should (buffer-snapshot-current-p snapshot))
      (should (equal (with-snapshot-buffer snapshot :no-hooks t
                       (list major-mode (buffer-string)))
                     '(text-mode "abc"))))))

(ert-deftest buffer-snapshot-allows-hook-properties-but-rejects-body-edits ()
  (with-temp-buffer
    (text-mode)
    (insert "abc")
    (let ((snapshot (buffer-snapshot))
          (text-mode-hook (list (lambda () (put-text-property 1 2 'face 'bold)))))
      (should (eq (with-snapshot-buffer snapshot (get-text-property 1 'face)) 'bold))
      (should-error (with-snapshot-buffer snapshot
                      (let ((inhibit-read-only t)) (insert "!")))))))

;;; buffer-snapshot-tests.el ends here
