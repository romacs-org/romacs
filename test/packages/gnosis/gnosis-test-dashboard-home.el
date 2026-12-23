;;; gnosis-test-dashboard-home.el --- Dashboard home and weak notes -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:

;; The home sections, their keys and the weak notes view.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'gnosis-test-helpers)
(require 'gnosis-dashboard)
(require 'gnosis-weak)

(defun gnosis-test-dashboard-home--weak-node (&optional node)
  "Index NODE, \"valves\" by default, with one thema that failed three times."
  (setq node (or node "valves"))
  (gnosis--insert-into 'nodes (list (vector node "notes.org" (capitalize node) "1" nil nil nil)))
  (let ((id (gnosis-test--add-basic-thema "Which valve fails?" "mitral"))
        (clock 1700000000000000))
    (pcase-dolist (`(,outcome . ,ago) '((failure . 40) (failure . 30) (failure . 20)
                                        (success . 19)))
      (setq clock (+ clock 1000000))
      (gnosis-scheduler-accept-review (gnosis-scheduler-event-id) id outcome clock
                                      (gnosis--date-to-int (gnosis-date (- ago)))))
    (gnosis--insert-into 'thema-links `([,id ,node]))
    id))

(defun gnosis-test-dashboard-home--sections ()
  "Insert the dashboard's sections into the current buffer."
  (funcall gnosis-dashboard-module-header)
  (cl-letf (((symbol-function 'gnosis-inbox-count) (lambda () 2)))
    (gnosis-dashboard--insert-modules (cdr gnosis-dashboard-modules))))

(ert-deftest gnosis-test-dashboard-home-sections-own-lines ()
  "Each statistic of the home stands on a line of its own."
  (gnosis-test-with-db
    (gnosis-test-dashboard-home--weak-node)
    (with-temp-buffer
      (gnosis-test-dashboard-home--sections)
      (let ((lines (mapcar #'string-trim (split-string (buffer-string) "\n"))))
        (dolist (line '("Studied today: 0 attempts" "Scheduled: 0 (New: 0) · Practice: 0"
                        "Due themata: 1 (Overdue: 1)" "Review streak: 0 days"
                        "Inbox drafts: 2 · Weak notes: 1"))
          (should (member line lines)))))))

(ert-deftest gnosis-test-dashboard-home-keys-and-menu ()
  "The home opens its menu when asked, or by itself if the user set that."
  (gnosis-test-with-db
    (let ((gnosis-dashboard-buffer-name " *gnosis-home-menu*")
          (gnosis-dashboard-timer-delay 60)
          popups)
      (unwind-protect
          (save-window-excursion
            (cl-letf (((symbol-function 'keymap-popup) (lambda (map) (push map popups))))
              (call-interactively #'gnosis-dashboard)
              (should-not popups)
              (let ((gnosis-dashboard-show-menu t))
                (call-interactively #'gnosis-dashboard))
              (should (equal (list gnosis-dashboard-mode-map) popups))
              (with-current-buffer gnosis-dashboard-buffer-name
                (call-interactively (key-binding (kbd "?"))))
              (should (= 2 (length popups)))))
        (when-let* ((buffer (get-buffer gnosis-dashboard-buffer-name)))
          (with-current-buffer buffer (gnosis-dashboard--cancel-load))
          (kill-buffer buffer))))))

(ert-deftest gnosis-test-dashboard-home-hints-read-live-keys ()
  "The key hints follow the dashboard's map, submenus included."
  (with-temp-buffer
    (funcall gnosis-dashboard-module-keys)
    (dolist (hint '("r review" "t themata" "n nodes" "i inbox" "W weak" "? menu"))
      (should (string-search hint (buffer-string)))))
  (let ((gnosis-dashboard-mode-map (copy-keymap gnosis-dashboard-mode-map)))
    (keymap-unset gnosis-dashboard-mode-map "W" t)
    (keymap-set gnosis-dashboard-mode-map "j" #'gnosis-dashboard-output-weak)
    (with-temp-buffer
      (funcall gnosis-dashboard-module-keys)
      (should (string-search "j weak" (buffer-string)))
      (should-not (string-search "W weak" (buffer-string))))))

(ert-deftest gnosis-test-dashboard-home-weak-view ()
  "The weak view lists weak notes, refreshes in place and returns home."
  (gnosis-test-with-db
    (gnosis-test-dashboard-home--weak-node)
    (gnosis--insert-into 'nodes '(["calm" "calm.org" "Calm" "1" nil nil nil]))
    (let ((gnosis-dashboard-buffer-name " *gnosis-home-weak*")
          (gnosis-dashboard--history nil))
      (unwind-protect
          (save-window-excursion
            (gnosis-dashboard-output-weak)
            (should (eq major-mode 'gnosis-dashboard-weak-mode))
            (should (equal '("valves") gnosis-dashboard-weak-current-ids))
            (goto-char (point-min))
            (let ((entry (tabulated-list-get-entry)))
              (should (equal "Valves" (aref entry 0)))
              (should (equal "1" (aref entry 1)))
              (should (equal "Which valve fails?" (aref entry 4))))
            (revert-buffer nil t)
            (should (equal '("valves") gnosis-dashboard-weak-current-ids))
            (should (eq 'gnosis-dashboard-weak-practice (key-binding "p")))
            (cl-letf (((symbol-function 'keymap-popup) #'ignore))
              (call-interactively (key-binding "q")))
            (should (eq major-mode 'gnosis-dashboard-mode)))
        (when-let* ((buffer (get-buffer gnosis-dashboard-buffer-name)))
          (with-current-buffer buffer (gnosis-dashboard--cancel-load))
          (kill-buffer buffer))))))

(ert-deftest gnosis-test-dashboard-home-weak-view-launches-batches ()
  "Practise and review start the weak themata of the note at point, or of
the marked notes instead."
  (gnosis-test-with-db
    (let ((id (gnosis-test-dashboard-home--weak-node))
          (gnosis-dashboard-buffer-name " *gnosis-home-weak-batch*")
          (gnosis-dashboard--history nil)
          launched)
      (gnosis-update 'scheduler-state `(= due-day ,(gnosis--date-to-int (gnosis-date 1)))
                     `(= thema-id ,id))
      (unwind-protect
          (save-window-excursion
            (gnosis-dashboard-output-weak)
            (goto-char (point-min))
            (cl-letf (((symbol-function 'gnosis-review-loop)
                       (lambda (ids mode &rest _) (push (list ids mode) launched)))
                      ((symbol-function 'y-or-n-p) (lambda (_) t)))
              (call-interactively (key-binding "p"))
              (should (equal (list (list id) 'practice) (car launched)))
              ;; Not due until tomorrow: review has nothing to start.
              (call-interactively (key-binding "r"))
              (should (= 1 (length launched)))
              (gnosis-update 'scheduler-state `(= due-day ,(gnosis--today-int))
                             `(= thema-id ,id))
              (call-interactively (key-binding "r"))
              (should (equal (list (list id) 'due) (car launched)))
              (let ((marked (gnosis-test-dashboard-home--weak-node "joints")))
                (gnosis-update 'scheduler-state `(= due-day ,(gnosis--today-int))
                               `(= thema-id ,marked))
                (call-interactively (key-binding "g"))
                (gnosis-dashboard--goto-id "joints")
                (call-interactively (key-binding "m"))
                (gnosis-dashboard--goto-id "valves")
                (dolist (batch '(("p" practice) ("r" due)))
                  (call-interactively (key-binding (car batch)))
                  (should (equal (cons (list marked) (cdr batch)) (car launched)))))))
        (when-let* ((buffer (get-buffer gnosis-dashboard-buffer-name)))
          (kill-buffer buffer))))))

(provide 'gnosis-test-dashboard-home)
;;; gnosis-test-dashboard-home.el ends here
