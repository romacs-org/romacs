;;; romacs-agent-board-order-tests.el --- Rows that stay put under traffic  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'cl-lib)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-agent-test-state))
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
       (cl-letf (((symbol-function 'romacs-agent-board--picking-p) (lambda (_) ,picking)))
         (cl-flet ((drawn (&rest specs)
                     (romacs-agent-board-order-tests--ids
                      (romacs-agent-board--in-order (apply #'romacs-agent-board-order-tests--rows specs) 'view now))))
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
                     (romacs-agent-board-order-tests--rows '("b" . working) '("a" . working)) 'other now))
                   '("b" "a")))))

(ert-deftest romacs-agent-board-order-moves-once-the-hold-is-over ()
  "Rows hold for all of the time after a move, and after a key, and no longer."
  (with-temp-buffer
    (let ((romacs-agent-board-still-seconds 4))
      (pcase-dolist (`(,moved-at ,key-at ,may)
                     '((996.0 0 t) (996.5 0 nil) (0 996.0 t) (0 996.5 nil)
                       ;; A key may come while the draw is on its way.
                       (0 1000.5 nil)))
        (ert-info ((format "moved at %s, key at %s" moved-at key-at))
          (setq romacs-agent-board--key-at key-at)
          (should (eq may (and (romacs-agent-board--may-move-p moved-at 1000.0) t)))))
      (let ((romacs-agent-board-still-seconds 0))
        (should (romacs-agent-board--may-move-p 1000.0 1000.0))))))

(ert-deftest romacs-agent-board-order-is-decided-from-values ()
  "A move not allowed yet keeps the order and its time, and asks for a retry."
  (let* ((order (list 'view 1000.0 '(("a" . "/p/") ("b" . "/p/")) "/p/"))
         (decide (lambda (may)
                   (pcase-let ((`(,shown ,next ,retry)
                                (romacs-agent-board--ordered
                                 order '((:id "b" :key approval :cwd "/p/") (:id "a" :key working :cwd "/p/"))
                                 'view 1004.0 may)))
                     (list (romacs-agent-board-order-tests--ids shown) next (and retry t))))))
    (should (equal '(("a" "b") (view 1000.0 (("a" . "/p/") ("b" . "/p/")) "/p/") t) (funcall decide nil)))
    (should (equal '(("b" "a") (view 1004.0 (("b" . needs) ("a" . "/p/")) needs "/p/") nil) (funcall decide t)))
    (should (equal '(view 1000.0 (("a" . "/p/") ("b" . "/p/")) "/p/") order))))

(defun romacs-agent-board-order-tests--thread (id key done &optional return-at)
  "A row of the thread ID at KEY whose turn DONE ended, due at RETURN-AT."
  (list :kind 'thread :id id :key key :age "now" :return-at return-at
        :summary (romacs-agent-summary--make :id id :done-seq done :input-seq 1)))

(ert-deftest romacs-agent-board-order-returns-a-finish-when-it-is-due ()
  "A finish keeps the time it got first, a newer one gets its own, and the
earliest is the one to wait for."
  (let* ((romacs-agent-board--return-seconds 2)
         (draw (lambda (now &rest threads)
                 "The earliest due at NOW and each of THREADS, (ID DONE BEFORE-DONE BEFORE-AT), as drawn."
                 (let ((rows (mapcar (pcase-lambda (`(,id ,done . ,_))
                                       (romacs-agent-board-order-tests--thread id 'completed done))
                                     threads))
                       (previous (romacs-agent-board--states-of
                                  (mapcar (pcase-lambda (`(,id ,_ ,done ,at))
                                            (romacs-agent-board-order-tests--thread id 'working done at))
                                          threads))))
                   (cons (romacs-agent-board--hold-returns rows previous now)
                         (mapcar (lambda (row) (list (plist-get row :key) (plist-get row :age) (plist-get row :return-at))) rows))))))
    (should (equal '(1002.0 (working nil 1002.0)) (funcall draw 1000.0 '("a" 3 1 nil))))
    (should (equal '(1002.0 (working nil 1002.0)) (funcall draw 1001.5 '("a" 3 3 1002.0))))
    (should (equal '(nil (completed "now" nil)) (funcall draw 1002.0 '("a" 3 3 1002.0))))
    (should (equal '(1003.5 (working nil 1003.5)) (funcall draw 1001.5 '("a" 5 3 1002.0))))
    (let ((old '("a" 3 3 1002.0)) (new '("b" 3 1 nil)))
      (should (equal 1002.0 (car (funcall draw 1001.0 old new))))
      (should (equal 1002.0 (car (funcall draw 1001.0 new old)))))))

(defmacro romacs-agent-board-order-tests--with-board (sessions &rest body)
  "BODY in a shown board of SESSIONS, summaries, at a clock `now' that a
listing takes `listing-seconds' of and each look at it `tick'."
  (declare (indent 1))
  `(save-window-excursion
     (with-temp-buffer
       (let* ((romacs-agent-board--name (buffer-name)) (romacs-agent-board-still-seconds 4)
              (romacs-agent-board--return-seconds 2) (romacs-agent-board--draw-seconds 0) (romacs-agent-board-flash nil)
              (real-time (symbol-function 'float-time)) (now 10000.0) (listing-seconds 0) (tick 0))
         (cl-letf (((symbol-function 'float-time)
                    (lambda (&optional time) (if time (funcall real-time time) (prog1 now (cl-incf now tick)))))
                   ((symbol-function 'current-idle-time) #'ignore)
                   ;; SMELL(test-stub): stands for the store, whose slow read the clock must pass in
                   ((symbol-function 'romacs-agent-board--list)
                    (lambda (&rest _) (cl-incf now listing-seconds) (romacs-agent-board--prepare ,sessions nil))))
           (switch-to-buffer (current-buffer))
           (romacs-agent-board-mode)
           (unwind-protect (progn ,@body) (romacs-agent-board--order-stop)))))))

(defun romacs-agent-board-order-tests--summary (id key &optional done time)
  "The summary of a session ID whose state is KEY, its turn DONE ended at TIME."
  (romacs-agent-summary--make :id id :title id :harness 'claude :cwd "/p/alpha/" :last-time (or time 9000)
                              :state (if (eq key 'working) 'running 'idle) :state-key key :failed (eq key 'failed)
                              :input-seq 1 :done-seq done :seen-seq 0))

(defun romacs-agent-board-order-tests--needs ()
  "The ids of the threads shown in Needs you."
  (cl-loop for row in (romacs-list-shown-rows)
           when (and (eq (plist-get row :kind) 'thread) (eq (plist-get row :section) 'needs)) collect (plist-get row :id)))

(ert-deftest romacs-agent-board-order-holds-the-drawn-board-while-keys-come ()
  "One timer waits out the keys pressed in a board, then draws what moved."
  (let ((sessions (list (romacs-agent-board-order-tests--summary "a" 'working)
                        (romacs-agent-board-order-tests--summary "b" 'working))))
    (romacs-agent-board-order-tests--with-board sessions
      (romacs-agent-board--redraw t)
      (should-not (romacs-agent-board-order-tests--needs))
      (cl-incf now 60)
      (run-hooks 'pre-command-hook)
      (setq sessions (list (car sessions) (romacs-agent-board-order-tests--summary "b" 'failed 3)))
      (romacs-agent-board--redraw t)
      (should-not (romacs-agent-board-order-tests--needs))
      (let ((timer romacs-agent-board--order-timer))
        (should (timerp timer))
        (cl-incf now 2)
        (run-hooks 'pre-command-hook)
        (romacs-agent-board--redraw t)
        (should (eq timer romacs-agent-board--order-timer))
        ;; The second key holds the rows past the first wait.
        (cl-incf now 2)
        (timer-event-handler timer)
        (should-not (romacs-agent-board-order-tests--needs))
        (should (timerp romacs-agent-board--order-timer))
        (should-not (eq timer romacs-agent-board--order-timer)))
      (cl-incf now 2)
      (timer-event-handler romacs-agent-board--order-timer)
      (should (equal '("b") (romacs-agent-board-order-tests--needs)))
      (should-not romacs-agent-board--order-timer))))

(ert-deftest romacs-agent-board-order-draws-as-of-one-time-after-listing ()
  "Ages, a finish's hold and a move are all as of one time, once listed."
  (let ((sessions (list (romacs-agent-board-order-tests--summary "ends" 'working)
                        (romacs-agent-board-order-tests--summary "asks" 'working)
                        (romacs-agent-board-order-tests--summary "old" 'idle nil 10030))))
    (romacs-agent-board-order-tests--with-board sessions
      (romacs-agent-board--redraw t)
      (cl-incf now 60)
      (setq sessions (list (romacs-agent-board-order-tests--summary "ends" 'completed 3)
                           (romacs-agent-board-order-tests--summary "asks" 'failed 3)
                           (nth 2 sessions))
            listing-seconds 30 tick 0.25)
      (let ((listed (+ now 30)))
        (romacs-agent-board--redraw t)
        (let ((moved-at (nth 1 romacs-agent-board--order))
              (drawn (lambda (id field) (plist-get (gethash id romacs-agent-board--states) field))))
          (should (equal '("asks") (romacs-agent-board-order-tests--needs)))
          (should (<= listed moved-at (+ listed 0.25)))
          ;; A minute old only once the listing is done.
          (should (equal "1m" (funcall drawn "old" :age)))
          (should (equal (+ moved-at 2) (funcall drawn "ends" :return-at))))
        (should (timerp romacs-agent-board--return-timer))))))

(ert-deftest romacs-agent-board-order-draws-a-burst-twice ()
  ;; The first change shows at once, the rest of the burst together after.
  (with-temp-buffer
    (let ((now 1000.0) (draws 0) (romacs-agent-board--draw-seconds 0.5))
      (cl-letf (((symbol-function 'float-time) (lambda (&optional _) now))
                ((symbol-function 'romacs-list-windows) (lambda (_) t)))
        (setq-local romacs-list-redraw-function (lambda () (cl-incf draws)))
        (dotimes (_ 20) (romacs-agent-board--draw-paced))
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
      (should-not (romacs-agent-board--picking-p (float-time)))
      (run-hooks 'pre-command-hook)
      ;; Another buffer's window is selected all along.
      (should (romacs-agent-board--picking-p (float-time))))))

(ert-deftest romacs-agent-board-order-wash-follows-its-thread ()
  "Each draw lights the thread's card where it is now, as from its start:
no longer than the light lasts, and not one that shows no more."
  (with-temp-buffer
    (romacs-agent-board-mode)
    (let* ((now 1000) (inhibit-read-only t)
           (lit (lambda () (when-let* ((light (car romacs-agent-board--washed)))
                             (buffer-substring-no-properties (overlay-start light) (overlay-end light)))))
           (draw (lambda (&rest ids)
                   (romacs-list-draw (mapcar (lambda (id) (list :id id :kind 'thread)) ids) 40 t)
                   (romacs-agent-board--show-news nil)
                   (funcall lit))))
      (setq-local romacs-list-line-function (lambda (row _) (concat (plist-get row :id) "\nsub")))
      (cl-letf (((symbol-function 'romacs-animate-motion-p) #'always)
                ((symbol-function 'romacs-motion-now) (lambda () now)))
        (romacs-list-draw '((:id "a" :kind thread) (:id "b" :kind thread)) 40)
        (romacs-agent-board--wash "b" 'romacs-ui-flash now)
        (should (equal (funcall lit) "b\nsub"))
        (setq now 1900)
        (should (equal (funcall draw "c" "b" "a") "b\nsub"))
        (should (= (overlay-get (car romacs-agent-board--washed) 'romacs-glow-end) 2200))
        (should (= (length (seq-filter (lambda (o) (overlay-get o 'romacs-glow-end)) (overlays-in 1 (point-max)))) 1))
        ;; A clone's draw must not put this board's light out.
        (let ((light (car romacs-agent-board--washed)) (clone (clone-indirect-buffer " board-clone" nil)))
          (unwind-protect
              (progn (with-current-buffer clone
                       (let ((inhibit-read-only t)) (romacs-agent-board--show-news nil))
                       (should-not romacs-agent-board--washed))
                     (should (overlay-buffer light)))
            (kill-buffer clone)))
        (setq now 2300)
        (should-not (funcall draw "b" "a"))
        (romacs-agent-board--wash "b" 'romacs-ui-flash now)
        (should-not (funcall draw "a"))
        (should-not romacs-agent-board--washed)))))

;;; romacs-agent-board-order-tests.el ends here
