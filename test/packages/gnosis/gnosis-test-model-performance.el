;;; gnosis-test-model-performance.el --- Model preparation regressions -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

(require 'gnosis-model-test-support)

(ert-deftest gnosis-model-review-does-not-reparse-prepared-geometry ()
  (gnosis-test-with-db
    (save-window-excursion
      (let* ((model (gnosis-test-model--add))
             (buffer (gnosis-review--setup-buffer (list model) 'practice))
             (validate (symbol-function 'romacs-model-validate-scene))
             (validations 0))
        (unwind-protect
            (with-current-buffer buffer
              (cl-letf (((symbol-function 'romacs-model-validate-scene)
                         (lambda (&rest args) (cl-incf validations) (apply validate args))))
                (let* ((display (gnosis-test-model--encounter
                                  ;; Only the single preparation call validates topology.
                                  (should (= 1 validations))
                                  (gnosis-review-model-submit)))
                       (pair (cadr display)))
                  (gnosis-review-result model (car pair) (cdr pair))
                  ;; Picking, submission and acceptance never reparse geometry.
                  (should (= 1 validations)))))
          (kill-buffer buffer))))))

(ert-deftest gnosis-model-loading-native-command-loop-remains-cancellable ()
  (gnosis-test-with-db
    (save-window-excursion
      (let* ((model (gnosis-test-model--add))
             (buffer (gnosis-review--setup-buffer (list model) 'practice))
             (schedule (symbol-function 'run-at-time)))
        (unwind-protect
            (progn
              (switch-to-buffer buffer)
              (dolist (key '(?q ?\C-g))
                (let ((map (copy-keymap (current-local-map)))
                      (unread-command-events nil)
                      command-ran timed-out job send watchdog)
                  (define-key map "z"
                    (lambda ()
                      (interactive)
                      (setq command-ran t job (plist-get gnosis-review--model-context :preparation)
                            send (run-at-time 0.02 nil
                                              (lambda () (setq unread-command-events (list key)))))))
                  (use-local-map map)
                  (unwind-protect
                      (cl-letf (((symbol-function 'run-at-time)
                                 (lambda (time repeat function &rest args)
                                   ;; Hold the deferred preparation timer until a native key cancels it.
                                   (apply schedule
                                          (if (eq function #'gnosis-model--deliver-preparation)
                                              3600 time)
                                          repeat function args))))
                        (setq send (run-at-time 0.02 nil
                                                (lambda () (setq unread-command-events (list ?z))))
                              watchdog (run-at-time 3 nil
                                                    (lambda () (setq timed-out t)
                                                      (abort-recursive-edit))))
                        ;; Do not mock recursive-edit or dispatch the commands by hand.
                        (should (condition-case nil (gnosis-review-model model) (quit t)))
                        (should command-ran)
                        (should-not timed-out)
                        (should (plist-get job :cancelled))
                        (should-not (memq (plist-get job :timer) timer-list))
                        (should-not gnosis-review--model-context))
                    (when send (cancel-timer send))
                    (when watchdog (cancel-timer watchdog)))))
              (should-not (gnosis-select '* 'practice-events))
              (should-not (gnosis-select '* 'review-events)))
          (when (buffer-live-p buffer) (kill-buffer buffer)))))))

(ert-deftest gnosis-model-prepared-uses-displayed-owner-without-stealing-focus ()
  (dolist (delivery '(other minibuffer hidden cancel successor))
    (gnosis-test-with-db
      (save-window-excursion
        (let* ((model (gnosis-test-model--add))
               (owner (gnosis-review--setup-buffer (list model) 'practice))
               (other (generate-new-buffer " *model-other*"))
               (window (selected-window))
               (row (car (gnosis-review--answer-thema model)))
               (fields (gnosis-model-fields (nth 0 row) (nth 2 row) (nth 3 row)))
               (successor (list :successor t))
               opened context retry)
          (unwind-protect
              (progn
                (switch-to-buffer owner)
                (cl-letf (((symbol-function 'gnosis-model-prepare) (lambda (&rest _) nil))
                          ((symbol-function 'window-body-width)
                           (lambda (&optional win &rest _)
                             (if (eq (or win (selected-window)) window) 800 80)))
                          ((symbol-function 'window-body-height)
                           (lambda (&optional win &rest _)
                             (if (eq (or win (selected-window)) window) 600 24)))
                          ((symbol-function 'frame-char-height) (lambda (&rest _) 16))
                          ((symbol-function 'gnosis-model-open)
                           (lambda (_scene _view size &rest _)
                             (should (eq (selected-window) window))
                             (should (eq (current-buffer) owner))
                             (should
                              (= size (min 568 (max 128
                                                   (- 600 (* (+ 5 (count-lines (point-min) (point-max)))
                                                             16))))))
                             (setq-local canvas-3d--process nil
                                         canvas-3d--image nil
                                         canvas-3d-mode-map (make-sparse-keymap))
                             (setq opened t)))
                          ((symbol-function 'recursive-edit)
                           (lambda ()
                             (setq context gnosis-review--model-context)
                             (let ((focus (if (eq delivery 'minibuffer)
                                              (minibuffer-window)
                                            (split-window window nil 'right))))
                               (unless (eq delivery 'minibuffer)
                                 (set-window-buffer focus other))
                               (select-window focus)
                               (insert "Unrelated input")
                               (when (memq delivery '(hidden cancel successor))
                                 (set-window-buffer window other))
                               (let ((point-before (point))
                                     (text-before (buffer-string))
                                     (owner-point (with-current-buffer owner (point))))
                                 (gnosis-review--model-prepared context fields nil)
                                 (should-not (plist-get context :error))
                                 (when (memq delivery '(hidden cancel successor))
                                   (should-not opened)
                                   (setq retry (plist-get context :display-timer))
                                   (should (timerp retry))
                                   (with-current-buffer owner
                                     (pcase delivery
                                       ('cancel (gnosis-review-model-cancel))
                                       ('successor (setq gnosis-review--model-context successor))))
                                   (set-window-buffer window owner)
                                   ;; Deliver even a cancelled, already queued retry.
                                   (apply (timer--function retry) (timer--args retry)))
                                 (should (eq opened (not (null (memq delivery '(other minibuffer hidden))))))
                                 (when opened (should (eq fields (plist-get context :fields))))
                                 (should (eq (selected-window) focus))
                                 (should (= (point) point-before))
                                 (should (equal (buffer-string) text-before))
                                 (should (= (with-current-buffer owner (point)) owner-point))
                                 (when (eq delivery 'successor)
                                   (should (eq (buffer-local-value 'gnosis-review--model-context owner) successor))))))))
                  (should-error (gnosis-review-model model) :type 'user-error)))
            (when (timerp retry) (cancel-timer retry))
            (when (buffer-live-p owner)
              (with-current-buffer owner (setq gnosis-review--model-context nil))
              (kill-buffer owner))
            (kill-buffer other)))))))

(provide 'gnosis-test-model-performance)
;;; gnosis-test-model-performance.el ends here
