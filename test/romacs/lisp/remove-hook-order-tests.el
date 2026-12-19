;;; remove-hook-order-tests.el --- Interactive remove-hook preserves hook order -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(require 'romacs-complete)

(defvar remove-hook-order-tests--hook nil
  "Hook variable exercised by `remove-hook-order-tests'.")

(defun remove-hook-order-tests--capture (choice &optional answer-local)
  "Invoke `remove-hook' interactively with CHOICE; return its completion table.
When ANSWER-LOCAL is non-nil, answer the buffer-local prompt with that boolean."
  (let ((captured nil)
        (step 0))
    (cl-letf (((symbol-function 'completing-read)
               (lambda (_prompt collection &rest _args)
                 (setq step (1+ step))
                 (if (= step 1)
                     "remove-hook-order-tests--hook"
                   (setq captured collection)
                   choice)))
              ((symbol-function 'y-or-n-p)
               (lambda (_prompt) answer-local)))
      (call-interactively #'remove-hook))
    captured))

(ert-deftest remove-hook-order-metadata-and-minibuffer-sort ()
  (let ((remove-hook-order-tests--hook nil))
    (setq-default remove-hook-order-tests--hook '(zeta-hook-fn a-fn middle-fn))
    (let* ((table (remove-hook-order-tests--capture "a-fn"))
           (md (completion-metadata "" table nil))
           (minibuf-sorted
            (let ((minibuffer-completion-table table)
                  (minibuffer-completion-predicate nil))
              (with-temp-buffer
                (completion-all-sorted-completions (point-min) (point-max))))))
      (should (eq (completion-metadata-get md 'category) 'remove-hook))
      (should (eq (completion-metadata-get md 'display-sort-function) #'identity))
      (should (eq (completion-metadata-get md 'cycle-sort-function) #'identity))
      (should (equal (all-completions "" table) '("zeta-hook-fn" "a-fn" "middle-fn")))
      (should (equal minibuf-sorted '("zeta-hook-fn" "a-fn" "middle-fn" . 0)))
      (should (equal (default-value 'remove-hook-order-tests--hook)
                     '(zeta-hook-fn middle-fn))))))

(ert-deftest remove-hook-order-romacs-complete-preserves-order ()
  (let ((remove-hook-order-tests--hook nil))
    (setq-default remove-hook-order-tests--hook '(zeta-hook-fn a-fn middle-fn))
    (let* ((table (remove-hook-order-tests--capture "zeta-hook-fn"))
           (md (completion-metadata "" table nil))
           (minibuffer-completion-table table)
           (minibuffer-completion-predicate nil)
           (romacs-complete--metadata md)
           (ordered (car (romacs-complete--order-candidates
                          (all-completions "" table) "" nil nil))))
      (should (equal ordered '("zeta-hook-fn" "a-fn" "middle-fn"))))))

(ert-deftest remove-hook-order-local-hook-preserves-order ()
  (let ((remove-hook-order-tests--hook nil))
    (setq-default remove-hook-order-tests--hook '(global-z global-a))
    (with-temp-buffer
      (setq-local remove-hook-order-tests--hook '(local-zeta local-a local-mid t))
      (let* ((table (remove-hook-order-tests--capture "local-a" t))
             (md (completion-metadata "" table nil))
             (minibuffer-completion-table table)
             (minibuffer-completion-predicate nil)
             (romacs-complete--metadata md)
             (ordered (car (romacs-complete--order-candidates
                            (all-completions "" table) "" nil nil))))
        (should (equal ordered '("local-zeta" "local-a" "local-mid" "t")))
        (should (equal remove-hook-order-tests--hook '(local-zeta local-mid t)))
        (should (equal (default-value 'remove-hook-order-tests--hook)
                       '(global-z global-a)))))))

(ert-deftest remove-hook-order-category-override-applies ()
  (let* ((alpha-sort (lambda (cands) (sort (copy-sequence cands) #'string<)))
         (remove-hook-order-tests--hook nil)
         (completion-category-overrides
          `((remove-hook (display-sort-function . ,alpha-sort)
                         (cycle-sort-function . ,alpha-sort)))))
    (setq-default remove-hook-order-tests--hook '(zeta-hook-fn a-fn middle-fn))
    (let* ((table (remove-hook-order-tests--capture "middle-fn"))
           (md (completion-metadata "" table nil))
           (minibuf-sorted
            (let ((minibuffer-completion-table table)
                  (minibuffer-completion-predicate nil))
              (with-temp-buffer
                (completion-all-sorted-completions (point-min) (point-max)))))
           (romacs-sorted
            (let ((minibuffer-completion-table table)
                  (minibuffer-completion-predicate nil)
                  (romacs-complete--metadata md))
              (car (romacs-complete--order-candidates
                    (all-completions "" table) "" nil nil)))))
      (should (equal minibuf-sorted '("a-fn" "middle-fn" "zeta-hook-fn" . 0)))
      (should (equal romacs-sorted '("a-fn" "middle-fn" "zeta-hook-fn"))))))

;;; remove-hook-order-tests.el ends here
