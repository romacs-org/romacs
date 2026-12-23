;;; gnosis-test-review-active-owner.el --- Active review lifetime tests -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; Native file association retires input, pending answers and preparation.

;;; Code:
(require 'ert)
(require 'gnosis-review-test-support)
(require 'gnosis-model-test-support)
(require 'gnosis-image-test-support)

;; Keep this native hook binding dynamic before the mode is loaded lazily.
(defvar display-line-numbers-mode-hook)

(defun gnosis-test-active-owner--model (repurpose failure &optional cancel-delivery)
  "Deliver model FAILURE after REPURPOSE, or during CANCEL-DELIVERY."
  (gnosis-test-with-db
    (save-window-excursion
      (let* ((model (gnosis-test-model--add))
             (gnosis-review-buffer-name "*gnosis-active-owner-test*")
             (owner (gnosis-review--setup-buffer (list model) 'practice))
             (row (car (gnosis-review--answer-thema model)))
             (fields (gnosis-model-fields (nth 0 row) (nth 2 row) (nth 3 row)))
             (before (gnosis-test-content--evidence))
             context callback opened successor-map)
        (unwind-protect
            (progn
              (switch-to-buffer owner)
              (cl-letf (((symbol-function 'gnosis-model-prepare)
                         (lambda (_kind _hypothesis _answer done)
                           (setq callback done) 'job))
                        ((symbol-function 'gnosis-model-cancel-preparation)
                         (lambda (_job)
                           (when (and callback cancel-delivery)
                             (funcall callback fields failure))))
                        ((symbol-function 'gnosis-model--canvas-size) (lambda () 256))
                        ((symbol-function 'gnosis-model-open)
                         (lambda (&rest _)
                           (setq opened t)
                           (insert "Attached model")
                           (setq-local canvas-3d--process nil canvas-3d--image nil
                                       canvas-3d-mode-map (make-sparse-keymap))))
                        ((symbol-function 'recursive-edit)
                         (lambda ()
                           (setq context gnosis-review--model-context)
                           (when repurpose
                             (gnosis-test-active-owner--repurpose (eq repurpose 'detach))
                             (setq successor-map (current-local-map)))
                           (unless cancel-delivery
                             (funcall callback fields failure)
                             (funcall callback fields failure))
                           (when (and (not repurpose) (not cancel-delivery))
                             (if failure
                                 (should (equal failure (plist-get context :error)))
                               (should opened)
                               (should (eq (key-binding (kbd "RET")) #'gnosis-review-model-submit)))))))
                (should-error (gnosis-review-model model) :type 'user-error))
              (when (or repurpose cancel-delivery)
                (should-not opened)
                (should-not (plist-get context :fields))
                (should-not (plist-get context :error)))
              (when repurpose
                (should (eq successor-map (current-local-map)))
                (should (equal "Successor header" header-line-format))
                (should (equal "Successor unsaved text" (buffer-string)))
                (funcall callback fields failure)
                (should (equal "Successor unsaved text" (buffer-string))))
              (should (equal before (gnosis-test-content--evidence))))
          (when (buffer-live-p owner)
            (with-current-buffer owner (set-buffer-modified-p nil))
            (kill-buffer owner)))))))

(ert-deftest gnosis-active-owner-preparation-positive ()
  "Same-owner success installs native submit keys; failure reports normally."
  (dolist (failure '(nil "Preparation failure"))
    (gnosis-test-active-owner--model nil failure)))

(ert-deftest gnosis-active-owner-preparation-cancel-reentrancy ()
  "Cleanup retires preparation before invoking a reentrant cancellation."
  (dolist (repurpose '(nil associated detach))
    (dolist (failure '(nil "Cancellation callback"))
      (gnosis-test-active-owner--model repurpose failure t))))

(ert-deftest gnosis-active-owner-lookahead-retirement ()
  "Retire speculative work before reentrant delivery, including detach."
  (dolist (detach '(nil t))
    (gnosis-test-with-db
      (gnosis-test-content--add "basic")
      (let* ((model (gnosis-test-model--add))
             (gnosis-review-buffer-name "*gnosis-active-owner-test*")
             (owner (gnosis-review--setup-buffer (list 222 model) 'practice)))
        (unwind-protect
            (with-current-buffer owner
              (let ((gnosis-review--running
                     (gnosis-review-state-session-id gnosis-review--state))
                    slot callback)
                (cl-letf (((symbol-function 'gnosis-model-prepare)
                           (lambda (_kind _hypothesis _answer done)
                             (setq callback done) nil))
                          ((symbol-function 'gnosis-model-cancel-preparation)
                           (lambda (_job)
                             (should-not gnosis-review--state)
                             (funcall callback '(:stale t) nil))))
                  (gnosis-review--lookahead-start)
                  (setq slot gnosis-review--lookahead)
                  (should slot)
                  (gnosis-test-active-owner--repurpose detach)
                  (should-not gnosis-review--lookahead)
                  (funcall callback '(:stale t) nil)
                  (funcall callback nil "late failure")
                  (should-not (plist-get slot :fields))
                  (should (equal "Successor unsaved text" (buffer-string))))))
          (with-current-buffer owner (set-buffer-modified-p nil))
          (kill-buffer owner))))))

(ert-deftest gnosis-active-owner-cancel-captures-foreground ()
  "Lookahead cancellation cannot redirect cancellation into a successor."
  (dolist (command '(gnosis-review-model-cancel gnosis-review--retire-buffer))
    (with-temp-buffer
      (let* ((old (list :buffer (current-buffer) :cancelled nil
                        :preparation 'old :depth 0))
             (successor (list :buffer (current-buffer) :cancelled nil
                              :preparation 'successor :depth 0))
             cancelled)
        (setq-local gnosis-review--model-context old
                    gnosis-review--lookahead (list :job 'lookahead))
        (cl-letf (((symbol-function 'gnosis-model-cancel-preparation)
                   (lambda (job)
                     (push job cancelled)
                     (when (eq job 'lookahead)
                       (should (plist-get old :cancelled))
                       (setq gnosis-review--model-context successor)))))
          (funcall command)
          (should-not (plist-get successor :cancelled))
          (should-not (memq 'successor cancelled)))))))

(ert-deftest gnosis-active-owner-preparation-retired-before-return ()
  "A preparation handle returned after retirement is cancelled, not orphaned."
  (dolist (foreground '(nil t))
    (gnosis-test-with-db
      (let* ((model (gnosis-test-model--add))
             (gnosis-review-buffer-name "*gnosis-active-owner-test*")
             (owner (gnosis-review--setup-buffer
                     (if foreground (list model) (list model model)) 'practice))
             (job (list :cancelled nil))
             entered)
        (unwind-protect
            (with-current-buffer owner
              (let ((gnosis-review--running
                     (gnosis-review-state-session-id gnosis-review--state)))
                (cl-letf (((symbol-function 'gnosis-model-prepare)
                           (lambda (&rest _)
                             (gnosis-test-active-owner--repurpose t)
                             job))
                          ((symbol-function 'recursive-edit)
                           (lambda () (setq entered t))))
                  (if foreground
                      (should-error (gnosis-review-model model) :type 'user-error)
                    (gnosis-review--lookahead-start))
                  (should (plist-get job :cancelled))
                  (should-not entered)
                  (should-not gnosis-review--lookahead)
                  (should (equal "Successor unsaved text" (buffer-string))))))
          (with-current-buffer owner (set-buffer-modified-p nil))
          (kill-buffer owner))))))

(defun gnosis-test-active-owner--setup-replacement (replacement cancellation)
  "Replace setup's owner with REPLACEMENT, optionally during CANCELLATION."
  (dolist (mode '(due practice))
    (dolist (public '(nil t))
      (gnosis-test-with-db
        (gnosis-test-content--add "basic")
        ;; Keep real accepted evidence and a separate unfinished checkpoint.
        (with-temp-buffer
          (gnosis-mode)
          (gnosis-test-content--state mode)
          (let ((answer (gnosis-test-content--answer "basic")))
            (gnosis-review-result 222 (car answer) (cdr answer)))
          (gnosis-test-content--state mode))
        (let* ((gnosis-review-buffer-name "*gnosis-setup-replacement-test*")
               (before (gnosis-test-content--evidence))
               (owner (if cancellation
                          (gnosis-review--setup-buffer '(222) mode)
                        (get-buffer-create gnosis-review-buffer-name)))
               (successor owner)
               (successor-map (make-sparse-keymap))
               successor-state
               (replace
                (lambda (&rest _)
                  (pcase replacement
                    ('mode (fundamental-mode))
                    ('roundtrip
                     (fundamental-mode)
                     (let ((gnosis-mode-hook nil)) (gnosis-mode)))
                    ('reenter
                     (gnosis-review--setup-buffer '(222) mode)
                     (setq successor-state gnosis-review--state))
                    ('kill
                     (kill-buffer owner)
                     (setq successor (get-buffer-create gnosis-review-buffer-name))
                     (set-buffer successor)))
                  (erase-buffer)
                  (insert "Successor draft")
                  (setq-local header-line-format "Successor header")
                  (use-local-map successor-map))))
          (unwind-protect
              (let ((gnosis-mode-hook (unless cancellation (list replace))))
                (when cancellation
                  (with-current-buffer owner
                    (setq gnosis-review--lookahead (list :job 'old))))
                (cl-letf (((symbol-function 'gnosis-model-cancel-preparation) replace)
                          ((symbol-function 'gnosis--read-string-with-input-method)
                           (lambda (&rest _) "old"))
                          ((symbol-function 'gnosis-review--read-action) (lambda (&rest _) ?n)))
                  (should-error
                   (if public
                       (gnosis-review-loop '(222) mode)
                     (gnosis-review--setup-buffer '(222) mode))
                   :type 'user-error))
                (should (equal before (gnosis-test-content--evidence)))
                (with-current-buffer successor
                  (should (eq successor-state gnosis-review--state))
                  (should (equal "Successor draft" (buffer-string)))
                  (should (equal "Successor header" header-line-format))
                  (should (eq successor-map (current-local-map)))))
            (dolist (buffer (delete-dups (list owner successor)))
              (when (buffer-live-p buffer)
                (with-current-buffer buffer (set-buffer-modified-p nil))
                (kill-buffer buffer)))))))))

(ert-deftest gnosis-active-owner-setup-native-kill-cancellation ()
  "Killing setup's owner during cancellation cannot write a new buffer."
  (gnosis-test-active-owner--setup-replacement 'kill t))

(defun gnosis-test-active-owner--replace (kind)
  "Replace the current encounter with a successor of KIND."
  (pcase kind
    ('mode (fundamental-mode))
    ('roundtrip (fundamental-mode) (gnosis-mode))
    ('reenter (gnosis-review--setup-buffer '(222)))
    ('detach
     (set-visited-file-name (expand-file-name "successor.org" gnosis-dir) t)
     (set-visited-file-name nil t)))
  (erase-buffer)
  (insert "Successor draft")
  (setq-local header-line-format "Successor header")
  (use-local-map (make-sparse-keymap)))

(ert-deftest gnosis-active-owner-setup-minor-mode-body ()
  "Both native mode-body hooks must preserve successors and old evidence."
  (dolist (mode '(due practice))
    (dolist (hook '(read-only-mode-hook display-line-numbers-mode-hook))
      (dolist (kind '(mode roundtrip detach reenter))
        (gnosis-test-with-db
          (gnosis-test-active-owner--seed mode)
          (let* ((gnosis-review-buffer-name "*gnosis-body-owner-test*")
                 (owner (get-buffer-create gnosis-review-buffer-name))
                 (before (gnosis-test-content--evidence))
                 successor-map successor-state called)
            (unwind-protect
                (cl-progv (list hook)
                    (list (list (lambda ()
                                  (unless called
                                    (setq called t)
                                    (gnosis-test-active-owner--replace kind)
                                    (setq-local gnosis-center-content 'successor
                                                display-line-numbers 'relative)
                                    (setq successor-state gnosis-review--state
                                          successor-map (current-local-map))))))
                  (cl-letf (((symbol-function 'gnosis--read-string-with-input-method)
                             (lambda (&rest _) "old"))
                            ((symbol-function 'gnosis-review--read-action) (lambda (&rest _) ?n)))
                    (should-error (gnosis-review-loop '(222) mode) :type 'user-error))
                  (should called)
                  (should (equal before (gnosis-test-content--evidence)))
                  (with-current-buffer owner
                    (should (eq successor-state gnosis-review--state))
                    (should (eq gnosis-center-content 'successor))
                    (should (eq display-line-numbers 'relative))
                    (should (equal "Successor draft" (buffer-string)))
                    (should (equal "Successor header" header-line-format))
                    (should (eq successor-map (current-local-map)))))
              (with-current-buffer owner (set-buffer-modified-p nil))
              (kill-buffer owner))))))))

(ert-deftest gnosis-active-owner-standalone-display-destination ()
  "Standalone renderers retain their configured destination contract."
  (let* ((buffer (generate-new-buffer "*gnosis-standalone-display*"))
         (gnosis-review-buffer-name (buffer-name buffer)))
    (unwind-protect
        (with-temp-buffer
          (gnosis-display-keimenon "Standalone question")
          (gnosis-display-basic-answer "Standalone answer" t "")
          (gnosis-display-next-review nil t)
          (should (zerop (buffer-size)))
          (with-current-buffer buffer
            (should (string-match-p "Standalone question" (buffer-string)))
            (should (string-match-p "Standalone answer" (buffer-string)))
            (should (string-match-p "Practice: schedule unchanged" (buffer-string)))))
      (kill-buffer buffer))))

(ert-deftest gnosis-active-owner-standalone-image-navigation ()
  "Standalone image display keeps the original destination through renaming."
  (gnosis-test-with-db
    (save-window-excursion
      (let* ((image (gnosis-test-image--file))
             (owner (generate-new-buffer "*gnosis-standalone-image*"))
             (gnosis-review-buffer-name (buffer-name owner))
             draft map)
        (unwind-protect
            (let ((find-file-hook
                   (cons (lambda ()
                           (when (equal buffer-file-name image)
                             (with-current-buffer owner
                               (setq draft (gnosis-test-active-owner--rename)
                                     map (with-current-buffer draft (current-local-map))))))
                         find-file-hook)))
              (gnosis-display-image (format "[file:%s]" image))
              (should (eq (current-buffer) owner))
              (gnosis-test-active-owner--draft-unchanged draft map))
          (dolist (buffer (list owner draft (get-file-buffer image)))
            (when (buffer-live-p buffer) (kill-buffer buffer))))))))

(provide 'gnosis-test-review-active-owner)
;;; gnosis-test-review-active-owner.el ends here
