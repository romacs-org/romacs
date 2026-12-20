;;; romacs-lint-definition-tests.el --- Check unexpanded bodies -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:
(require 'ert)
(require 'romacs-lint-snippet)

(ert-deftest romacs-lint-definition-private-modes ()
  (dolist (form '((define-derived-mode hidden-mode fundamental-mode "Private" :interactive nil)
                  (define-derived-mode hidden-mode fundamental-mode "Private" "Doc." :interactive nil)
                  (define-globalized-minor-mode hidden-mode local-mode enable :interactive nil)))
    (let ((report (romacs-lint-code (format "%S (cl-defstruct hidden mode)" form))))
      (should-not (member "accessor-command" (mapcar (lambda (item) (plist-get item :rule))
                                                    (plist-get report :findings)))))))

(ert-deftest romacs-lint-definition-process-shadowing ()
  (dolist (body '("(if-let* ((p other) ((process-live-p p))) t (kill-buffer (process-buffer p)))"
                  "(if-let ((p other)) (kill-buffer (process-buffer p)) nil)"
                  "(let ((p other)) (kill-buffer (process-buffer p)))"
                  "(let* ((p other) (b (buffer-name (process-buffer p)))) b)"))
    (let ((code (format "(when (buffer-live-p (process-buffer p)) %s)" body)))
      (should (equal '("process-buffer")
                     (mapcar (lambda (item) (plist-get item :rule))
                             (plist-get (romacs-lint-code code) :findings))))))
  (dolist (body '("(let ((p other) (b (buffer-name (process-buffer p)))) b)"
                  "(if-let* ((q other)) t (kill-buffer (process-buffer p)))"
                  "(when-let* ((p other) ((buffer-live-p (process-buffer p)))) (kill-buffer (process-buffer p)))"))
    (let ((code (format "(when (buffer-live-p (process-buffer p)) %s)" body)))
      (should (equal [] (plist-get (romacs-lint-code code) :findings))))))

