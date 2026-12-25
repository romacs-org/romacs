;;; romacs-inspect-tests.el --- Inspect flushed stalls  -*- lexical-binding: t; -*-
(require 'ert)
(require 'cl-lib)
(require 'romacs-usage-log)
(require 'romacs-inspect)

(ert-deftest romacs-inspect-bounded-history ()
  (let* ((row "{\"during\":\"session\",\"kind\":\"stall\",\"ms\":1000,\"met_ms\":17,\"t\":3}\n")
         (tail (concat row "{\"kind\":\"stall\",\"during\":\"session\",\"ms\":8}\n"
                       "{\"kind\":\"stall\",\"during\":\"startup\",\"ms\":9,\"t\":3,\"met_ms\":17}\n"
                       "{\"kind\":\"stall\""))
         (file (make-temp-file "inspect" nil nil (concat row tail))))
    (unwind-protect
        (dolist (extra '(0 8))
          (let* ((romacs-inspect--bytes (+ extra (string-bytes tail)))
                 (history (romacs-inspect--history file)))
            (should (= (length history) 1))
            (should (= (plist-get (car history) :met_ms) 17))))
      (delete-file file))))

(ert-deftest romacs-inspect-input-delay-and-frame ()
  (with-temp-buffer
    (romacs-inspect--recent
     '((:met_ms 7 :ms 7000 :t 61 :span 1 :sample_missing "no-safe-point")
       (:met_ms 9 :ms 1000 :t 62 :span 2 :samples [["romacs-inspect"] []])))
    (goto-char (point-min))
    (should (search-forward "Span 2" nil t))
    (should (search-forward "romacs-inspect" nil t))
    (let (target)
      (cl-letf (((symbol-function 'find-function) (lambda (fn) (setq target fn))))
        (button-activate (button-at (1- (point)))))
      (should (eq target 'romacs-inspect)))
    (should (search-forward "Span 1" nil t))
    (should (search-forward "no-safe-point" nil t))))

(ert-deftest romacs-inspect-a-long-stack-says-what-it-leaves-out ()
  (with-temp-buffer
    (let ((names (mapcar (lambda (n) (format "zz-frame-%d" n)) (number-sequence 1 12))))
      (romacs-inspect--frames names)
      (should (string-suffix-p "zz-frame-10 +2 more\n" (buffer-string)))
      (set-buffer-modified-p nil)
      (button-activate (button-at (- (point-max) 2)))
      (should-not (buffer-modified-p))
      (should (equal (buffer-string) (concat (string-join names " ← ") "\n")))
      ;; A report that has fewer than there are cannot show them.
      (erase-buffer)
      (romacs-inspect--frames names 300)
      (should (string-suffix-p "zz-frame-10 +290 more\n" (buffer-string)))
      (should-not (button-at (- (point-max) 2))))))

(ert-deftest romacs-inspect-command-and-refresh ()
  (let ((romacs-usage-log-file nil))
    (save-window-excursion
      (unwind-protect
          (progn
            (romacs-inspect)
            (should (derived-mode-p 'romacs-inspect-mode))
            (should buffer-read-only)
            (should (search-forward "Session logging is off." nil t))
            (cl-letf (((symbol-function 'romacs-turn-waits)
                       (lambda () (list (cons 42 (current-buffer)) '(13 . poll)))))
              (revert-buffer nil t))
            (should (search-forward "#42  *Romacs Inspect*" nil t))
            (should (search-forward "#13  poll" nil t)))
        (when (get-buffer "*Romacs Inspect*") (kill-buffer "*Romacs Inspect*"))))))

(ert-deftest romacs-inspect-a-card-leaves-the-text-after-it-alone ()
  (with-temp-buffer
    (insert "after\n")
    (goto-char (point-min))
    (romacs-inspect--insert-card "Head" "body\n")
    (goto-char (point-min))
    (should (get-text-property (search-forward "body") 'wrap-prefix))
    (should-not (get-text-property (- (search-forward "after") 2) 'wrap-prefix))))

(ert-deftest romacs-inspect-refresh-puts-every-window-on-the-title ()
  "Also a window that is not selected, whose point an erased buffer resets."
  (let ((romacs-usage-log-file nil))
    (save-window-excursion
      (unwind-protect
          (progn
            (romacs-inspect)
            (delete-other-windows)
            (let* ((buffer (get-buffer "*Romacs Inspect*")) (other (split-window)))
              (set-window-buffer other buffer)
              (set-window-buffer (selected-window) (get-buffer-create "*scratch*"))
              (with-current-buffer buffer
                (revert-buffer nil t)
                (should (= (window-point other) (pos-bol 1) (progn (goto-char (point-min)) (pos-bol 2)))))))
        (when (get-buffer "*Romacs Inspect*") (kill-buffer "*Romacs Inspect*"))))))

(provide 'romacs-inspect-tests)
;;; romacs-inspect-tests.el ends here
