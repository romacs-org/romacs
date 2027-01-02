;;; romacs-agent-board-desktop-tests.el --- The agent board across a restart  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'cl-lib)
(require 'warm-restart)
(require 'romacs-desktop-view)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-agent-board-store-tests))

(defmacro romacs-agent-board-desktop-tests--with (&rest body)
  "BODY with the board of `romacs-agent-board-store-tests--with', drawn,
the store having answered `stored' rows of ids s0 to s3; `listed' counts
the readings of sessions and transcripts."
  (declare (indent 0) (debug t))
  `(romacs-agent-board-store-tests--with
     (let ((warm-restart-activate-functions nil) (listed 0))
       (rename-buffer "*board under test*" t)
       (setq romacs-agent-board--name (buffer-name)
             stored (mapcar (lambda (i) (romacs-agent-board-store-tests--row (format "s%d" i) (- 1e9 i))) '(0 1 2 3)))
       (cl-letf* ((window (symbol-function 'romacs-agent-summary-window))
                  ((symbol-function 'romacs-agent-summary-window)
                   (lambda (&rest args) (cl-incf listed) (apply window args)))
                  ((symbol-function 'romacs-agent-history-list) (lambda () (cl-incf listed))))
         (romacs-agent-board--show)
         (romacs-agent-board-store-tests--after-paint)
         (unwind-protect (progn ,@body)
           (when-let* ((board (get-buffer romacs-agent-board--name))) (kill-buffer board)))))))

(defun romacs-agent-board-desktop-tests--record (buffer)
  "BUFFER's session record."
  (let ((entry (seq-find (lambda (item) (eq buffer (plist-get item :buffer)))
                         (plist-get (warm-restart-plan) :buffers))))
    (should (eq (plist-get entry :strategy) 'handler))
    (warm-restart--record entry (list 0))))

(defun romacs-agent-board-desktop-tests--restart (buffer)
  "Save BUFFER, the board, kill it, and return it restored, unseen."
  (let ((record (romacs-agent-board-desktop-tests--record buffer)) (buffers (make-hash-table :test #'equal)))
    (set-window-buffer (selected-window) (get-buffer-create "*scratch*"))
    (kill-buffer buffer)
    (should-not (warm-restart--restore-one record nil buffers))
    (should-not (warm-restart--activate))
    (let ((board (get-buffer romacs-agent-board--name)))
      (should (eq board (gethash (plist-get record :id) buffers)))
      (should (equal (plist-get (romacs-agent-board-desktop-tests--record board) :misc) (plist-get record :misc)))
      board)))

(defun romacs-agent-board-desktop-tests--show (buffer)
  "Show BUFFER in the selected window, as redisplay notices it."
  (set-window-buffer (selected-window) buffer)
  (set-buffer buffer)
  (romacs--run-window-change-functions))

(defun romacs-agent-board-desktop-tests--goto (id)
  "Move to the row of ID, in the window too."
  (should (romacs-list-goto id))
  (set-window-point (selected-window) (point)))

(defun romacs-agent-board-desktop-tests--at ()
  "The id of the row the selected window's point is on."
  (should (= (point) (window-point)))
  (plist-get (romacs-list-row) :id))

(ert-deftest romacs-agent-board-desktop-waits-then-returns-to-its-row ()
  (romacs-agent-board-desktop-tests--with
    (romacs-agent-board-desktop-tests--goto "s2")
    (let ((board (romacs-agent-board-desktop-tests--restart (current-buffer))))
      (setq listed 0 known 0)
      ;; Unseen: sessions change, unload and settle, and it asks nothing.
      (run-hooks 'romacs-agent-ui-changed-hook)
      (run-hook-with-args 'romacs-agent-event-functions (gethash "live1" romacs-agent--sessions) '(:type title))
      (run-hooks 'romacs-agent-unloaded-hook)
      (with-current-buffer board
        (format-mode-line mode-line-format)
        (should-not romacs-agent-board--know-timer))
      (should (equal (list listed known) '(0 0)))
      ;; Shown: painted from the loaded sessions, the store read once after.
      (setq unread t)
      (romacs-agent-board-desktop-tests--show board)
      (should (equal (romacs-agent-board-store-tests--ids) '("live2" "live1" "live0")))
      (should (= known 0))
      (should (equal (plist-get (cdr (romacs-desktop-view-save nil)) :row) "s2"))
      (romacs-agent-board-store-tests--after-paint)
      (should (= known 1))
      (should (equal (romacs-agent-board-desktop-tests--at) "s2"))
      (should-not (romacs-desktop-view-recipe))
      ;; Once there, point is the user's.
      (romacs-agent-board-desktop-tests--goto "live2")
      (push (romacs-agent-board-store-tests--row "s9" 2e8) stored)
      (setq unread 'stale)
      (romacs-agent-board--refresh)
      (romacs-agent-board-store-tests--after-paint)
      (should (equal (romacs-agent-board-desktop-tests--at) "live2")))))

(ert-deftest romacs-agent-board-desktop-returns-with-no-session-loaded ()
  (romacs-agent-board-desktop-tests--with
    (clrhash romacs-agent--sessions)
    (romacs-agent-board--refresh)
    (romacs-agent-board-desktop-tests--goto "s3")
    (setq unread t)
    (romacs-agent-board-desktop-tests--show (romacs-agent-board-desktop-tests--restart (current-buffer)))
    (should-not (romacs-list-row))
    (romacs-agent-board-store-tests--after-paint)
    (should (equal (romacs-agent-board-desktop-tests--at) "s3"))))

(ert-deftest romacs-agent-board-desktop-leaves-point-the-user-moved ()
  (romacs-agent-board-desktop-tests--with
    (romacs-agent-board-desktop-tests--goto "s2")
    (setq unread t)
    (romacs-agent-board-desktop-tests--show (romacs-agent-board-desktop-tests--restart (current-buffer)))
    (romacs-agent-board-desktop-tests--goto "live1")
    (romacs-agent-board-store-tests--after-paint)
    (should (equal (romacs-agent-board-desktop-tests--at) "live1"))))

(ert-deftest romacs-agent-board-desktop-lands-near-a-row-that-is-gone ()
  (romacs-agent-board-desktop-tests--with
    (romacs-agent-board-desktop-tests--goto "s2")
    (let ((board (romacs-agent-board-desktop-tests--restart (current-buffer))))
      (setq stored nil unread t)
      (romacs-agent-board-desktop-tests--show board)
      (romacs-agent-board-store-tests--after-paint)
      (should (equal (romacs-agent-board-desktop-tests--at) "live2")))))

(ert-deftest romacs-agent-board-desktop-keeps-its-view ()
  (romacs-agent-board-desktop-tests--with
    (setq romacs-agent-board--settled t romacs-agent-board--all-history t romacs-agent-board--words '("stored"))
    (push (romacs-agent-board-store-tests--row "done" 9e8 t) stored)
    (romacs-agent-board--redraw t)
    (romacs-agent-board-desktop-tests--goto "done")
    (romacs-agent-board-narrow-project)
    (let ((project romacs-agent-board--project)
          (board (romacs-agent-board-desktop-tests--restart (current-buffer))))
      (should (stringp (car project)))
      ;; Opened by its command: filled once, its view kept.
      (setq drawn nil listed 0)
      (romacs-agent-board--show)
      (should (eq (window-buffer) board))
      (romacs--run-window-change-functions)
      (set-buffer board)
      (romacs-agent-board-store-tests--after-paint)
      (should (equal (romacs-agent-board--view)
                     `(:settled t :words ("stored") :project ,(car project) :all-history t)))
      (should (equal (romacs-agent-board-desktop-tests--at) "done"))
      (should (string-search "Settled" header-line-format))
      (let ((before listed))
        (romacs--run-window-change-functions)
        (should (= listed before))))))

