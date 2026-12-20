;;; url-http-sentinel-tests.el --- url-http sentinels with detached processes  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; A connection loses its buffer when the retrieval buffer is killed or
;; the connection is marked free.  Its sentinel must then leave the
;; current buffer alone while still dropping it from the idle pool.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'url-http)

(defmacro url-http-sentinel-tests--with-process (var buffer &rest body)
  "Bind VAR to a pipe process attached to BUFFER and run BODY.
BUFFER nil detaches the process.  Delete the process afterwards."
  (declare (indent 2))
  (let ((own (make-symbol "own")))
    `(let* ((,var (make-pipe-process :name "url-http-sentinel-test"
                                     :noquery t))
            (,own (process-buffer ,var)))
       (unwind-protect
           (progn (set-process-buffer ,var ,buffer) ,@body)
         (delete-process ,var)
         (kill-buffer ,own)))))

(defmacro url-http-sentinel-tests--recording-callback (calls &rest body)
  "Run BODY, pushing the current buffer onto CALLS on each callback."
  (declare (indent 1))
  `(cl-letf (((symbol-function 'url-http-activate-callback)
              (lambda () (push (current-buffer) ,calls))))
     ,@body))

(ert-deftest url-http-end-of-document-sentinel-detached-process ()
  "A detached process leaves the current buffer intact and leaves the pool."
  (url-http-sentinel-tests--with-process proc nil
    (let ((url-http-open-connections (make-hash-table :test #'equal))
          (calls nil))
      (puthash '("example.org" . 80) (list proc) url-http-open-connections)
      (with-temp-buffer
        (insert "unrelated text")
        (url-http-sentinel-tests--recording-callback calls
          (url-http-end-of-document-sentinel proc "deleted\n"))
        (should (equal (buffer-string) "unrelated text")))
      (should-not calls)
      (should-not (gethash '("example.org" . 80) url-http-open-connections)))))

(ert-deftest url-http-end-of-document-sentinel-killed-buffer ()
  "A process whose buffer was killed runs no callback and leaves the pool."
  (let ((buffer (generate-new-buffer " *url-http-sentinel-test*")))
    (url-http-sentinel-tests--with-process proc buffer
      (kill-buffer buffer)
      (let ((url-http-open-connections (make-hash-table :test #'equal))
            (calls nil))
        (puthash '("example.org" . 80) (list proc) url-http-open-connections)
        (with-temp-buffer
          (insert "unrelated text")
          (url-http-sentinel-tests--recording-callback calls
            (url-http-end-of-document-sentinel proc "deleted\n"))
          (should (equal (buffer-string) "unrelated text")))
        (should-not calls)
        (should-not (gethash '("example.org" . 80)
                             url-http-open-connections))))))

(ert-deftest url-http-end-of-document-sentinel-http09-callback ()
  "A live buffer without a status line still reaches its callback."
  (let ((buffer (generate-new-buffer " *url-http-sentinel-test*"))
        (calls nil))
    (unwind-protect
        (url-http-sentinel-tests--with-process proc buffer
          (with-current-buffer buffer
            (insert "old document")
            (setq-local url-http-no-retry t))
          (let ((url-http-open-connections (make-hash-table :test #'equal)))
            (with-temp-buffer
              (url-http-sentinel-tests--recording-callback calls
                (url-http-end-of-document-sentinel proc "finished\n"))))
          (should (equal calls (list buffer)))
          (should (equal (with-current-buffer buffer (buffer-string))
                         "old document")))
      (kill-buffer buffer))))

(ert-deftest url-http-async-sentinel-detached-process ()
  "The connect sentinel ignores a process whose buffer is gone."
  (url-http-sentinel-tests--with-process proc nil
    (let ((calls nil))
      (with-temp-buffer
        (insert "unrelated text")
        (url-http-sentinel-tests--recording-callback calls
          (url-http-async-sentinel proc "open\n"))
        (should (equal (buffer-string) "unrelated text"))
        (should-not (local-variable-p 'url-http-connection-opened)))
      (should-not calls))))

;;; url-http-sentinel-tests.el ends here
