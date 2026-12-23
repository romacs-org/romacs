;;; romacs-agent-index-window-tests.el --- The windowed board against the full read -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Over random stores, as made and as changed since, the board lists from
;; the index's few rows what it lists from every session read anew: where
;; the system tells of each change, and where the files are compared.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-agent-board)
(require 'romacs-agent-test-index)

(defun romacs-agent-index-window-tests--any (&rest values)
  "One of VALUES, by chance."
  (nth (random (length values)) values))

(defun romacs-agent-index-window-tests--seed (root n)
  "Write session N in ROOT anew with chance facts, a fifth of them loaded."
  (let* ((session (romacs-agent-test-index-seed
                   root n (romacs-agent-index-window-tests--any 'claude 'codex) 'idle
                   :status (romacs-agent-index-window-tests--any nil "idle" "idle" "ended" "unstarted" "ask" "running")
                   :marker (romacs-agent-index-window-tests--any nil nil nil 'stopped 'cancelled)
                   ;; Few times, so that some are the same.
                   :at (+ 1700000000 (random 12))
                   :seen (romacs-agent-index-window-tests--any nil 0 4 6) :done (romacs-agent-index-window-tests--any 0 4 6)
                   :input 5 :settled (romacs-agent-index-window-tests--any nil nil -1 3 6)
                   :failed (zerop (random 8)) :project (romacs-agent-index-window-tests--any "same" "same" "same-two")
                   :parent (and (> n 2) (zerop (random 2))
                                ;; Some deeper; now and then one no store has.
                                (romacs-agent-test-index-id (if (zerop (random 9)) 999 (random (min n (if (zerop (random 2)) 3 12))))))
                   :title (romacs-agent-index-window-tests--any "Fix parser" "fix ΚΌΣΜΟΣ" "κόσμος φωσφόρος" "ΦΩΣ parent:tips" "ΦΩΣ.old" "Other")))
         (id (romacs-agent-id session)) (owed (expand-file-name (format "marks/%s.owed" id) root)))
    ;; Its file may still say when it was to resume.
    (when (zerop (random 6)) (romacs-agent--manifest-put session "resumeAt" 1700009999.0))
    (if (zerop (random 5)) (write-region "" nil owed nil 'silent) (delete-file owed))
    (if (zerop (random 5)) (puthash id session romacs-agent--sessions) (remhash id romacs-agent--sessions))
    ;; Some not loaded wait on a worker that is.
    (romacs-agent-ui--put-unloaded-waiting id (and (not (gethash id romacs-agent--sessions)) (zerop (random 9))))))

(defun romacs-agent-index-window-tests--change (root count)
  "Write some of the COUNT sessions of ROOT anew, remove one and add one."
  (dotimes (_ 6)
    (let ((n (random count)))
      (delete-directory (expand-file-name (romacs-agent-test-index-id n) root) t)
      (romacs-agent-index-window-tests--seed root n)))
  (let ((id (romacs-agent-test-index-id (1- count))))
    (delete-directory (expand-file-name id root) t)
    (remhash id romacs-agent--sessions)
    (romacs-agent-ui--put-unloaded-waiting id nil))
  (romacs-agent-index-window-tests--seed root count))

(defun romacs-agent-index-window-tests--threads (rows quiet)
  "The threads of ROWS as (ID KEY CHILDREN), CHILDREN left out unless QUIET:
the plain active list reads no quiet child."
  (cl-loop for row in rows
           when (eq (plist-get row :kind) 'thread)
           collect (list (plist-get row :id) (plist-get row :key)
                         (and quiet (sort (copy-sequence (plist-get row :children)) #'string<)))))

(defun romacs-agent-index-window-tests--view (settled words)
  "The view of SETTLED and WORDS, one of which may be a list of a project."
  (list :settled settled :words (seq-filter #'stringp words) :project (car (seq-find #'consp words))))

(defun romacs-agent-index-window-tests--drawn (limit settled words)
  "The board's threads in the view of SETTLED and WORDS, listing LIMIT
unloaded roots, or with nil every one; the number left out is the cdr."
  (with-temp-buffer
    (romacs-agent-board-mode)
    (let ((romacs-agent-board-window-limit limit) (view (romacs-agent-index-window-tests--view settled words)))
      (setq romacs-agent-board--settled settled romacs-agent-board--words (plist-get view :words)
            romacs-agent-board--project (plist-get view :project)
            romacs-agent-board--history-stale nil)
      (romacs-agent-board--redraw t)
      (cons (romacs-agent-index-window-tests--threads (romacs-list-shown-rows) (or settled words))
            romacs-agent-board--more-sessions))))

(defun romacs-agent-index-window-tests--always (every)
  "The ids of EVERY session's summaries a view shows whatever its limit: the
loaded, and those that wait on the user or a worker with all above them."
  (let ((parents (make-hash-table :test #'equal)) (always (hash-table-keys romacs-agent--sessions)))
    (dolist (summary every) (puthash (romacs-agent-summary-id summary) (romacs-agent-summary-parent summary) parents))
    (dolist (summary every)
      (let ((id (romacs-agent-summary-id summary)) (climbed nil))
        (when (and (not (gethash id romacs-agent--sessions))
                   (or (gethash id romacs-agent-ui--unloaded-waiting)
                       (and (not (eql (romacs-agent-summary-settled-seq summary) -1))
                            (or (romacs-agent-summary-failed summary)
                                (memq (romacs-agent-summary-state summary) '(starting running waiting-approval))))))
          (while (and id (not (member id climbed)) (not (gethash id romacs-agent--sessions)))
            (push id climbed)
            (setq id (gethash id parents)))
          (setq always (append climbed always)))))
    always))

(defun romacs-agent-index-window-tests--page (full always limit)
  "FULL's rows a window of LIMIT shows: those of ALWAYS and the first LIMIT others."
  (cl-loop for row in full
           when (or (member (car row) always) (>= (cl-decf limit) 0)) collect row))

(defconst romacs-agent-index-window-tests--views
  (cl-loop for settled in '(nil t) append
           (mapcar (lambda (words) (cons settled words))
                   `(nil ("fix") ("κόσμος") ("κόσμοσ") ("φωσ") ("φως") ("φως.old") ("Parent:tips") ("FIX" "codex") (("/work/same")) (("/work/same-two") "fix")
                         ("parent:none") (,(concat "parent:" (romacs-agent-test-index-id 1)) "fix")
                         ,@(cl-loop for n below 6 collect (list (concat "parent:" (romacs-agent-test-index-id n)))))))
  "The views compared, as (SETTLED . WORDS).")

(defun romacs-agent-index-window-tests--pages ()
  "What the board draws of each view at each limit, as an alist."
  (cl-loop for (settled . words) in romacs-agent-index-window-tests--views collect
           (cons (cons settled words)
                 (mapcar (lambda (limit) (cons limit (romacs-agent-index-window-tests--drawn limit settled words)))
                         '(nil 99 0 1 3)))))

(defun romacs-agent-index-window-tests--check (pages root)
  "Whether PAGES are what a full read of ROOT, by another name, lists."
  (let ((other (directory-file-name (concat (directory-file-name root) "-again")))
        (romacs-agent--summaries (make-hash-table :test #'equal)))
    (make-symbolic-link (directory-file-name root) other t)
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-agent--state-root) (lambda () (file-name-as-directory other))))
          (let* ((every (romacs-agent-summary nil)) (always (romacs-agent-index-window-tests--always every)))
            (pcase-dolist (`((,settled . ,words) . ,drawn) pages)
              (ert-info ((format "settled %s, words %S" settled words))
                (let ((full (romacs-agent-index-window-tests--threads
                             (romacs-agent-board-rows every nil (romacs-agent-index-window-tests--view settled words)) (or settled words))))
                  (dolist (limit '(nil 99)) (should (equal (alist-get limit drawn) (cons full 0))))
                  (dolist (limit '(0 1 3))
                    (let ((page (romacs-agent-index-window-tests--page full always limit)))
                      (should (equal (alist-get limit drawn) (cons page (- (length full) (length page))))))))))))
      (delete-file other))))

(defun romacs-agent-index-window-tests--compare-stores (watched seeds)
  "Compare SEEDS random stores, and each once changed; WATCHED or not."
  (dotimes (seed seeds)
    (random (format "window-%s" seed))
    (romacs-agent-test-index-with-no-sqlite
      (let ((marks (expand-file-name "marks" root)))
        (make-directory marks)
        ;; A directory nobody may read cannot be watched, so the store is not.
        (unless watched (set-file-modes marks #o300))
        (unwind-protect
            (ert-info ((format "seed %s, watched %s" seed watched))
              (dotimes (n 26) (romacs-agent-index-window-tests--seed root n))
              (let ((made (romacs-agent-index-window nil 'all)))
                (romacs-agent-index-window-tests--change root 26)
                (romacs-agent-index-compare)
                (let* ((held (let ((romacs-agent-index-held t))
                               (romacs-agent-index-window nil 'all)))
                       (stale (plist-get held :stale))
                       (changed (progn (romacs-agent-index-compare t)
                                       (romacs-agent-index-window nil 'all))))
                  (should-not (equal made changed))
                  (should-not (plist-get changed :stale))
                  ;; A fast comparison may already have supplied the new rows.
                  (if stale
                      (should (and (not watched) (eq stale 'comparing)))
                    (should (equal held changed)))
                  (romacs-agent-index-window-tests--check (romacs-agent-index-window-tests--pages) root)
                  ;; The other name's store took its place: this is read whole anew.
                  (should (equal (romacs-agent-index-window nil 'all) changed)))))
          (set-file-modes marks #o700))))))

(ert-deftest romacs-agent-index-window-lists-what-the-full-read-does ()
  (romacs-agent-index-window-tests--compare-stores t 24))

(ert-deftest romacs-agent-index-window-lists-what-the-full-read-does-unwatched ()
  (skip-unless (/= (user-uid) 0))
  (romacs-agent-index-window-tests--compare-stores nil 24))

;;; The board as it opens

(defun romacs-agent-index-window-tests--fill (first now &optional reading)
  "FIRST the ids the open board shows as it paints, waiting for nothing and
saying so when READING; NOW those it shows once its own look is over."
  (cl-flet ((ids () (mapcar (lambda (row) (string-to-number (substring (plist-get row :id) 0 8) 16)) (romacs-list-shown-rows))))
    (let ((paint (list (ids) (and (string-search "reading" header-line-format) t))))
      (should (or (equal paint (list first reading)) (equal paint (list now nil)))))
    (let ((timer romacs-agent-board--know-timer))
      (should (timerp timer))
      (cancel-timer timer)
      (apply (timer--function timer) (timer--args timer)))
    (should (equal (ids) now))
    (should-not (string-search "reading" header-line-format))
    (should-not romacs-agent-board--know-timer)))

(ert-deftest romacs-agent-index-window-a-board-paints-then-fills-by-itself ()
  (skip-unless (/= (user-uid) 0))
  (dolist (watched '(t nil))
    (ert-info ((format "watched %s" watched))
      (romacs-agent-test-index-with-no-sqlite
        (let ((marks (expand-file-name "marks" root)) (romacs-agent-board-window-limit 2))
          (make-directory marks)
          (unless watched (set-file-modes marks #o300))
          (cl-letf (((symbol-function 'romacs-agent-board--now-p) #'always)
                    ((symbol-function 'romacs-agent-know-sessions) #'ignore))
            (unwind-protect
                (save-window-excursion
                  (with-temp-buffer
                    (let ((romacs-agent-board--name (buffer-name)))
                      (switch-to-buffer (current-buffer))
                      (romacs-agent-board-mode)
                      (dotimes (n 3) (romacs-agent-test-index-seed root n 'claude 'idle :at (+ 1700000000 n)))
                      ;; The first use: nothing is known yet.
                      (romacs-agent-board--show)
                      (romacs-agent-index-window-tests--fill nil '(2 1) t)
                      ;; Another process adds one.  Told of it, the board has it as
                      ;; it opens; else it compares the files after it paints.
                      (romacs-agent-test-index-seed root 3 'claude 'idle :at 1700000003)
                      (romacs-agent-board--show)
                      (romacs-agent-index-window-tests--fill (if watched '(3 2) '(2 1)) '(3 2))
                      ;; So many that the store is read again: what is known shows.
                      (cl-loop for n from 4 below 140 do
                               (romacs-agent-test-index-seed root n 'claude 'idle :at (+ 1700000000 n)))
                      (romacs-agent-board--show)
                      (romacs-agent-index-window-tests--fill '(3 2) '(139 138) watched))))
              (set-file-modes marks #o700))))))))

(ert-deftest romacs-agent-index-window-batch-sees-unloaded-children ()
  (dolist (harness '(claude codex agy))
    (romacs-agent-test-index-with-no-sqlite
      (save-window-excursion
        (with-temp-buffer
          (let ((romacs-agent-board--name (buffer-name)))
            (switch-to-buffer (current-buffer))
            (romacs-agent-board-mode)
            (dolist (n '(1 3 5))
              (romacs-agent-test-index-seed root n harness 'idle :status "idle"))
            (romacs-agent-test-index-seed root 2 harness 'idle :status "unstarted" :parent (romacs-agent-test-index-id 1))
            (romacs-agent-test-index-seed root 4 harness 'idle :status "idle" :parent (romacs-agent-test-index-id 3))
            (romacs-agent-test-index-seed root 6 harness 'idle :status "idle" :parent (romacs-agent-test-index-id 5))
            (make-directory (expand-file-name "marks" root) t)
            (cl-flet ((owe (n)
                        (write-region "" nil (expand-file-name (format "marks/%s.owed" (romacs-agent-test-index-id n)) root)
                                      nil 'silent)))
              (owe 4)
              (romacs-agent-index-compare t)
              (dolist (words '(("session") nil))
                (let ((romacs-agent-board--words words) prompt)
                  (romacs-agent-board--redraw t)
                  (cl-letf (((symbol-function 'y-or-n-p)
                             (lambda (question)
                               (setq prompt question)
                               (unless words (owe 6) (romacs-agent-index-compare t) t))))
                    (romacs-agent-board-settle-finished))
                  (should (equal prompt "Settle 1 finished thread? "))))
              (should-not romacs-agent-board--settled-undo)
              (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) (ert-fail "All workers are blocked"))))
                (should (equal (romacs-agent-board-settle-finished) "No finished threads to settle")))
              (should (zerop (hash-table-count romacs-agent--sessions))))))))))

(provide 'romacs-agent-index-window-tests)
;;; romacs-agent-index-window-tests.el ends here
