;;; vc-request-tests.el --- Tests of the backend call a view waits for  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'vc-request)

(defvar-local vc-request-tests--asked nil "The call of the buffer under test.")
(defvar vc-request-tests--log nil "What happened, newest first.")
(defvar vc-request-tests--callback nil "The callback of the call started last.")
(defvar vc-request-tests--start #'ignore "What the fake backend does as it starts a call.")

(defun vc-requestfake-ask (name callback)
  "Start call NAME; stopped, it answers CALLBACK at once, as a git killed."
  (setq vc-request-tests--callback callback)
  (funcall vc-request-tests--start callback)
  (lambda ()
    (push (list 'stopped name) vc-request-tests--log)
    (funcall callback (list 'killed name))))

(defun vc-requestfake-stream (_name part end)
  "Start a call of many answers: PART gets each, END its end."
  (setq vc-request-tests--callback (cons part end))
  #'ignore)

(defun vc-request-tests--ask (name &optional answer)
  "Ask NAME in this buffer; ANSWER, or the log, gets what comes."
  (vc-request 'vc-request-tests--asked (or answer (lambda (value) (push value vc-request-tests--log)))
              'Requestfake 'ask name))

(defmacro vc-request-tests--with-view (&rest body)
  "BODY in a view's buffer, over the fake backend."
  (declare (indent 0))
  `(let ((vc-request-tests--log nil) (vc-request-tests--callback nil) (vc-request-tests--start #'ignore))
     (with-temp-buffer ,@body)))

(ert-deftest vc-request-answers-the-view-once ()
  (vc-request-tests--with-view
    (vc-request-tests--ask 'one)
    (should vc-request-tests--asked)
    (let ((view (current-buffer)) (in nil))
      (vc-request-tests--ask 'two (lambda (_) (push (list (current-buffer) vc-request-tests--asked) in)))
      ;; The first was forgotten before it was stopped.
      (should (equal vc-request-tests--log '((stopped one))))
      (with-temp-buffer
        (funcall vc-request-tests--callback 'came)
        (funcall vc-request-tests--callback 'again))
      (should (equal in (list (list view nil)))))))

(ert-deftest vc-request-is-dropped-with-its-buffer-or-mode ()
  (dolist (end (list #'kill-buffer (lambda (_) (fundamental-mode))
                     (lambda (_) (vc-request-drop 'vc-request-tests--asked))))
    (vc-request-tests--with-view
      (let ((view (generate-new-buffer "view")))
        (unwind-protect
            (progn
              (with-current-buffer view
                (vc-request-tests--ask 'one)
                (funcall end view))
              (should (equal vc-request-tests--log '((stopped one)))))
          (when (buffer-live-p view) (kill-buffer view)))))))

(ert-deftest vc-request-answered-as-it-starts-keeps-the-next-one ()
  "The answer asks more; the ended call's stopper does not take its place."
  (vc-request-tests--with-view
    (let ((vc-request-tests--start (lambda (callback) (setq vc-request-tests--start #'ignore) (funcall callback 'came))))
      (vc-request-tests--ask 'one (lambda (_) (vc-request-tests--ask 'two)))
      (should vc-request-tests--asked)
      (setq vc-request-tests--log nil)
      (vc-request-drop 'vc-request-tests--asked)
      (should (equal vc-request-tests--log '((stopped two)))))))

(ert-deftest vc-request-dropped-as-it-starts-is-stopped ()
  (vc-request-tests--with-view
    (let ((vc-request-tests--start (lambda (_) (vc-request-drop 'vc-request-tests--asked))))
      (vc-request-tests--ask 'one)
      (should-not vc-request-tests--asked)
      (should (equal vc-request-tests--log '((stopped one)))))))

(ert-deftest vc-request-that-cannot-start-waits-for-nothing ()
  (dolist (signal '((error "No process") (quit)))
    (vc-request-tests--with-view
      (let ((vc-request-tests--start (lambda (_) (signal (car signal) (cdr signal)))))
        (should (eq (car signal) (condition-case caught (vc-request-tests--ask 'one) ((error quit) (car caught)))))
        (should-not vc-request-tests--asked)))))

(ert-deftest vc-request-of-a-stream-ends-with-its-last-callback ()
  (vc-request-tests--with-view
    (vc-request 'vc-request-tests--asked
                (list (lambda (part) (push part vc-request-tests--log)) (lambda (error) (push (list 'end error) vc-request-tests--log)))
                'Requestfake 'stream 'one)
    (pcase-let ((`(,part . ,end) vc-request-tests--callback))
      (funcall part 1)
      (funcall part 2)
      (should vc-request-tests--asked)
      (funcall end nil)
      (should-not vc-request-tests--asked)
      (funcall part 3)
      (should (equal vc-request-tests--log '((end nil) 2 1))))))

(provide 'vc-request-tests)
;;; vc-request-tests.el ends here
