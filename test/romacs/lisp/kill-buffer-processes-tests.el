;;; kill-buffer-processes-tests.el --- Process cleanup on kill-buffer -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Code:

(require 'ert)

(ert-deftest kill-buffer-processes-skips-process-list-for-temp-buffers ()
  "Killing unattached temp buffers avoids `process-list' and keeps bg processes."
  (let* ((bg (make-pipe-process :name "kbp-bg-keep" :noquery t))
         (calls 0)
         (orig (symbol-function 'process-list)))
    (unwind-protect
        (progn
          (fset 'process-list (lambda () (setq calls (1+ calls)) (funcall orig)))
          (dotimes (_ 5)
            (let ((tmp (generate-new-buffer " *kbp-tmp*")))
              (romacs--kill-buffer-processes tmp)
              (kill-buffer tmp)))
          (should (= calls 0))
          (should (memq bg (funcall orig))))
      (fset 'process-list orig)
      (when (memq bg (funcall orig))
        (delete-process bg)))))

(ert-deftest kill-buffer-kills-one-and-two-attached-processes ()
  "Killing a buffer removes one or two attached processes and leaves others."
  (let* ((bg (make-pipe-process :name "kbp-bg-stay" :noquery t))
         (b1 (generate-new-buffer " *kbp-one*"))
         (p1 (make-pipe-process :name "kbp-one-a" :buffer b1 :noquery t))
         (b2 (generate-new-buffer " *kbp-two*"))
         (p2a (make-pipe-process :name "kbp-two-a" :buffer b2 :noquery t))
         (p2b (make-pipe-process :name "kbp-two-b" :buffer b2 :noquery t)))
    (unwind-protect
        (progn
          (kill-buffer b1)
          (kill-buffer b2)
          (should-not (memq p1 (process-list)))
          (should-not (memq p2a (process-list)))
          (should-not (memq p2b (process-list)))
          (should (memq bg (process-list))))
      (dolist (proc (list p1 p2a p2b bg))
        (when (memq proc (process-list))
          (delete-process proc)))
      (dolist (buf (list b1 b2))
        (when (buffer-live-p buf)
          (kill-buffer buf))))))

(ert-deftest kill-buffer-processes-nil-kills-all-processes ()
  "Calling `romacs--kill-buffer-processes' with nil clears every process."
  (let ((p1 (make-pipe-process :name "kbp-all-1" :noquery t))
        (p2 (make-pipe-process :name "kbp-all-2" :noquery t)))
    (unwind-protect
        (progn
          (romacs--kill-buffer-processes nil)
          (should-not (memq p1 (process-list)))
          (should-not (memq p2 (process-list))))
      (dolist (proc (list p1 p2))
        (when (memq proc (process-list))
          (delete-process proc))))))

(provide 'kill-buffer-processes-tests)
;;; kill-buffer-processes-tests.el ends here