(ert-deftest romacs-lint-definition-global-mode ()
  (let ((code "(define-globalized-minor-mode trial-global trial-local turn-on-trial)
               (trial-global 1)"))
    (should-not (member "undefined" (mapcar (lambda (item) (plist-get item :rule))
                                           (plist-get (romacs-lint-code code) :findings))))))

(ert-deftest romacs-lint-definition-conditional-guards ()
  (dolist (code '("(when-let* (((buffer-live-p (process-buffer p)))) (kill-buffer (process-buffer p)))"
                  "(when-let* (((fboundp 'trial-opt)) (x (trial-opt))) x)"
                  "(and-let* (((fboundp 'trial-opt))) (trial-opt))"))
    (should (equal [] (plist-get (romacs-lint-code code) :findings))))
  (let ((code "(if-let* (((fboundp 'trial-opt))) (trial-opt) (trial-opt))"))
    (should (equal '("undefined")
                   (mapcar (lambda (item) (plist-get item :rule))
                           (plist-get (romacs-lint-code code) :findings))))))

(ert-deftest romacs-lint-definition-buffer-state ()
  (dolist (head '("with-current-buffer buf" "with-temp-buffer" "save-current-buffer" "progn (defvar-local trial-x nil)"))
    (let ((code (format "(defun f (buf x) (%s (or (stringp x) (symbolp x) (floatp x)
                          (integerp x) (and (consp x) (eq (car x) (cdr x))))))" head)))
      (should (equal [] (plist-get (romacs-lint-code code) :findings))))))


(ert-deftest romacs-lint-definition-conditional-bindings ()
  (dolist (code '("(when-let* (((stringp x)) (buf (car))) (with-current-buffer buf (point)))"
                  "(if-let (x (car)) x nil)"
                  "(and-let* (value ((car))) value)"))
    (let ((items (plist-get (romacs-lint-code code) :findings)))
      (should (equal (mapcar (lambda (item) (plist-get item :rule)) items) '("arity"))))))

(ert-deftest romacs-lint-definition-generated ()
  (should-not (romacs-lint-modules-command-p
               '(define-minor-mode hidden-mode "Private." :lighter "H" :interactive nil)))
  (dolist (code '("(cl-defstruct one file) (cl-defstruct (two (:include one) (:conc-name find-)) path)"
                  "(define-minor-mode trial-mode \"Trial.\") (cl-defstruct trial mode)"
                  "(define-derived-mode top-mode fundamental-mode \"Top\") (cl-defstruct top mode)"
                  "(defun demo-go () (interactive)) (progn (cl-defstruct demo go))"
                  "(eval-and-compile (cl-defstruct (two (:predicate save-buffer)) x))"
                  "(cl-defstruct (two (:copier find-file)) x)"
                  "(cl-defstruct (two (:constructor find-file)) x)"))
    (should (cl-find "accessor-command" (plist-get (romacs-lint-code code) :findings)
                     :key (lambda (item) (plist-get item :rule)) :test #'equal)))
  (dolist (code '("(cl-defstruct (a (:include b)) file) (cl-defstruct (b (:include a)) field)"
                  "(cl-defstruct one file) (cl-defstruct (two (:include one) (:conc-name safe-)) path)"
                  "(defun make-test () (interactive)) (cl-defstruct (test (:constructor nil)) name)"))
    (should (equal [] (plist-get (romacs-lint-code code) :findings)))))

(ert-deftest romacs-lint-definition-macro-bodies ()
  (let* ((report (romacs-lint-code
                  "(when-let* ((b (car))) (with-current-buffer b (kill-buffer (process-buffer p))))"))
         (rules (mapcar (lambda (item) (plist-get item :rule)) (plist-get report :findings))))
    (should (member "arity" rules))
    (should (member "process-buffer" rules))
    (should-not (member "unexpanded" rules))))

(ert-deftest romacs-lint-definition-auto-context ()
  (let* ((dir (make-temp-file "lint-source" t))
         (target (expand-file-name "caller.el" dir))
         (source "(require 'trial-peer) (trial-peer-fn) (cl-defstruct trial-peer run)"))
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "trial-peer.el" dir)
            (insert "(error \"never load\") (defun trial-peer-fn (n) n)
                     (defun trial-peer-run () (interactive)) (provide 'trial-peer)"))
          (let ((report (romacs-lint-sources (list (cons target source)))))
            (should (equal (mapcar (lambda (item) (plist-get item :rule))
                                   (plist-get report :findings))
                           '("arity" "accessor-command")))))
      (delete-directory dir t))))

(ert-deftest romacs-lint-definition-command-collision ()
  (romacs-lint-code "(cl-defstruct (example (:conc-name . 1)) field) (cl-defstruct . 1) (cl-defstruct (example . 1) field)")
  (require 'vc)
  (dolist (code '("(cl-defstruct vc-change root backend)"
                  "(cl-defstruct (vc-change (:conc-name)) backend)"
                  "(cl-defstruct (example (:conc-name vc-change-)) backend)"))
    (let ((items (plist-get (romacs-lint-code code) :findings)))
      (should (cl-find-if (lambda (item)
                            (and (equal (plist-get item :rule) "accessor-command")
                                 (equal (plist-get item :symbol) "vc-change-backend")))
                          items))))
  (should-not (cl-find "accessor-command"
                       (plist-get (romacs-lint-code "(cl-defstruct vc-change backend-name)") :findings)
                       :key (lambda (item) (plist-get item :rule)) :test #'equal)))

(ert-deftest romacs-lint-definition-bodies ()
  (dolist (code '("(cl-defgeneric seq-length (sequence) \"doc\" (length))"
                  "(cl-defgeneric f (x) (:method :after ((x (eql foo))) (length)))"
                  "(cl-defmethod f \"extra\" :around ((x list)) (length))"
                  "(cl-defun f (&key (x 1)) (length))"
                  "(defsubst f () (length))"))
    (let ((items (plist-get (romacs-lint-code code) :findings)))
      (should (equal (mapcar (lambda (item) (plist-get item :rule)) items) '("arity"))))))

(ert-deftest romacs-lint-definition-data ()
  (should-not
   (append (plist-get (romacs-lint-code
                       "(cl-defgeneric f (length)
                          (declare (indent 1))
                          (:argument-precedence-order length)
                          (:method ((length (eql foo))) (length length))
                          (length length))
                        (cl-defmethod f :after ((length list)) '(length))
                        (cl-defun f (&optional (length nil)) (length length))")
                      :findings) nil)))

(provide 'romacs-lint-definition-tests)
;;; romacs-lint-definition-tests.el ends here
