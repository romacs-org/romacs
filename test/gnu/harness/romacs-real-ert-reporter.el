;;; romacs-real-ert-reporter.el --- Observer of GNU ERT batch execution

(require 'nadvice)
(defvar ert-scoreboard-selector t)
(defvar ert-scoreboard--suite-file nil)
(defvar ert-scoreboard--void-functions nil)
(defvar ert-scoreboard--observing nil)
(defvar ert-scoreboard--cpu-start 0)
(defun ert-scoreboard--cpu ()
  "The CPU seconds this process has used, without its children's."
  (float-time (get-internal-run-time)))
(defun ert-scoreboard--name (symbol)
  "SYMBOL's name, or its characters' codes where JSON cannot hold it.
A name that reads as such codes is given as its own, so no two are one."
  (let ((name (symbol-name symbol)))
    (if (and (not (string-prefix-p "#codes " name)) (ignore-errors (json-serialize name)))
        name
      (concat "#codes " (unless (multibyte-string-p name) "unibyte ")
              (mapconcat #'number-to-string name " ")))))
(defun ert-scoreboard--audit-error (_describe condition type _exclude)
  (when (and (eq (car-safe condition) 'void-function)
             (not (memq 'void-function (if (listp type) type (list type)))))
    (push (ert-scoreboard--name (cadr condition)) ert-scoreboard--void-functions)))
(defun ert-scoreboard--emit (value)
  (message "ERT-SCOREBOARD %s" (decode-coding-string (json-serialize value) 'utf-8 t)))
(defun ert-scoreboard--result (test result)
  (ert-scoreboard--emit
   (nconc
    (when ert-scoreboard--suite-file
      (list :defined_here (if (equal (ert-test-file-name test) ert-scoreboard--suite-file)
                              t :false)
            :cpu (- (ert-scoreboard--cpu) ert-scoreboard--cpu-start)))
    (list :event "result" :test (ert-scoreboard--name (ert-test-name test))
          :outcome (cond ((ert-test-passed-p result) "passed")
                         ((ert-test-skipped-p result) "skipped")
                         ((ert-test-quit-p result) "quit")
                         ((ert-test-failed-p result) "failed")
                         (t "unknown"))
          :as_expected (if (ert-test-result-expected-p test result) t :false)
          :vacuous_void_function (vconcat (reverse ert-scoreboard--void-functions))))))
(defun ert-scoreboard--observe (original selector listener &rest args)
  (if ert-scoreboard--observing
      (apply original selector listener args)
    (let ((ert-scoreboard--observing t))
      (apply original selector
             (lambda (event &rest values)
               (cond
                ((eq event 'run-started)
                 (ert-scoreboard--emit
                  (list :event "selected"
                        :names (vconcat (mapcar (lambda (test)
                                                (ert-scoreboard--name (ert-test-name test)))
                                              (ert--stats-tests (car values)))))))
                ((eq event 'test-started)
                 (setq ert-scoreboard--void-functions nil)
                 (ert-scoreboard--emit
                  (list :event "started" :test
                        (ert-scoreboard--name (ert-test-name (nth 1 values)))))
                 (setq ert-scoreboard--cpu-start (ert-scoreboard--cpu)))
                ((eq event 'test-ended)
                 (ert-scoreboard--result (nth 1 values) (nth 2 values))))
               (apply listener event values))
             args))))
(unwind-protect
    (progn
      (advice-add 'ert--should-error-handle-error :before #'ert-scoreboard--audit-error)
      (advice-add 'ert-run-tests :around #'ert-scoreboard--observe)
      (let* ((load-file-name nil) (load-true-file-name nil) (load-in-progress nil)
             (current-load-list nil) (ert-quiet nil)
             (ert-scoreboard--void-functions nil)
             (stats (ert-run-tests-batch ert-scoreboard-selector))
             (empty (zerop (ert-stats-total stats))))
        (when (and empty (not ert-scoreboard--suite-file))
          (error "Real ERT selected no tests"))
        (ert-scoreboard--emit (list :event (if empty "empty" "done")))
        (if (zerop (ert-stats-completed-unexpected stats)) 0 1)))
  (advice-remove 'ert-run-tests #'ert-scoreboard--observe)
  (advice-remove 'ert--should-error-handle-error #'ert-scoreboard--audit-error))
