;;; descr-text-tests.el --- Non-symbol keys in descr-text -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'descr-text)

(ert-deftest descr-text-property-list-formats-nonsymbol-keys ()
  "Test `describe-property-list' with symbol and non-symbol keys."
  (with-temp-buffer
    (describe-property-list '(42 num-val "str-key" str-val (a b) list-val face bold))
    (let ((text (buffer-string)))
      (should (string-match-p "  42 +num-val" text))
      (should (string-match-p "  \"str-key\" +str-val" text))
      (should (string-match-p "  (a b) +list-val" text))
      (should (string-match-p "  face +bold" text)))
    (goto-char (point-min))
    (search-forward "\"str-key\"")
    (should (eq (get-text-property (match-beginning 0) 'face) 'help-argument-name))
    (should-not (get-text-property (1- (match-beginning 0)) 'face))
    (goto-char (point-min))
    (search-forward "bold")
    (should (button-at (match-beginning 0)))))

(ert-deftest descr-text-properties-shows-nonsymbol-overlay-properties ()
  "Test `describe-text-properties' with non-symbol overlay keys."
  (with-temp-buffer
    (insert "ab")
    (let ((ov (make-overlay 1 2))
          (out (generate-new-buffer " *descr-text-out*")))
      (unwind-protect
          (progn
            (overlay-put ov "ov-key" 'ov-val)
            (overlay-put ov 99 'num-val)
            (overlay-put ov '(a b) 'list-val)
            (describe-text-properties 1 out)
            (let ((text (with-current-buffer out (buffer-string))))
              (should (string-match-p "There is an overlay here:" text))
              (should (string-match-p "  \"ov-key\" +ov-val" text))
              (should (string-match-p "  99 +num-val" text))
              (should (string-match-p "  (a b) +list-val" text))))
        (kill-buffer out)))))

(ert-deftest descr-text-describe-char-handles-nonsymbol-overlay-properties ()
  "Test `what-cursor-position' with detail (`describe-char') on non-symbol overlay keys."
  (let ((help-buf (get-buffer "*Help*")))
    (unwind-protect
        (with-temp-buffer
          (insert "ab")
          (let ((ov (make-overlay 1 2)))
            (overlay-put ov "ov-key" 'ov-val)
            (overlay-put ov 99 'num-val)
            (overlay-put ov '(a b) 'list-val))
          (goto-char 1)
          (what-cursor-position t)
          (let ((text (with-current-buffer "*Help*" (buffer-string))))
            (should (string-match-p "  \"ov-key\" +ov-val" text))
            (should (string-match-p "  99 +num-val" text))
            (should (string-match-p "  (a b) +list-val" text))))
      (unless help-buf
        (when-let* ((buf (get-buffer "*Help*")))
          (kill-buffer buf))))))

(provide 'descr-text-tests)
;;; descr-text-tests.el ends here
