;;; romacs-lint-binding-tests.el --- Global specials bound as locals  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A `let' of a global special such as `features' in lexical code binds
;; it dynamically.  Used as an accumulator it hides the global from every
;; callee.  Tests lint files through `romacs-lint-files' and drafts
;; through `romacs-lint-code'.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-lint)
(require 'romacs-lint-snippet)

(defun romacs-lint-binding-tests--hints (&rest lines)
  "Lint a lexical file of LINES; return its accumulator hints."
  (let ((file (make-temp-file "romacs-lint-binding-" nil ".el"
                              (string-join (cons ";;; x.el --- x  -*- lexical-binding: t -*-" lines) "\n"))))
    (unwind-protect
        (cl-loop for (_ level text) in (cdar (romacs-lint-files (list file)))
                 when (string-match-p "Global special variable bound" text)
                 collect (format "%s: %s" level text))
      (delete-file file))))

(ert-deftest romacs-lint-binding-accumulator ()
  "The package linter's incident: `features' collected provided names."
  (let ((found (romacs-lint-binding-tests--hints
                "(defun trial-provided (forms)"
                "  (let ((seen 0) features)"
                "    (dolist (form forms) (push (cadr form) features) (setq seen (1+ seen)))"
                "    (list seen features)))")))
    (should (equal (length found) 1))
    (should (string-match-p "\\`hint: in trial-provided: `features': Global special variable bound" (car found)))
    (should (string-match-p "fix: give the local a name of its own" (car found)))))

(ert-deftest romacs-lint-binding-forms ()
  "`let*', explicit nil, `cl-pushnew' and a closure assign alike."
  (dolist (body '("(let* ((features nil)) (cl-pushnew 'a features) features)"
                  "(let ((load-path (list \"/a\"))) (setq load-path (cons \"/b\" load-path)) load-path)"
                  "(let ((features ())) (mapc (lambda (x) (push x features)) '(a b)) features)"))
    (should (romacs-lint-binding-tests--hints (format "(defun trial () %s)" body)))))

(ert-deftest romacs-lint-binding-intentional ()
  "Deliberate dynamic bindings are left alone."
  (dolist (body '(;; Derived from the global: callees see an extended value.
                  "(let ((load-path load-path)) (push \"/a\" load-path) (require 'trial-x nil t))"
                  "(let ((load-path (cons \"/a\" load-path))) (setq load-path (cons \"/b\" load-path)))"
                  ;; Grown only for callees to read.
                  "(let ((process-environment nil)) (push \"A=1\" process-environment) (call-process \"true\"))"
                  "(let ((coding-system-for-read 'utf-8)) (setq coding-system-for-read (list coding-system-for-read)) (insert-file-contents \"/x\"))"
                  ;; Set, not grown, and a template that only quotes the growth.
                  "(let ((features nil)) (setq features (buffer-string)) (list features `(push 1 features)))"
                  ;; Bound for callees, never assigned here.
                  "(let ((case-fold-search nil) (features nil)) (require 'trial-x nil t))"
                  ;; Quoted data and an inner lexical name.
                  "(let ((features nil)) (list '(setq features 1)))"
                  "(let ((provided nil)) (push 'a provided) provided)"))
    (should-not (romacs-lint-binding-tests--hints (format "(defun trial () %s)" body))))
  ;; The file declares the variable it binds for its callees.
  (should-not (romacs-lint-binding-tests--hints
               "(defvar trial-acc nil \"Collected by `trial-visit'.\")"
               "(defun trial-visit (x) (push x trial-acc))"
               "(defun trial () (let ((trial-acc nil)) (setq trial-acc (list 0)) (trial-visit 1) trial-acc))")))

(ert-deftest romacs-lint-binding-dynamic-file ()
  "A file that asks for dynamic binding is not judged."
  (let ((file (make-temp-file "romacs-lint-binding-" nil ".el"
                              ";;; x.el --- x  -*- lexical-binding: nil -*-\n(defun trial () (let (features) (push 'a features) features))\n")))
    (unwind-protect
        (should-not (cl-some (lambda (finding) (string-match-p "Global special variable bound" (nth 2 finding)))
                             (cdar (romacs-lint-files (list file)))))
      (delete-file file))))

(defun romacs-lint-binding-tests--draft (code)
  "Messages of the accumulator findings for draft CODE."
  (cl-loop for item across (plist-get (romacs-lint-code code) :findings)
           when (equal (plist-get item :rule) "special-accumulator")
           collect (list (plist-get item :level) (plist-get item :symbol))))

