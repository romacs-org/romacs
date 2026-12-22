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

;;; romacs-agent-board-order-tests.el ends here
