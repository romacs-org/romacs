;;; romacs-progress-view-tests.el --- Tests for romacs-progress-view.el  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'romacs-progress-view)

(defvar romacs-progress-state)
(defvar warm-restart-windows-awaited)

(ert-deftest romacs-progress-view-line-shows-a-step-as-it-goes ()
  "A running step: its words, its bar so far and its counts; a done one is
checked and full; a failed one says why, in the failure's face."
  (let ((running (romacs-progress-view--line 'restore '(:status running :done 2 :of 4 :name "init.el") 60))
        (done (romacs-progress-view--line 'agents '(:status done :done 3 :of 3) 60))
        (failed (romacs-progress-view--line 'restore '(:status failed :error "a damaged record") 60)))
    (should (string-match-p "Restoring buffers: init.el" running))
    (should (= (cl-count ?━ running) (/ romacs-progress-view--bar 2)))
    (should (string-suffix-p "2/4" running))
    (should (string-prefix-p "✓ Loading agent sessions" done))
    (should (= (cl-count ?━ done) romacs-progress-view--bar))
    (should (string-prefix-p "✗ " failed))
    (should (string-match-p "a damaged record" failed))
    (should (eq (get-text-property (1- (length failed)) 'face failed) 'romacs-progress-view-failed))))

(ert-deftest romacs-progress-view-line-fits-its-width ()
  "A long name and a long error are cut to the card's width; the bar and
counts stay whole."
  (let* ((name (make-string 200 ?x))
         (running (romacs-progress-view--line 'restore (list :status 'running :done 1 :of 9 :name name) 50))
         (failed (romacs-progress-view--line 'restore (list :status 'failed :error name) 50)))
    (should (<= (string-width running) 50))
    (should (string-suffix-p "1/9" running))
    (should (<= 4 (+ (cl-count ?━ running) (cl-count ?─ running)) romacs-progress-view--bar))
    (should (<= (string-width failed) 50))
    ;; Narrow: the bar gives way first, the counts stay.
    (dolist (width '(24 30 40))
      (let ((line (romacs-progress-view--line 'restore (list :status 'running :done 1 :of 9 :name name) width)))
        (should (<= (string-width line) width))
        (should (string-suffix-p "1/9" line))))
    ;; A failure's long words and long error share the line.
    (dolist (width '(24 50 80))
      (let ((line (romacs-progress-view--line 'restore (list :status 'failed :name name :error name) width)))
        (should (<= (string-width line) width))
        (should (string-match-p "…  x" line))))
    (dotimes (width 6)
      (should (<= (string-width (romacs-progress-view--line 'restore '(:status failed :error "boom") width)) width)))))