(defmacro romacs-agent-board-desktop-tests--with-settled (&rest body)
  "BODY with BOARD, a Settled board of d0 to d2 restored from d2, unseen."
  (declare (indent 0) (debug t))
  `(romacs-agent-board-desktop-tests--with
     (setq romacs-agent-board--settled t
           stored (mapcar (lambda (i) (romacs-agent-board-store-tests--row (format "d%d" i) (- 9e8 i) t)) '(0 1 2)))
     (romacs-agent-board--redraw t)
     (romacs-agent-board-store-tests--after-paint)
     (romacs-agent-board-desktop-tests--goto "d2")
     (let ((board (romacs-agent-board-desktop-tests--restart (current-buffer)))) ,@body)))

;; The store, then the transcripts: each read draws, and its draw moves point.
(ert-deftest romacs-agent-board-desktop-settled-returns-once-read ()
  (romacs-agent-board-desktop-tests--with-settled
    (setq unread t)
    (romacs-agent-board-desktop-tests--show board)
    (should-not (equal (plist-get (romacs-list-row) :kind) 'thread))
    (romacs-agent-board-store-tests--after-paint)
    (should (equal (romacs-agent-board-desktop-tests--at) "d2"))
    (should-not romacs-agent-board--wanted)))

(ert-deftest romacs-agent-board-desktop-settled-returns-past-a-newer-thread ()
  (romacs-agent-board-desktop-tests--with-settled
    (setq unread 'stale stored (butlast stored))
    (romacs-agent-board-desktop-tests--show board)
    (should (equal (romacs-agent-board-desktop-tests--at) "d0"))
    (setq stored `(,(romacs-agent-board-store-tests--row "new" 9.5e8 t) ,@stored
                   ,(romacs-agent-board-store-tests--row "d2" 8e8 t)))
    (romacs-agent-board-store-tests--after-paint)
    (should (equal (romacs-agent-board-desktop-tests--at) "d2"))))

