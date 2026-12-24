;;; romacs-lint-match-tests.el --- Groups read after another match  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; The shapes of the bugs the rule first found, and the right code nearest to
;; each.  `demo-clean' matches; `demo-parse' calls it.

;;; Code:

(require 'ert)
(require 'romacs-lint)

(defun romacs-lint-match-tests--findings (&rest body)
  "The findings for a function of BODY and the helpers it calls."
  (mapcar #'caddr
          (romacs-lint-match-findings
           (mapcar (lambda (form) (cons 1 form))
                   `((defun demo-clean (s) (demo-strip s))
                     (defun demo-strip (s) (if (string-match "^ +" s) (substring s (match-end 0)) s))
                     (defun demo-peek (s) (string-match "^ +" s 0 t))
                     (defun demo-guarded (s) (save-match-data (string-match "^ +" s)))
                     (defun demo-rarely (s) (when (consp s) (string-match "^ +" s)))
                     (defun demo-choose (s) (cond ((consp s) (demo-clean s)) (t (string-match "b" s))))
                     (defun demo-late (s) (unwind-protect s (string-match "b" s)))
                     (defun demo-restore (s) (let ((m (match-data))) (prog1 (demo-clean s) (set-match-data m))))
                     (defun demo-check (s) (when (save-match-data (string-match "b" s)) (error "Bad")) (demo-strip s))
                     (defun demo-even (s) (if s (demo-odd s) (demo-clean s)))
                     (defun demo-odd (s) (if s (demo-even s) (demo-clean s)))
                     (defun demo-parse (s) ,@body))))))

(defun romacs-lint-match-tests--calls (&rest calls)
  "The findings for a read of a group, CALLS, then a read of another."
  (romacs-lint-match-tests--findings `(when (string-match "\\(a\\)" s) (match-end 0) ,@calls (match-end 1))))

(ert-deftest romacs-lint-match-reports-a-group-read-after-a-helper-matched ()
  (dolist (body '(((when (string-match "\\(a\\)\\(b\\)" s) (list (match-string 1 s) (demo-clean (match-string 2 s)) (match-end 0))))
                  ((while (string-match "\\(a\\)" s pos) (push (demo-clean (match-string 1 s)) all) (setq pos (match-end 0))))
                  ((if (not (string-match "=" s)) nil (list (demo-clean (match-string 0 s)) (match-end 0))))
                  ;; A search that fails signals, so this one matched.
                  ((re-search-forward "\\(a\\)\\(b\\)") (list (demo-clean (match-string 1)) (match-end 0)))
                  ;; Asked as a test, a refusal loses the match before it.
                  ((when (looking-at "a") (goto-char (match-beginning 0)) (unless (demo-clean s) (goto-char (match-end 0)))))))
    (let ((found (apply #'romacs-lint-match-tests--findings body)))
      (should (equal (list body (length found)) (list body 1)))
      (should (string-search "in demo-parse: `demo-clean' matches again, so `match-end'" (car found))))))

(ert-deftest romacs-lint-match-lets-right-code-be ()
  (dolist (body '(((when (string-match "\\(a\\)\\(b\\)" s) (list (match-string 1 s) (match-end 0) (demo-clean s))))
                  ((when (string-match "a" s) (list (match-string 0 s) (save-match-data (demo-clean s)) (match-end 0))))
                  ((when (string-match "a" s) (list (match-string 0 s) (demo-peek s) (demo-guarded s) (demo-rarely s) (match-end 0))))
                  ;; Matching is the helper's job: it is read when it says yes.
                  ((when (looking-at "a") (goto-char (match-end 0)) (when (demo-clean s) (match-string 0))))
                  ((cond ((looking-at "a") (goto-char (match-end 0)))
                         ((demo-clean s) (match-end 0))
                         ((demo-clean "b") (match-end 0))))
                  ((when (looking-at "a") (goto-char (match-end 0))
                     (when (or (and (demo-clean s) (setq found (looking-at "b"))) (looking-at "c")) (match-end 0))))
                  ((when (looking-at "a") (goto-char (match-end 0)) (demo-clean s) (when (looking-at "b") (match-end 0))))
                  ((when (looking-at "a") (goto-char (match-end 0)) (add-hook 'demo (lambda () (demo-clean s))) (match-end 0)))))
    (should (equal (cons body (apply #'romacs-lint-match-tests--findings body)) (list body)))))

(ert-deftest romacs-lint-match-knows-what-a-call-does-to-the-match ()
  (dolist (calls '(((demo-choose s)) ((demo-late s)) ((demo-check s)) ((if flag (demo-clean s) (demo-choose s)))
                   ((let ((inhibit-changing-match-data nil)) (demo-clean s))) (((lambda () (demo-clean s))))))
    (should (equal (cons 1 calls) (cons (length (apply #'romacs-lint-match-tests--calls calls)) calls))))
  (dolist (calls '(((demo-restore s)) ((let* ((inhibit-changing-match-data t) (v (demo-clean s))) v))
                   ;; The helper said yes, or the read is not reached.
                   ((when (and s (demo-clean s)) (match-end 0) (error "Done")))
                   ((or (demo-clean s) (signal 'error nil)))
                   ((unless (demo-clean s) (throw 'out nil)))
                   ((when (setq at (demo-clean s)) (match-end 0) (error "Done")) (error "Done"))
                   ((cl-block nil (unless (demo-clean s) (cl-return nil)) (match-string 0 s)) (error "Done"))
                   ((when-let* ((end (demo-clean s))) (match-end 0) (error "Done")) (error "Done"))))
    (should (equal (cons nil calls) (cons (apply #'romacs-lint-match-tests--calls calls) calls)))))

(ert-deftest romacs-lint-match-judges-helpers-that-call-each-other-in-any-order ()
  (dolist (helpers '((demo-even demo-odd) (demo-odd demo-even)))
    (should (= 2 (length (apply #'romacs-lint-match-tests--findings
                                (mapcar (lambda (helper) `(when (string-match "a" s) (match-end 0) (,helper s) (match-end 0)))
                                        helpers)))))))

(ert-deftest romacs-lint-match-visits-nested-tests-once ()
  "Loops, then `cond's and cleanups in a helper, each inside the next: a form
visited twice at each level would not end."
  (let ((loop '(demo-clean s)) (choice '(null s)) (cleanup '(null s)))
    (dotimes (_ 40)
      (setq loop `(while (progn ,loop (pop s)) (demo-clean s)) choice `(cond (,choice nil) (t t))
            cleanup `(unwind-protect s ,cleanup)))
    (should (with-timeout (10 nil)
              (romacs-lint-match-findings `((1 . (defun demo-deep (s) ,choice ,cleanup (string-match "b" s)))
                                            (1 . (defun demo-parse (s) (when (string-match "a" s) (match-end 0) (demo-deep s) ,loop (match-end 0))))))
              t))))

(ert-deftest romacs-lint-match-reads-a-loaded-helper-from-its-source ()
  "`split-string' matches, and its body is no longer in the machine.
A docstring's example at the left edge defines nothing."
  (should (romacs-lint-match-tests--calls '(split-string s)))
  (let ((file (make-temp-file "lint-match" nil ".el")))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert "(defun demo-loaded (s) \"Use it.\n(like this)\" (string-match \"b\" s))\n"
                    "(defun demo-kept (s) s)\n(defun demo-shown () \"Try\n(defun demo-kept (s) (string-match s s))\n\" t)\n"))
          (load file nil t t)
          (should (romacs-lint-match-tests--calls '(demo-loaded s)))
          (should-not (romacs-lint-match-tests--calls '(demo-kept s)))
          (advice-add 'demo-loaded :around (lambda (f s) (save-match-data (funcall f s))))
          (should-not (romacs-lint-match-tests--calls '(demo-loaded s))))
      (delete-file file)
      (mapc #'fmakunbound '(demo-loaded demo-kept demo-shown)))))

(provide 'romacs-lint-match-tests)
;;; romacs-lint-match-tests.el ends here
