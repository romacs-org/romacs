;;; romacs-agent-board-order-tests.el --- Rows that stay put under traffic  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'cl-lib)
(require 'romacs-agent)
(require 'romacs-agent-board)

(defun romacs-agent-board-order-tests--rows (&rest specs)
  "A row for each of SPECS, (ID . KEY)."
  (mapcar (pcase-lambda (`(,id . ,key)) (list :kind 'thread :id id :key key)) specs))

(defun romacs-agent-board-order-tests--ids (rows)
  (mapcar (lambda (row) (plist-get row :id)) rows))

(defmacro romacs-agent-board-order-tests--with (picking &rest body)
  "BODY in a board's buffer at a clock `now', the user PICKING a row.
`drawn' gives the ids drawn for (ID . KEY) specs, sorted as given."
  (declare (indent 1))
  `(with-temp-buffer
     (let ((now 1000.0) (romacs-agent-board-still-seconds 4) (romacs-list-redraw-function #'ignore))
       (cl-letf (((symbol-function 'float-time) (lambda (&optional _) now))
                 ((symbol-function 'romacs-agent-board--picking-p) (lambda () ,picking)))
         (cl-flet ((drawn (&rest specs)
                     (romacs-agent-board-order-tests--ids
                      (romacs-agent-board--in-order (apply #'romacs-agent-board-order-tests--rows specs) 'view))))
           (unwind-protect (progn ,@body) (romacs-agent-board--order-stop)))))))

(ert-deftest romacs-agent-board-order-ignores-who-worked-last ()
  (romacs-agent-board-order-tests--with nil
    (should (equal (drawn '("a" . working) '("b" . working) '("c" . idle)) '("a" "b" "c")))
    (cl-incf now 60)
    ;; b's later work, or a turning to its swarm, moves neither.
    (should (equal (drawn '("b" . working) '("a" . working) '("c" . idle)) '("a" "b" "c")))
    (should (equal (drawn '("b" . working) '("a" . waiting) '("c" . idle)) '("a" "b" "c")))
    (should-not romacs-agent-board--order-timer)))

(ert-deftest romacs-agent-board-order-moves-a-group-change-in-a-while ()
  (romacs-agent-board-order-tests--with nil
    (drawn '("a" . working) '("b" . working) '("c" . idle))
    (cl-incf now 1)
    (should (equal (drawn '("c" . approval) '("a" . working) '("b" . working)) '("a" "b" "c")))
    (should romacs-agent-board--order-timer)
    (cl-incf now 4)
    (should (equal (drawn '("c" . approval) '("a" . working) '("b" . working)) '("c" "a" "b")))
    ;; The next move waits its turn again.
    (cl-incf now 1)
    (should (equal (drawn '("b" . approval) '("c" . approval) '("a" . working)) '("c" "a" "b")))))

(ert-deftest romacs-agent-board-order-never-moves-while-picking ()
  (romacs-agent-board-order-tests--with t
    (drawn '("a" . working) '("b" . idle))
    (cl-incf now 60)
    (should (equal (drawn '("b" . failed) '("a" . working)) '("a" "b")))
    (should romacs-agent-board--order-timer)))

(ert-deftest romacs-agent-board-order-places-new-rows-and-drops-gone-ones ()
  (romacs-agent-board-order-tests--with t
    (drawn '("a" . working) '("b" . working) '("c" . idle))
    (should (equal (drawn '("n0" . approval) '("b" . working) '("n1" . working) '("n2" . working) '("c" . idle) '("n3" . idle))
                   '("n0" "b" "n1" "n2" "c" "n3")))))

(ert-deftest romacs-agent-board-order-sorts-another-view-anew ()
  (romacs-agent-board-order-tests--with t
    (drawn '("a" . working) '("b" . working))
    (should (equal (romacs-agent-board-order-tests--ids
                    (romacs-agent-board--in-order
                     (romacs-agent-board-order-tests--rows '("b" . working) '("a" . working)) 'other))
                   '("b" "a")))))

(ert-deftest romacs-agent-board-order-draws-a-burst-twice ()
  ;; The first change shows at once, the rest of the burst together after.
  (with-temp-buffer
    (let ((now 1000.0) (draws 0) (romacs-agent-board--draw-seconds 0.5))
      (cl-letf (((symbol-function 'float-time) (lambda (&optional _) now))
                ((symbol-function 'romacs-list-windows) (lambda (_) t)))
        (dotimes (_ 20) (romacs-agent-board--draw-paced (lambda () (cl-incf draws))))
        (should (= draws 1))
        (should (timerp romacs-agent-board--draw-timer))
        (cl-incf now 0.5)
        (timer-event-handler romacs-agent-board--draw-timer)
        (should (= draws 2))
        (should-not romacs-agent-board--draw-timer)))))

(ert-deftest romacs-agent-board-order-holds-after-focus-left ()
  (with-temp-buffer
    (romacs-agent-board-mode)
    (let ((romacs-agent-board-still-seconds 4))
      (should-not (romacs-agent-board--picking-p))
      (run-hooks 'pre-command-hook)
      ;; Another buffer's window is selected all along.
      (should (romacs-agent-board--picking-p)))))

(ert-deftest romacs-agent-board-order-wash-follows-its-thread ()
  (with-temp-buffer
    (romacs-agent-board-mode)
    (let ((rows (lambda (&rest ids) (mapcar (lambda (id) (list :id id :kind 'thread)) ids)))
          (inhibit-read-only t) washed)
      (setq-local romacs-list-line-function
                  (lambda (row _) (concat "x " (propertize (plist-get row :id) 'romacs-agent-board-title t) "\nsub")))
      (cl-letf (((symbol-function 'romacs-ui-flash) (lambda (start &rest _) (setq washed start)))
                ((symbol-function 'romacs-animate-buffer) #'always))
        (romacs-list-draw (funcall rows "a" "b" "c") 40)
        (romacs-agent-board--wash "b" 'failed)
        (dolist (ids '(("c" "a" "b") ("b" "a")))
          (romacs-list-draw (apply rows ids) 40 t)
          (romacs-agent-board--show-news nil)
          (should (equal (buffer-substring-no-properties washed (1+ washed)) "b")))
        (romacs-list-draw (funcall rows "a") 40 t)
        (romacs-agent-board--show-news nil)
        (should-not (marker-buffer washed))))))

(ert-deftest romacs-agent-board-order-a-wash-ended-is-looked-for-no-more ()
  (with-temp-buffer
    (romacs-agent-board-mode)
    (let ((inhibit-read-only t) (runs t) (looked 0) washed
          (title-of (symbol-function 'romacs-agent-board--title-of)))
      (setq-local romacs-list-line-function
                  (lambda (row _) (concat "x " (propertize (plist-get row :id) 'romacs-agent-board-title t) "\nsub")))
      (cl-letf (((symbol-function 'romacs-ui-flash) (lambda (start &rest _) (setq washed start) 'flash))
                ((symbol-function 'romacs-animate-buffer) (lambda (id) (and runs (eq id 'flash)))))
        (romacs-list-draw '((:id "a" :kind thread)) 40)
        (romacs-agent-board--wash "a" 'failed)
        (cl-letf (((symbol-function 'romacs-agent-board--title-of)
                   (lambda (id) (cl-incf looked) (funcall title-of id))))
          (romacs-agent-board--show-news nil)
          (should (= looked 1))
          (setq runs nil)
          (dotimes (_ 3) (romacs-agent-board--show-news nil))
          (should (= looked 1))
          (should-not romacs-agent-board--washed)
          (should-not (marker-buffer washed)))))))

;;; romacs-agent-board-order-tests.el ends here
