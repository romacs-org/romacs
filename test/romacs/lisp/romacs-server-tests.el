;;; romacs-server-tests.el --- File clients waiting for a window -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
(require 'ert)
(require 'romacs-server)

(ert-deftest romacs-server-window-failure-is-scoped-to-its-show ()
  (with-temp-buffer
    (let ((id 1) (buffers (list (current-buffer))) replies)
      (cl-letf (((symbol-function 'romacs--native-window) (lambda (action) (should (eq action 'opening)) id))
                ((symbol-function 'romacs-mcp-reply)
                 (lambda (handle _result &optional error) (push (list handle error) replies))))
        (insert "keep this edit")
        (romacs-server--wait 'old 'peer buffers)
        (romacs-server--wait 'first 'peer buffers (romacs-server--opening))
        (romacs-server--wait 'gone 'other buffers (romacs-server--opening))
        (romacs-server--peer-closed 'other)
        (setq id 2)
        (romacs-server--wait 'retry 'peer buffers (romacs-server--opening))
        (romacs-server--window-result 1 "cancelled")
        (romacs-server--window-result 1 "late")
        (should (equal replies '((first "cancelled"))))
        (should (equal (buffer-string) "keep this edit"))
        (should (= (hash-table-count (romacs-server-native-waiting-p)) 2))
        (romacs-server--release (current-buffer))
        (should (equal replies '((old nil) (first "cancelled"))))
        (romacs-server--window-result 2 nil)
        (should (equal (car replies) '(retry nil)))
        (should-not (gethash 'peer romacs-server--peers))
        (should-not (romacs-server-native-waiting-p))
        (should-not (gethash (current-buffer) romacs-server--nodes))))))

(ert-deftest romacs-server-window-failure-releases-all-affected-buffers ()
  (with-temp-buffer
    (let ((first (current-buffer)) replies)
      (with-temp-buffer
        (cl-letf (((symbol-function 'romacs--native-window) (lambda (_) 3))
                  ((symbol-function 'romacs-mcp-reply)
                   (lambda (handle _result &optional error) (push (list handle error) replies))))
          (romacs-server--wait 'both 'peer (list first (current-buffer)) (romacs-server--opening))
          (romacs-server--window-result 3 "no surface")
          (should (equal replies '((both "no surface"))))
          (should-not (gethash 3 romacs-server--openings))
          (should-not (gethash 'peer romacs-server--peers))
          (dolist (buffer (list first (current-buffer)))
            (should-not (romacs-server-native-waiting-p buffer))
            (should-not (gethash buffer romacs-server--nodes))
            (should-not (memq #'romacs-server--kill-buffer (buffer-local-value 'kill-buffer-hook buffer)))))))))

;;; romacs-server-tests.el ends here
