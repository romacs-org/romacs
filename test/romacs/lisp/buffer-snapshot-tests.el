;;; buffer-snapshot-tests.el --- Snapshot text integrity  -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)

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

;; Sending a snapshot encoded its text twice, a pause at each stop in typing.
(ert-deftest buffer-snapshot-text-is-encoded-once ()
  (cl-flet ((bytes () (apply #'+ (mapcar (lambda (region) (nth 3 region)) (romacs--frozen-regions)))))
    (with-temp-buffer
      (insert (make-string 100000 ?λ))
      (garbage-collect)
      (let* ((before (bytes)) (snapshot (buffer-snapshot)) (job (freeze (list 'job snapshot))))
        (should (< 0 (- (bytes) before) 300000))
        ;; Both used here: a collection before the count frees neither.
        (should (equal (snapshot-string (nth 1 job)) (snapshot-string snapshot)))))))

(ert-deftest buffer-snapshot-worker-reads-the-text-of-the-call ()
  (let ((isolate-boot 'source) (isolate-zygotes nil) (value (list 'old)))
    (unwind-protect
        (with-temp-buffer
          (insert "hidden\nΚαλημέρα " (string-to-multibyte (unibyte-string 255 128)) "\nhidden")
          (put-text-property 8 12 'tag value)
          (goto-char 8)
          (narrow-to-region 8 (pos-eol))
          (let* ((text (buffer-string)) (plain (buffer-snapshot)) (rich (buffer-snapshot nil :properties t)))
            (setcar value 'new)
            (goto-char 9) (insert "before")
            (let ((job (isolate-spawn
                        '(lambda (a b)
                           (let ((plain (snapshot-string a)) (rich (snapshot-string b)))
                             (list plain rich (text-properties-at 0 plain)
                                   (get-text-property 0 'tag rich) (snapshot-begin a))))
                        plain rich)))
              (widen) (erase-buffer) (insert "after")
              (should (equal (isolate-await job 60)
                             (list (substring-no-properties text) text nil '(old) 8))))))
      (isolate-kill-all))))

;;; buffer-snapshot-tests.el ends here