(ert-deftest romacs-agent-board-desktop-returns-past-a-session-that-starts-meanwhile ()
  (romacs-agent-board-desktop-tests--with
    (romacs-agent-board-desktop-tests--goto "s2")
    (let ((board (romacs-agent-board-desktop-tests--restart (current-buffer))) (live (gethash "live1" romacs-agent--sessions)))
      (clrhash romacs-agent--sessions)
      (setq unread t)
      (romacs-agent-board-desktop-tests--show board)
      (puthash "live1" live romacs-agent--sessions)
      (romacs-agent-board--redraw t)
      (should (equal (romacs-agent-board-desktop-tests--at) "live1"))
      (romacs-agent-board-store-tests--after-paint)
      (should (equal (romacs-agent-board-desktop-tests--at) "s2")))))

(ert-deftest romacs-agent-board-desktop-a-view-chosen-before-the-read-stays-put ()
  (romacs-agent-board-desktop-tests--with
    (romacs-agent-board-desktop-tests--goto "s3")
    (let ((board (romacs-agent-board-desktop-tests--restart (current-buffer))))
      (clrhash romacs-agent--sessions)
      (setq unread t)
      (romacs-agent-board-desktop-tests--show board)
      (cl-letf (((symbol-function 'read-from-minibuffer) (lambda (&rest _) "s")))
        (romacs-agent-board-filter))
      (should-not romacs-agent-board--wanted)
      (romacs-agent-board-store-tests--after-paint)
      (should-not (equal (plist-get (romacs-list-row) :id) "s3")))))

;; A full view has read everything: no later read brings the row.
(ert-deftest romacs-agent-board-desktop-saves-the-row-the-user-moved-to ()
  (romacs-agent-board-desktop-tests--with
    (setq romacs-agent-board--words '("stored"))
    (romacs-agent-board--redraw t)
    (romacs-agent-board-desktop-tests--goto "s2")
    (let ((board (romacs-agent-board-desktop-tests--restart (current-buffer))))
      (setq stored (seq-remove (lambda (row) (equal (romacs-agent-row-id row) "s2")) stored))
      (romacs-agent-board-desktop-tests--show board)
      (romacs-agent-board-desktop-tests--goto "s3")
      (should (equal (plist-get (cdr (romacs-desktop-view-save nil)) :row) "s3")))))

(ert-deftest romacs-agent-board-desktop-saves-a-move-made-before-the-read ()
  (romacs-agent-board-desktop-tests--with
    (romacs-agent-board-desktop-tests--goto "s2")
    (setq unread t)
    (romacs-agent-board-desktop-tests--show (romacs-agent-board-desktop-tests--restart (current-buffer)))
    (romacs-agent-board-desktop-tests--goto "live1")
    (should (equal (plist-get (cdr (romacs-desktop-view-save nil)) :row) "live1"))))

(ert-deftest romacs-agent-board-desktop-failure-is-explained ()
  (romacs-agent-board-desktop-tests--with
    (romacs-agent-board-desktop-tests--goto "live1")
    (let ((board (romacs-agent-board-desktop-tests--restart (current-buffer))) (broken t)
          (render (symbol-function 'romacs-agent-board--render)))
      (cl-letf (((symbol-function 'romacs-agent-board--render)
                 (lambda (&rest args) (if broken (error "No session store") (apply render args)))))
        (romacs-agent-board-desktop-tests--show board)
        (should (string-prefix-p "No session store.\n" (buffer-string)))
        (should (equal (plist-get (cdr (romacs-desktop-view-save nil)) :row) "live1"))
        ;; An agent's event does not draw another board over it.
        (run-hooks 'romacs-agent-ui-changed-hook)
        (should (string-prefix-p "No session store.\n" (buffer-string)))
        (setq broken nil)
        (should (string-match "^\\(.\\) tries again\\." (buffer-string)))
        (call-interactively (key-binding (match-string 1 (buffer-string)))))
      (should (equal (romacs-agent-board-desktop-tests--at) "live1"))
      (should-not (string-search "tries again" (buffer-string))))))

(ert-deftest romacs-agent-board-desktop-reverting-it-unseen-reads-nothing ()
  (romacs-agent-board-desktop-tests--with
    (dolist (settled '(nil t))
      (setq romacs-agent-board--settled settled)
      (romacs-agent-board--redraw t)
      (let ((board (romacs-agent-board-desktop-tests--restart (current-buffer))))
        (setq listed 0 known 0)
        (with-current-buffer board
          (revert-buffer nil t)
          (should (romacs-desktop-view-unseen-p))
          (should-not romacs-agent-board--know-timer))
        (should (equal (list listed known) '(0 0)))
        (romacs-agent-board-desktop-tests--show board)
        (should-not (romacs-desktop-view-recipe))))))

(ert-deftest romacs-agent-board-desktop-a-view-chosen-since-replaces-the-saved-one ()
  (romacs-agent-board-desktop-tests--with
    (setq romacs-agent-board--words '("nothing"))
    (romacs-agent-board--redraw t)
    (let ((board (romacs-agent-board-desktop-tests--restart (current-buffer))) (broken t)
          (render (symbol-function 'romacs-agent-board--render)))
      (cl-letf (((symbol-function 'romacs-agent-board--render)
                 (lambda (&rest args) (if broken (error "No session store") (apply render args)))))
        (romacs-agent-board-desktop-tests--show board)
        (should (string-prefix-p "No session store.\n" (buffer-string)))
        (cl-letf (((symbol-function 'read-from-minibuffer) (lambda (&rest _) "live")))
          (romacs-agent-board-filter))
        (should (equal (plist-get (cdr (romacs-desktop-view-save nil)) :words) '("live")))
        (setq broken nil)
        (revert-buffer nil t))
      (should (equal romacs-agent-board--words '("live")))
      (should-not (romacs-desktop-view-recipe)))))

(ert-deftest romacs-agent-board-desktop-another-machines-board-is-not-saved ()
  (romacs-agent-board-desktop-tests--with
    (setq romacs-agent-board-source 'elsewhere)
    (should-not (romacs-desktop-view-save nil))))

(provide 'romacs-agent-board-desktop-tests)
;;; romacs-agent-board-desktop-tests.el ends here