(ert-deftest romacs-lint-binding-draft ()
  "Drafts see the non-failing hint without expansion, place macros included."
  (should (equal (romacs-lint-binding-tests--draft
                  "(defun trial (forms) (let (features) (dolist (f forms) (push f features)) features))")
                 '(("hint" "features"))))
  (dolist (code '("(let ((features nil)) (cl-pushnew 'a features) features)"
                  "(let ((features nil)) (setf features (cons 1 features)) features)"
                  "(let ((load-path nil)) (add-to-list 'load-path \"/a\") load-path)"))
    (should (romacs-lint-binding-tests--draft code)))
  (dolist (code '("(let ((load-path load-path)) (push \"/a\" load-path) (require 'trial-x nil t))"
                  "(let ((inhibit-read-only t)) (erase-buffer))"
                  "(let (provided) (push 'a provided) provided)"))
    (should-not (romacs-lint-binding-tests--draft code)))
  ;; A source that declares the variable binds it for its callees.
  (should-not (romacs-lint-binding-tests--draft
               "(defvar features) (defun trial () (let (features) (push 'a features) features))")))

(defconst romacs-lint-binding-tests--incident
  "(defun trial (forms) (let (features) (dolist (f forms) (push f features)) features))"
  "The package linter's incident as a draft.")

(defun romacs-lint-binding-tests--sources (sources &optional context)
  "(FILE LEVEL) of each accumulator finding for SOURCES and CONTEXT."
  (cl-loop for item across (plist-get (romacs-lint-sources sources context) :findings)
           when (equal (plist-get item :rule) "special-accumulator")
           collect (list (plist-get item :file) (plist-get item :level))))

