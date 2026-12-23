;;; romacs-ui-card-tests.el --- Cards and bubbles -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
(require 'ert)
(require 'romacs-ui-card)

(defun romacs-ui-card-tests--blocks (text)
  "The distinct boxes in TEXT, in order."
  (let ((at 0) (blocks nil))
    (while (< at (length text))
      (let ((block (get-text-property at 'romacs-block text)))
        (when (and block (not (memq block blocks))) (push block blocks)))
      (setq at (next-single-property-change at 'romacs-block text (length text))))
    (nreverse blocks)))

(ert-deftest romacs-ui-card-is-one-box-of-plain-words ()
  (let ((card (romacs-ui-card "one\ntwo\nthree\n" :look 'success :head (romacs-ui-card-head "Build" :look 'success)
                              :footer "RET opens")))
    (should (equal (substring-no-properties card) "Build\none\ntwo\nthree\nRET opens\n"))
    ;; One record from its first character to its last, whatever its lines.
    (should (= 1 (length (romacs-ui-card-tests--blocks card))))
    (should (= (length card) (next-single-property-change 0 'romacs-block card (length card))))
    (should (equal (get-text-property 0 'wrap-prefix card) (get-text-property 0 'line-prefix card)))
    (let ((look (cdr (get-text-property 0 'romacs-block card))))
      (should (eq (plist-get look :face) 'romacs-ui-surface-success))
      (should (eq (plist-get look :rail) 'romacs-ui-success)))))

(ert-deftest romacs-ui-card-outline-has-no-rail ()
  (let ((look (cdr (get-text-property 0 'romacs-block (romacs-ui-card "sent" :outline t :look 'accent)))))
    (should (plist-get look :edge))
    (should-not (plist-get look :rail))))

(ert-deftest romacs-ui-block-keeps-the-boxes-inside ()
  ;; Outermost first, and what is inside stays the same object.
  (let* ((code (romacs-ui-block "code\n" :face 'romacs-ui-surface))
         (inner (get-text-property 0 'romacs-block code))
         (card (romacs-ui-card (concat "words\n" code) :look 'info))
         (nested (get-text-property (length "words\n") 'romacs-block card)))
    (should (eq (car nested) (get-text-property 0 'romacs-block card)))
    (should (eq (cadr nested) inner))
    ;; The text given is not written to.
    (should (eq (get-text-property 0 'romacs-block code) inner))))

(ert-deftest romacs-ui-bubble-fits-its-words ()
  (let ((look (cdr (get-text-property 0 'romacs-block (romacs-ui-bubble "hello" :look 'accent)))))
    (should (eq (plist-get look :extent) 'fit))))

(ert-deftest romacs-ui-surface-faces-exist-for-every-look ()
  (dolist (look (append (list nil) romacs-ui-surface-tones romacs-ui-who-faces nil))
    (should (facep (romacs-ui-surface-face look)))))

(provide 'romacs-ui-card-tests)
;;; romacs-ui-card-tests.el ends here
