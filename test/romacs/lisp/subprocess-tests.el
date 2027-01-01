;;; subprocess-tests.el --- Process setup and synchronous I/O -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Code:

(require 'ert)

(defvar subprocess-tests--lookups nil)

(defun subprocess-tests--coding (arguments)
  (push arguments subprocess-tests--lookups)
  '(utf-8-unix . utf-8-unix))

(ert-deftest subprocess-nil-coding-pair-in-a-child-and-a-pipe ()
  (let* ((subprocess-tests--lookups nil)
         (process-coding-system-alist '(("cat" . subprocess-tests--coding)))
         (coding-system-for-read 'binary)
         (coding-system-for-write 'binary)
         (child (make-process :name "child" :command '("cat") :connection-type 'pipe
                              :coding '(nil . nil) :noquery t))
         (pipe (make-pipe-process :name "pipe" :buffer nil :coding '(nil . nil) :noquery t)))
    (unwind-protect
        (progn
          (should (equal subprocess-tests--lookups '((start-process "child" nil "cat"))))
          (should (equal (process-coding-system child) '(utf-8-unix . utf-8-unix)))
          (should (equal (process-coding-system pipe) '(nil . nil)))
          (should-not (process-buffer pipe)))
      (delete-process child)
      (delete-process pipe))))

;; Each row: CODING, the pair for a child and for a stream whose buffer is
;; multibyte and whose sender is not, and how often each looked one up.
(ert-deftest subprocess-coding-is-chosen-from-values ()
  (let ((default-process-coding-system '(utf-8 . utf-8)))
    (pcase-dolist (`(,coding ,read ,write ,child ,stream ,lookups)
                   '((nil nil nil (dos . mac) (dos . nil) 2)
                     (latin-1 raw raw (latin-1 . latin-1) (latin-1 . latin-1) 0)
                     ((nil . latin-1) raw raw (dos . latin-1) (nil . latin-1) 1)
                     (nil raw nil (raw . mac) (raw . nil) 1)))
      (let* ((coding-system-for-read read) (coding-system-for-write write) (count 0)
             (lookup (lambda () (setq count (1+ count)) '(dos . mac))))
        (should (equal (list coding child stream lookups)
                       (list coding (romacs--child-coding coding lookup)
                             (romacs--stream-coding coding t nil lookup) count)))))
    (let ((coding-system-for-read nil) (coding-system-for-write nil))
      (should (equal (romacs--child-coding nil #'ignore) '(utf-8 . utf-8))))))

(ert-deftest subprocess-refuses-an-unknown-coding-whatever-its-name ()
  (dolist (coding '(unset missing-coding (unset . utf-8)))
    (should-error (make-process :name "unknown" :command '("true") :coding coding)
                  :type 'coding-system-error)))

(ert-deftest subprocess-child-keeps-ascii-arguments-verbatim ()
  (let* ((arg (string-to-multibyte "a\nb"))
         (command (list "test" arg "=" (string-to-unibyte arg))))
    (dolist (coding '(utf-16le-unix utf-8-dos))
      (let ((child (make-process :name "argv" :command command :connection-type 'pipe
                                 :coding coding :noquery t)))
        (unwind-protect
            (progn
              (with-timeout (5 (ert-fail "Child did not exit"))
                (while (process-live-p child) (accept-process-output child 0.05)))
              (should (zerop (process-exit-status child))))
          (delete-process child))))))

(ert-deftest subprocess-call-keeps-ascii-arguments-verbatim ()
  (let ((arg (string-to-multibyte "a\nb"))
        (subprocess-tests--lookups nil)
        (process-coding-system-alist '(("printf" . subprocess-tests--coding)))
        (coding-system-for-read 'binary))
    (dolist (coding-system-for-write '(nil utf-8-dos))
      (with-temp-buffer
        (should (zerop (call-process "printf" nil t nil "%s" arg)))
        (should (equal (buffer-string) arg))
        (should-not subprocess-tests--lookups)))))

(ert-deftest subprocess-call-shares-the-argument-lookup-with-the-output-buffer ()
  (with-temp-buffer
    (let ((subprocess-tests--lookups nil)
          (process-coding-system-alist '(("printf" . subprocess-tests--coding)))
          (coding-system-for-read nil)
          (coding-system-for-write nil))
      (should (zerop (call-process "printf" nil '(t nil) nil "%s" "λ")))
      (should (equal (buffer-string) "λ"))
      (should (equal subprocess-tests--lookups
                     '((call-process "printf" "/dev/null" (t nil) nil "%s" "λ")))))))

(ert-deftest subprocess-region-separates-two-file-destinations ()
  (let ((out (make-temp-file "stdout"))
        (err (make-temp-file "stderr")))
    (unwind-protect
        (with-temp-buffer
          (insert "input")
          (should (= (call-process-region (point-min) (point-max) "sh" t
                                          (list (list :file out) err) nil
                                          "-c" "cat; printf error >&2; exit 7")
                     7))
          (should (zerop (buffer-size)))
          (insert-file-contents out)
          (should (equal (buffer-string) "input"))
          (erase-buffer)
          (insert-file-contents err)
          (should (equal (buffer-string) "error")))
      (delete-file out)
      (delete-file err))))

(ert-deftest subprocess-region-keeps-the-text-of-a-program-that-cannot-start ()
  "A filter without its program emptied the buffer; so did a deleted
directory, and a script without its interpreter."
  (with-temp-buffer
    (insert "input")
    (let ((script (make-temp-file "script-" nil nil "#!/no/such/interpreter\n")))
      (set-file-modes script #o700)
      (unwind-protect (should-error (call-process-region (point-min) (point-max) script t t) :type 'file-error)
        (delete-file script)))
    (should-error (call-process-region (point-min) (point-max) "/no/such/program" t t) :type 'file-missing)
    (let ((default-directory "/no/such/directory/"))
      (should-error (call-process-region (point-min) (point-max) "cat" t t) :type 'file-missing))
    (should (equal (buffer-string) "input"))))

(ert-deftest subprocess-local-address-takes-precedence-and-logs-before-open ()
  (let* ((socket (make-temp-name (expand-file-name "listener-" temporary-file-directory)))
         events client peer
         (server (make-network-process
                  :name "listener" :server t :local socket :host "ignored" :service 99
                  :filter #'ignore :coding 'binary :noquery t
                  :log (lambda (_server proc _text) (setq peer proc) (push 'log events))
                  :sentinel (lambda (proc _text) (push (list proc (process-status proc)) events)))))
    (unwind-protect
        (progn
          (setq client (make-network-process :name "client" :remote socket :noquery t))
          (with-timeout (5 (ert-fail "No client accepted"))
            (while (null peer) (accept-process-output nil 0.05)))
          (should (equal events (list (list peer 'open) 'log)))
          (should (equal (process-coding-system peer) (process-coding-system server)))
          (should-not (process-buffer peer))
          (should-not (process-contact peer :server))
          (should (equal (process-contact server :host) "ignored"))
          (should (equal (process-contact server :service) 99)))
      (when client (delete-process client))
      (when peer (delete-process peer))
      (delete-process server)
      (delete-file socket))))

(ert-deftest subprocess-delete-forgets-the-process-though-another-sentinel-quits ()
  (with-temp-buffer
    (let* ((heard 0)
           (pipe (make-pipe-process :name "pipe" :buffer (current-buffer) :noquery t
                                    :sentinel (lambda (&rest _) (cl-incf heard))))
           (other (make-pipe-process :name "other" :buffer (current-buffer) :noquery t
                                     :sentinel (lambda (&rest _) (signal 'quit nil)))))
      ;; OTHER ends, and nothing has heard of it yet.
      (romacs--proc-set other 'status '(exit 0))
      (romacs--proc-tick other)
      (should (eq 'quit (condition-case nil (delete-process pipe) (quit 'quit))))
      (should-not (memq pipe (process-list)))
      (should (= heard 1))
      (set-process-sentinel other #'ignore)
      (delete-process other))))

(provide 'subprocess-tests)
;;; subprocess-tests.el ends here
