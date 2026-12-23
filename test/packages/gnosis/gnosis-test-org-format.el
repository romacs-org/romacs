;;; gnosis-test-org-format.el --- Org formatting and shuffling -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; `gnosis-org-format-string' formats in one hidden Org buffer, set up
;; once and quietly, and skips Org for plain text; `gnosis-shuffle' is a
;; vector Fisher-Yates with the order of the list version it replaced.

;;; Code:
(require 'ert)
(require 'cl-lib)
(require 'gnosis)

(defun gnosis-test-org-format--list-shuffle (seq)
  "The list Fisher-Yates `gnosis-shuffle' replaced, swapping through `nth'."
  (cl-loop with len = (length seq)
           for i from len downto 2
           do (let ((j (random i)))
                (cl-rotatef (nth (1- i) seq) (nth j seq)))
           finally return seq))

(ert-deftest gnosis-test-shuffle-keeps-order-and-cells ()
  "The same seed gives the order the list version gave, in SEQ's own cells."
  (let* ((items (number-sequence 1 200))
         (expected (progn (random "gnosis-shuffle")
                          (gnosis-test-org-format--list-shuffle (copy-sequence items))))
         (seq (copy-sequence items))
         (shuffled (progn (random "gnosis-shuffle") (gnosis-shuffle seq))))
    (should (eq shuffled seq))
    (should (equal shuffled expected))
    (should (equal (sort (copy-sequence shuffled) #'<) items))
    (should-not (gnosis-shuffle nil))
    (should (equal (gnosis-shuffle (list 'only)) '(only)))))

(provide 'gnosis-test-org-format)
;;; gnosis-test-org-format.el ends here