(ert-deftest romacs-progress-view-shows-a-slow-step-only ()
  "The card comes up for a step still running after the delay, whether the
launch screen showed it first or not, and then follows it; a step done
by then shows none.  A failure shows at once and is said once."
  (let* ((cards 0) (shown nil) (messages nil) (timers nil)
         (romacs-progress-view--slow-timer nil) (romacs-progress-view--told nil)
         (report (lambda (state &optional on-screen)
                   (setq romacs-progress-state (list (cons 'restore (cons :label (cons "Restoring" state)))))
                   (romacs-progress-view-update on-screen)))
         (elapse (lambda () (let ((due timers)) (setq timers nil) (dolist (timer due) (funcall (nth 2 timer))))))
         (romacs-progress-state nil))
    (cl-letf (((symbol-function 'romacs-progress-view--card) (lambda () (setq shown t) (cl-incf cards)))
              ((symbol-function 'get-buffer-window) (lambda (&rest _) shown))
              ((symbol-function 'display-graphic-p) (lambda (&rest _) t))
              ((symbol-function 'run-at-time) (lambda (&rest args) (push args timers) args))
              ((symbol-function 'cancel-timer) (lambda (timer) (setq timers (delq timer timers))))
              ((symbol-function 'message) (lambda (&rest args) (push (apply #'format args) messages)))
              (noninteractive nil))
      ;; Quick: no card, and none left to come up for the next step.
      (funcall report '(:status running :done 1 :of 3) t)
      (funcall report '(:status running :done 2 :of 3))
      (should (equal (mapcar #'car timers) (list romacs-progress-view-delay)))
      (funcall report '(:status done :done 3 :of 3))
      (should-not timers)
      (should (= cards 0))
      ;; Slow: the card, then each report and the end in it.
      (funcall report '(:status running :done 1 :of 3))
      (should (= cards 0))
      (funcall elapse)
      (should (= cards 1))
      (funcall report '(:status running :done 2 :of 3))
      (funcall report '(:status done :done 3 :of 3))
      (should (= cards 3))
      (should-not messages)
      (setq cards 0 shown nil)
      (funcall report '(:status failed :error "a damaged record"))
      (funcall report '(:status failed :error "a damaged record"))
      (should (= cards 2))
      (should (= (length messages) 1))
      (should (string-match-p "a damaged record" (car messages))))))

;; The card came up under the launch screen and flashed over the layout.
(ert-deftest romacs-progress-view-waits-from-a-restarts-layout-on ()
  "While the launch screen waits for a restart's windows no delay runs;
what is still to come once it goes shows after the delay, a failure at once."
  (let* ((cards 0) (timers nil) (romacs-progress-view--slow-timer nil) (romacs-progress-view--told nil)
         (romacs-progress-state nil) (warm-restart-windows-awaited t)
         (report (lambda (state &optional on-screen)
                   (setq romacs-progress-state (list (cons 'restore (cons :label (cons "Restoring" state)))))
                   (romacs-progress-view-update on-screen))))
    (cl-letf (((symbol-function 'romacs-progress-view--card) (lambda () (cl-incf cards)))
              ((symbol-function 'get-buffer-window) #'ignore)
              ((symbol-function 'display-graphic-p) #'always)
              ((symbol-function 'run-at-time) (lambda (&rest args) (push args timers) args))
              ((symbol-function 'cancel-timer) (lambda (timer) (setq timers (delq timer timers))))
              ((symbol-function 'message) #'ignore)
              (noninteractive nil))
      (funcall report '(:status running :done 0 :of 3) t)
      (should-not timers)
      ;; The screen gave way with nothing new reported.
      (romacs-progress-view-update)
      (should (equal (mapcar #'car timers) (list romacs-progress-view-delay)))
      ;; Laid out, the last buffers come back within the delay.
      (setq warm-restart-windows-awaited nil)
      (funcall report '(:status running :done 2 :of 3))
      (funcall report '(:status done :done 3 :of 3))
      (should-not timers)
      (should (= cards 0))
      (funcall report '(:status failed :error "a damaged record"))
      (should (= cards 1)))))

;; A failed restore was said three times: the warning, the card, a toast.
(ert-deftest romacs-progress-view-leaves-a-warned-failure-to-its-warning ()
  (let* ((cards 0) (shown nil) (hidden 0) (messages nil)
         (romacs-progress-view--slow-timer nil) (romacs-progress-view--told nil) (romacs-progress-state nil)
         (report (lambda (&rest states)
                   (setq romacs-progress-state states)
                   (romacs-progress-view-update))))
    (cl-letf (((symbol-function 'romacs-progress-view--card) (lambda () (setq shown t) (cl-incf cards)))
              ((symbol-function 'romacs-progress-view--hide) (lambda () (setq shown nil) (cl-incf hidden)))
              ((symbol-function 'get-buffer-window) (lambda (&rest _) shown))
              ((symbol-function 'display-graphic-p) #'always)
              ((symbol-function 'run-at-time) #'ignore)
              ((symbol-function 'message) (lambda (&rest args) (push (apply #'format args) messages)))
              (noninteractive nil))
      (funcall report '(restore :status failed :error "a damaged record" :warned t))
      (should (equal (list cards messages) '(0 nil)))
      ;; The card its slow restore had up goes.
      (setq shown t)
      (funcall report '(restore :status failed :error "a damaged record" :warned t))
      (should (equal (list cards hidden shown messages) '(0 1 nil nil)))
      ;; Another step's failure, which nothing else says, keeps its card.
      (funcall report '(restore :status failed :error "a damaged record" :warned t)
               '(agents :status failed :error "no store"))
      (should (equal (mapcar #'car (romacs-progress-view--steps)) '(agents)))
      (should (= cards 1))
      (should (= (length messages) 1))
      (should (string-search "no store" (car messages))))))

(ert-deftest warm-restart-restore-failure-is-warned-and-marked-so ()
  (require 'warm-restart)
  (let ((romacs-progress-state nil) (warnings nil) (warm-restart-last-report nil)
        (warm-restart--steps nil) (warm-restart--operation 'restore) (warm-restart-windows-awaited nil))
    (cl-letf (((symbol-function 'display-warning) (lambda (type text &rest _) (push (cons type text) warnings)))
              ((symbol-function 'warm-restart--log-event) #'ignore))
      (warm-restart--report-later (romacs-checkpoint--image "/tmp/none.image") (float-time) (list :error "a damaged record" :records 2)))
    (should (equal (mapcar #'car warnings) '(warm-restart)))
    (should (string-search "a damaged record" (cdar warnings)))
    (let ((state (alist-get 'restore romacs-progress-state)))
      (should (eq (plist-get state :status) 'failed))
      (should (plist-get state :warned)))))

(ert-deftest romacs-progress-view-shows-only-steps-with-a-state ()
  (let ((romacs-progress-state '((agents :label "Agent sessions 1/2" :status running :done 1 :of 2)
                                 (init :label "Loading your init: org"))))
    (should (equal (mapcar #'car (romacs-progress-view--steps)) '(agents)))))

;; Sol, round 1: a view that fails must not stop the step that reported.
(ert-deftest romacs-progress-view-failing-never-stops-a-step ()
  (skip-unless (fboundp 'romacs-gui-loadup--progress-view))
  (cl-letf (((symbol-function 'romacs-progress-view-update) (lambda (&rest _) (error "Boom"))))
    (should-not (condition-case nil (progn (romacs-gui-loadup--progress-view nil) nil) (error t)))))

(provide 'romacs-progress-view-tests)
;;; romacs-progress-view-tests.el ends here
