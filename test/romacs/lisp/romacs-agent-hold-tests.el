;;; romacs-agent-hold-tests.el --- The hold observers wait in -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; `romacs-agent--hold' names the slots of `romacs-agent--held'.  It is
;; a plain list, so holds bound as literal lists, and one in flight when
;; the struct's definition is loaded live, still work.  These pin its
;; shape, that one hold object lives from its first observer to its
;; release, and what a throw out of an answer leaves held.  Order across
;; admissions is romacs-agent-release-order-tests.el.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-mcp)
(let ((romacs-mcp-call-function romacs-mcp-call-function)
      (romacs-mcp-tools (copy-alist romacs-mcp-tools)))
  (require 'romacs-agent))

(defvar romacs-agent-hold-tests--hook nil
  "A hook run through the hold.")

(defmacro romacs-agent-hold-tests--with (hold &rest body)
  "Run BODY with HOLD as `romacs-agent--held', no admission under way,
and cancel any timer it leaves on the hold."
  (declare (indent 1) (debug t))
  `(let ((romacs-agent--held ,hold) (romacs-agent--releasing nil) (romacs-agent--admitting 0))
     (unwind-protect (progn ,@body)
       (dolist (held (list romacs-agent--held ,hold))
         (when-let* ((timer (and (consp held) (romacs-agent--hold-timer held))))
           (cancel-timer timer))))))

(ert-deftest romacs-agent-hold-is-the-list-it-was ()
  (should (equal (romacs-agent--hold-make) (list nil nil nil nil)))
  (let ((hold (list 'sessions 'observers 'answers 'timer)))
    (should (equal (list (romacs-agent--hold-sessions hold) (romacs-agent--hold-observers hold)
                         (romacs-agent--hold-answers hold) (romacs-agent--hold-timer hold))
                   hold)))
  ;; A shorter literal hold reads no timer.
  (should-not (romacs-agent--hold-timer (list nil nil nil))))

(ert-deftest romacs-agent-hold-mutates-in-place ()
  (let* ((hold (romacs-agent--hold-make)) (cells (cl-maplist #'identity hold)))
    (push 'f (romacs-agent--hold-observers hold))
    (cl-pushnew 's (romacs-agent--hold-sessions hold))
    (cl-pushnew 's (romacs-agent--hold-sessions hold))
    (setf (romacs-agent--hold-timer hold) 'timer)
    (should (equal hold '((s) (f) nil timer)))
    (should (cl-every #'eq cells (cl-maplist #'identity hold)))))

(ert-deftest romacs-agent-hold-one-object-to-its-release ()
  ;; Observers and answers go into the hold made first; the release works
  ;; on that object, the global still it while answers go out, so an
  ;; observer an answer starts waits behind the answers.
  (let* ((hold (romacs-agent--hold-make)) (log nil))
    (romacs-agent-hold-tests--with hold
      (romacs-agent--observe (lambda () (push 'observer log)))
      (push (cons (lambda (answer)
                    (push (list answer (eq romacs-agent--held hold) (eq romacs-agent--releasing hold)) log)
                    (romacs-agent--observe (lambda () (push 'late log))))
                  'first)
            (romacs-agent--hold-answers hold))
      (push (cons (lambda (answer) (push answer log)) 'second) (romacs-agent--hold-answers hold))
      (romacs-agent--release-later)
      (should (memq (romacs-agent--hold-timer hold) timer-list))
      (should (eq romacs-agent--held hold))
      (romacs-agent--release)
      (should-not romacs-agent--held)
      (should (equal (reverse log) '((first t t) second observer late))))))

(ert-deftest romacs-agent-hold-waits-for-the-admission ()
  ;; Released during an admission, the hold stays, its timer dropped: the
  ;; outermost admission's end sets it again.
  (let ((hold (romacs-agent--hold-make)) (ran nil))
    (romacs-agent-hold-tests--with hold
      (romacs-agent--observe (lambda () (setq ran t)))
      (setf (romacs-agent--hold-timer hold) 'due)
      (let ((romacs-agent--admitting 1)) (romacs-agent--release))
      (should (eq romacs-agent--held hold))
      (should-not (romacs-agent--hold-timer hold))
      (should-not ran))))

(ert-deftest romacs-agent-hold-a-throw-keeps-the-rest-held ()
  ;; An answer that throws: those after it stay in the same hold, newest
  ;; first, and its timer is set again to send them.
  (let ((hold (romacs-agent--hold-make)) (log nil))
    (romacs-agent-hold-tests--with hold
      (dolist (n '(1 2 3))
        (push (cons (lambda (answer) (push answer log) (when (= answer 1) (throw 'out 'thrown))) n)
              (romacs-agent--hold-answers hold)))
      (should (eq (catch 'out (romacs-agent--release)) 'thrown))
      (should (eq romacs-agent--held hold))
      (should (equal (mapcar #'cdr (romacs-agent--hold-answers hold)) '(3 2)))
      (should (memq (romacs-agent--hold-timer hold) timer-list))
      (romacs-agent--release)
      (should-not romacs-agent--held)
      (should (equal (reverse log) '(1 2 3))))))

(ert-deftest romacs-agent-hold-literal-list-still-releases ()
  ;; A hold bound as a literal list, as older callers do, releases.
  (let ((log nil))
    (romacs-agent-hold-tests--with (list nil nil nil nil)
      (romacs-agent--observe (lambda () (push 'observer log)))
      (romacs-agent--run-hook 'romacs-agent-hold-tests--hook)
      (push (cons (lambda (answer) (push answer log)) 'answer)
            (romacs-agent--hold-answers romacs-agent--held))
      (let ((romacs-agent-hold-tests--hook (list (lambda () (push 'hook log)))))
        (romacs-agent--release))
      (should (equal (reverse log) '(answer observer hook))))))

(provide 'romacs-agent-hold-tests)
;;; romacs-agent-hold-tests.el ends here
