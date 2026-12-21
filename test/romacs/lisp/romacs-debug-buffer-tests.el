;;; romacs-debug-buffer-tests.el --- Buffer attribution at signal time -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'romacs-debug-explain)

(ert-deftest romacs-debug-buffer-property-target ()
  (with-temp-buffer
    (insert "abcdef")
    (narrow-to-region 3 5)
    (let ((source (current-buffer)))
      (with-temp-buffer
        (dolist (call '((put-text-property 1 4 face bold)
                        (set-text-properties 1 4 (face bold))))
          (let* ((err '(args-out-of-range 1 4))
                 (args (append (cdr call) (list source)))
                 (cause (plist-get (romacs-debug-explain err (car call) args) :cause)))
            (should (string-search (buffer-name source) cause))
            (should (string-search "requested 1 to 4" cause))
            (should (string-search "3 to 5 (narrowed from 1 to 7)" cause))
            (let ((string-args (append (cdr call) '("abc"))))
              (should (equal "String property range 1 to 4 exceeds bounds 0 to 3."
                             (plist-get (romacs-debug-explain err (car call) string-args) :cause)))
              (should-not (romacs-debug-explain '(args-out-of-range 0 3) (car call) string-args)))
            (should-not (romacs-debug-explain err (car call) '(1 4)))
            (should-not (romacs-debug-explain '(args-out-of-range 3 4) (car call)
                                              (append '(3 4) (cddr args))))))))))

(ert-deftest romacs-debug-buffer-read-only-output ()
  (with-temp-buffer
    (setq buffer-read-only t)
    (let* ((target (current-buffer))
           (err (list 'buffer-read-only target)))
      (with-temp-buffer
        (let ((hint (romacs-debug-explain err 'princ (list "x" target))))
          (should (string-search (buffer-name target) (plist-get hint :cause)))
          (should-not (string-search (buffer-name) (plist-get hint :cause))))
        (let ((hint (romacs-debug-explain err 'put-text-property (list 2 4 'face 'bold target))))
          (should (string-search "requested 2 to 4" (plist-get hint :cause))))
        (dolist (stream (list target (with-current-buffer target (point-marker))))
          (let* ((hint (romacs-debug-explain '(text-read-only) 'princ (list "x" stream)))
                 (cause (plist-get hint :cause)))
            (should (string-search (buffer-name target) cause))
            (should-not (string-search "point" cause))))
        (should-not (romacs-debug-explain (list 'buffer-read-only (current-buffer))))))))

(ert-deftest romacs-debug-buffer-requested-edit ()
  (with-temp-buffer
    (insert "abcdef")
    (let ((target (current-buffer)))
      (dolist (call (list '(delete-region 2 4)
                          (list 'put-text-property 2 4 'face 'bold target)
                          (list 'add-text-properties 2 4 '(face bold) target)
                          (list 'remove-text-properties 2 4 '(face nil) target)
                          (list 'remove-list-of-text-properties 2 4 '(face) target)
                          (list 'set-text-properties 2 4 nil target)))
        (with-current-buffer (if (eq (car call) 'delete-region) target (get-buffer "*scratch*"))
          (let ((cause (plist-get (romacs-debug-explain '(text-read-only) (car call) (cdr call)) :cause)))
            (should (string-search (buffer-name target) cause))
            (should (string-search "requested 2 to 4" cause))
            (should-not (string-search "point" cause)))))
      (should-not (romacs-debug-explain '(text-read-only) 'set-text-properties '(2 4 nil "abcd"))))))

(ert-deftest romacs-debug-buffer-narrowed-source ()
  (with-temp-buffer
    (insert "abcdef")
    (narrow-to-region 3 5)
    (let ((source (current-buffer)))
      (with-temp-buffer
        (dolist (arg (list source (buffer-name source)))
          (let ((hint (romacs-debug-explain '(args-out-of-range 1 4)
                                            'insert-buffer-substring (list arg 1 4))))
            (should (string-search "3 to 5 (narrowed from 1 to 7)" (plist-get hint :cause)))))
        (should-not (romacs-debug-explain '(args-out-of-range 1 4) 'substring '("abc" 1 4)))))))

(ert-deftest romacs-debug-buffer-output-alias ()
  (let ((alias (make-symbol "show-out")) (err '(text-read-only)))
    (fset alias 'princ)
    (with-temp-buffer
      (let ((target (current-buffer)))
        (with-temp-buffer
          (let ((cause (plist-get (romacs-debug-explain err alias (list "hi" target)) :cause)))
            (should (string-search (buffer-name target) cause))
            (should-not (string-search (buffer-name) cause)))
          (should-not (romacs-debug-explain err 'unknown-writer))
          (should (string-search "point at 1" (plist-get (romacs-debug-explain err 'insert) :cause))))))))

(provide 'romacs-debug-buffer-tests)
;;; romacs-debug-buffer-tests.el ends here