(ert-deftest romacs-lint-binding-sources-per-file ()
  "Each source answers for its own cookie and declarations."
  (let ((lexical (concat ";;; a.el --- a  -*- lexical-binding: t -*-\n" romacs-lint-binding-tests--incident))
        (declares ";;; b.el --- b  -*- lexical-binding: t -*-\n(defvar features)\n"))
    (should (equal (romacs-lint-binding-tests--sources (list (cons "a.el" lexical) (cons "b.el" declares)))
                   '(("a.el" "hint"))))
    (should (equal (romacs-lint-binding-tests--sources (list (cons "a.el" lexical)) (list (cons "b.el" declares)))
                   '(("a.el" "hint"))))
    (should-not (romacs-lint-binding-tests--sources
                 (list (cons "d.el" (concat ";;; d.el --- d  -*- lexical-binding: nil -*-\n"
                                            romacs-lint-binding-tests--incident)))))
    (should-not (romacs-lint-binding-tests--sources
                 (list (cons "c.el" (concat declares romacs-lint-binding-tests--incident)))))))

(ert-deftest romacs-lint-binding-indirect-reads ()
  (should-not (romacs-lint-binding-tests--hints
               "(require 'cl-lib)"
               "(defun trial () (let (process-environment) (cl-pushnew \"A=1\" process-environment) (ignore)))"))
  (dolist (body '("`(foo process-environment)" "(let (x process-environment) (ignore x))"))
    (let ((code (format "(let (process-environment) (push 1 process-environment) %s)" body)))
      (should-not (romacs-lint-binding-tests--sources (list (cons "draft.el" code)))))))

;;;; Bindings that are lexical by accident

(defun romacs-lint-binding-tests--unseen (&rest lines)
  "Lint a file of LINES in a machine that has the library `trial-lib'.
It declares `trial-lib-setting' and requires `trial-base', which declares
`trial-base-setting'.  Return each (VARIABLE . LIBRARY) whose binding is said
to bind nothing."
  (let* ((directory (file-name-as-directory (make-temp-file "romacs-lint-unseen-" t))) (load-path (cons directory load-path))
         (cookie "  -*- lexical-binding: t -*-\n"))
    (cl-flet ((file (name &rest text)
                (let ((file (expand-file-name name directory)))
                  (write-region (concat ";;; " name " --- x" cookie (string-join text "\n") "\n") nil file nil 'silent) file)))
      (unwind-protect
          (progn
            (file "trial-late.el" "(defvar trial-late-setting nil)" "(defun trial-late-run () trial-late-setting)" "(provide 'trial-late)")
            (file "trial-base.el" "(defvar trial-base-setting nil)" "(provide 'trial-base)")
            (file "trial-lib.el" "(require 'trial-base)" "(defvar trial-lib-setting nil)" "(defun trial-lib-run () trial-lib-setting)" "(provide 'trial-lib)")
            ;; As the linter has the compiler.
            (require 'trial-lib)
            (cl-loop for (_ level text) in (cdar (romacs-lint-files (list (apply #'file "trial-user.el" lines))))
                     when (string-match "this `let' of `\\(.*?\\)' binds nothing while \\(.*?\\), which declares it" text)
                     collect (progn (should (eq level 'warning)) (cons (match-string 1 text) (match-string 2 text)))))
        (dolist (feature '(trial-lib trial-base trial-late trial-user))
          (setq features (delq feature features) load-history (cl-remove (symbol-name feature) load-history :key (lambda (entry) (and (car entry) (file-name-base (car entry)))) :test #'equal)))
        (delete-directory directory t)))))

(ert-deftest romacs-lint-binding-unseen ()
  "elisp-mode's Flymake backend: the callee loads the library, too late."
  (dolist (body '("(let ((trial-lib-setting t)) (trial-lib-run))"
                  "(let* ((a 1) (trial-lib-setting a)) (trial-lib-run))"
                  "(let ((trial-lib-setting t)) (require 'trial-lib) (trial-lib-run))"
                  "(quote (require 'trial-lib)) (let ((trial-lib-setting t)) (trial-lib-run))"
                  "(require 'cl-lib) (let ((trial-lib-setting t)) (trial-lib-run))"
                  "(let ((trial-lib-setting t)) (setq trial-lib-setting 2) (trial-lib-run))"
                  "(let ((trial-lib-setting t)) (list 'trial-lib-setting))"))
    (ert-info (body)
      (should (equal (romacs-lint-binding-tests--unseen (format "(defun trial-user () %s)" body))
                     '(("trial-lib-setting" . "trial-lib"))))))
  (should (equal (romacs-lint-binding-tests--unseen "(defun trial-user () (let ((trial-base-setting t)) (trial-lib-run)))")
                 '(("trial-base-setting" . "trial-base")))))

(ert-deftest romacs-lint-binding-unloaded ()
  "A file that is not loaded, or is only a draft, is not asked."
  (should-not (romacs-lint-binding-seen-from "/nowhere/trial.el" nil))
  (let ((features features) (load-history (cons '("/x/trial-lib.el" trial-lib-setting (provide . trial-lib)) load-history)))
    (defvar trial-lib-setting)
    (should-not (romacs-lint-binding-unseen 'trial-lib-setting '(let ((trial-lib-setting 1)) (f)) (make-hash-table)))))

(ert-deftest romacs-lint-binding-latest-provider ()
  "A library loaded again is what it was the last time."
  (let ((load-history '(("/x/user.el" (require . trial-lib)) ("/new/trial-lib.el" trial-new (provide . trial-lib))
                        ("/old/trial-lib.el" trial-old (provide . trial-lib))))
        (romacs-lint-binding-loaded nil))
    (let ((seen (romacs-lint-binding-seen-from "/x/user.el" nil)))
      (should (gethash 'trial-new seen))
      (should-not (gethash 'trial-old seen)))))

(ert-deftest romacs-lint-binding-seen ()
  "A declared, required or read variable is bound as it looks."
  (let ((user "(defun trial-user () (let ((trial-lib-setting t)) (trial-lib-run)))"))
    (dolist (lines `(("(require 'trial-lib)" ,user)
                     ("(eval-when-compile (require 'trial-lib))" ,user)
                     ("(defvar trial-lib-setting)" ,user)
                     ("(defun trial-user () (require 'trial-lib) (let ((trial-lib-setting t)) (trial-lib-run)))")
                     ("(defun trial-user () (require 'trial-lib) (let ((trial-base-setting t)) (trial-lib-run)))")
                     ("(defun trial-user () (defvar trial-lib-setting) (let ((trial-lib-setting t)) (trial-lib-run)))")
                     ;; The function loads it, or asks for it.
                     ("(defun trial-user () (let* ((_ (require 'trial-lib)) (trial-lib-setting t)) (trial-lib-run)))")
                     ("(defun trial-user () (load-library \"trial-lib\") (let ((trial-lib-setting t)) (trial-lib-run)))")
                     ("(defun trial-user () (trial-lib-run) (let ((trial-lib-setting t)) (trial-lib-run)))")
                     ("(defun trial-user () (when (boundp 'trial-lib-setting) (let ((trial-lib-setting t)) (trial-lib-run))))")
                     ("(defun trial-user () (when (featurep 'trial-lib) (let ((trial-lib-setting t)) (trial-lib-run))))")
                     ("(with-eval-after-load 'trial-lib" ,user ")")
                     ;; Loading the file loads another by a call.
                     ("(load \"trial-late\" nil t)" "(defun trial-user () (let ((trial-late-setting t)) (trial-late-run)))")
                     ;; Through what the library requires.
                     ("(require 'trial-lib)" "(defun trial-user () (let ((trial-base-setting t)) (trial-lib-run)))")
                     ;; A local that happens to share the name.
                     ("(defun trial-user () (let ((trial-lib-setting t)) (list trial-lib-setting)))")
                     ("(defun trial-user () (let* ((trial-lib-setting t) (b trial-lib-setting)) (list b)))")
                     ;; The machine starts with these.
                     ("(defun trial-user () (let ((fill-prefix nil) (case-fold-search t)) (fill-paragraph)))")))
      (ert-info ((prin1-to-string lines))
        (should-not (apply #'romacs-lint-binding-tests--unseen lines))))))

(provide 'romacs-lint-binding-tests)
;;; romacs-lint-binding-tests.el ends here
