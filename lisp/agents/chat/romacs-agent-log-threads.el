;;; romacs-agent-log-threads.el --- The threads of a chat's round  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Which threads a chat shows under its transcript, and in what order.  A
;; round (romacs-agent-round.el) is the threads that have not ended, and
;; those that ended since the user last wrote.  Rows are first those that
;; need the user, then those that failed, then those that have not ended,
;; each as they started, so that work alone moves no row.  Those that are
;; done are counted.
;;
;; `romacs-agent-log-threads-of' reads worker rows once.  From then on
;; `romacs-agent-log-threads-change' takes one row at a time: what a thread
;; does replaces its row in place, however many there are.  Their lines make
;; one card, each line a card of its own that joins the one above it: the
;; view (romacs-agent-log-activity.el) writes only those that changed.

;;; Code:

(require 'cl-lib)
(require 'romacs-agent-core)
(require 'romacs-agent-status)
(require 'romacs-agent-selection)
(require 'romacs-agent-glyphs)
(require 'romacs-agent-ui-marks)
(require 'romacs-ui-card)
(require 'romacs-working)

(defconst romacs-agent-log-threads-cap 8
  "How many threads have a row.  Those that need the user all have one.")

(defconst romacs-agent-log-threads-states
  '((working chip-working "Working") (approval chip-you "Needs approval") (question chip-you "Asks you")
    (watching watching "Job") (waiting waiting "Workers") (queued message "Queued") (limited limited "Limit")
    (idle task-idle "Idle") (completed completed nil) (failed failure "Failed"))
  "The glyph roles and labels for delegated threads.")

;;; One thread's row

(defun romacs-agent-log-threads-id (row)
  "The id of the delegated session worker ROW is, or nil for a harness's
own subagent: a row as the session's record has it, or as its summary does."
  (or (plist-get row :id) (and-let* ((child (plist-get row :session))) (romacs-agent-id child))))

(defun romacs-agent-log-threads-key (row)
  "The state thread ROW shows: what goes on in it, settled or not, else how
it was left, whatever closed it."
  (let ((key (plist-get row :key)) (left (plist-get row :inactive)))
    (cond ((plist-get row :going))
          ((or (memq key romacs-agent-ui--live-keys) (eq key 'limited)) key)
          ;; Seen, one that failed is idle.
          ((eq left 'failed) left)
          ((eq key 'idle) key)
          (t left))))

(defun romacs-agent-log-threads-asks-p (row)
  "Whether thread ROW needs the user."
  (memq (romacs-agent-log-threads-key row) '(approval question)))

(defun romacs-agent-log-threads-open-p (row)
  "Whether thread ROW has not ended: something goes on in it, or it waits
for its usage limit to reset."
  (and (romacs-agent-log-threads-id row)
       (let ((key (romacs-agent-log-threads-key row))) (or (memq key romacs-agent-ui--live-keys) (eq key 'limited)))))

(defun romacs-agent-log-threads-ended-p (row since)
  "Whether thread ROW ended in the round that began SINCE, nil for none known."
  (and since (romacs-agent-log-threads-id row) (not (romacs-agent-log-threads-open-p row))
       (>= (or (plist-get row :ended) 0) since)))

(defun romacs-agent-log-threads-failed-p (row)
  "Whether thread ROW, ended, failed."
  (eq (romacs-agent-log-threads-key row) 'failed))

(defun romacs-agent-log-threads--kind (row since)
  "What thread ROW counts as in the round that began SINCE: it `asks' the
user, `failed', is `working', is `waiting' for something else, or is
`done'.  Nil when it is not in it.  ROW can be nil."
  (cond ((null row) nil)
        ((romacs-agent-log-threads-open-p row)
         (cond ((romacs-agent-log-threads-asks-p row) 'asks)
               ((eq (romacs-agent-log-threads-key row) 'working) 'working)
               (t 'waiting)))
        ((romacs-agent-log-threads-ended-p row since) (if (romacs-agent-log-threads-failed-p row) 'failed 'done))))

(defun romacs-agent-log-threads--place (kind)
  "Where threads of KIND stand among those with a row, or nil for none."
  (pcase kind ('asks 0) ('failed 1) ((or 'working 'waiting) 2)))

(defun romacs-agent-log-threads-listed-p (row since)
  "Whether thread ROW has a row in the round that began SINCE."
  (and (romacs-agent-log-threads--place (romacs-agent-log-threads--kind row since)) t))

(defun romacs-agent-log-threads--before-p (a b since)
  "Whether thread A's row comes before B's in the round that began SINCE.
One with no time of its start comes last."
  (let ((x (romacs-agent-log-threads--place (romacs-agent-log-threads--kind a since)))
        (y (romacs-agent-log-threads--place (romacs-agent-log-threads--kind b since))))
    (if (/= x y) (< x y)
      (let ((x (or (plist-get a :started) most-positive-fixnum)) (y (or (plist-get b :started) most-positive-fixnum)))
        (or (< x y) (and (= x y) (string< (romacs-agent-log-threads-id a) (romacs-agent-log-threads-id b))))))))

(defun romacs-agent-log-threads--limit (resets now)
  "The label of a thread at its usage limit until RESETS, if known.
Within a day of NOW that is the hour, else the day."
  (if (not (and (numberp resets) (> resets now))) "Limit"
    (format-time-string (if (< (- resets now) 86400) "Limit until %H:%M" "Limit until %b %-d") resets)))

(defun romacs-agent-log-threads-label (row &optional mark)
  "Return the short activity label for delegated thread ROW.
At work, that is what its MARK, when given, shows: nothing heard lately, or
something."
  (let ((unit (plist-get row :unit)) (key (romacs-agent-log-threads-key row)))
    (cond ((and mark (romacs-working-mark-silent-p mark)) "Quiet")
          (unit (romacs-agent-watch-label unit))
          ((eq key 'limited) (romacs-agent-log-threads--limit (plist-get row :resets) (float-time)))
          (t (nth 2 (assq key romacs-agent-log-threads-states))))))

(defun romacs-agent-log-threads-model (row)
  "What delegated thread ROW runs on, without its harness's name, or nil."
  (when-let* ((harness (plist-get row :harness))
              (model (plist-get row :model))
              ((stringp model))
              ((not (string-empty-p model))))
    (romacs-agent-ui--instance nil harness model nil)))

;;; The card's lines

(defconst romacs-agent-log-threads--state-columns 15
  "The columns of the longest state, but a limit's time, `--timed-columns'.")
(defconst romacs-agent-log-threads--timed-columns 18
  "The columns a state has when a limit says until when.")
(defconst romacs-agent-log-threads--model-gap 3
  "The columns between a state and a model.")
(defconst romacs-agent-log-threads--title-column 5
  "Where titles start: after the card's edge, a mark and a space.")

(defun romacs-agent-log-threads-clip (text width)
  "A single line of TEXT that fits WIDTH."
  (let ((line (if (string-match-p "  \\|[^ -~]" text)
                  (replace-regexp-in-string "[[:space:]]+" " " text)
                text)))
    ;; The caller can add a face to the result, even when it fits.
    (if (<= (string-width line) width) (copy-sequence line)
      (truncate-string-to-width line width nil nil (truncate-string-ellipsis)))))

(defun romacs-agent-log-threads--title (row)
  "Thread ROW's title."
  (or (plist-get row :title) "Delegated thread"))

(defun romacs-agent-log-threads-columns (rows width &optional over)
  "The columns of the states and of the models of ROWS, those shown, on a
card WIDTH columns wide: (STATE MODEL), MODEL nil for none.  Models show
where every title and state fits beside them, else a limit's time does, and
titles are cut last.  The states of a round that is OVER change no more:
they have what the longest takes, the others what any would."
  (cl-flet ((widest (text) (cl-loop for row in rows maximize (string-width (or (funcall text row) "")))))
    ;; Two columns are free before a state and at the edge.
    (let* ((room (- width romacs-agent-log-threads--title-column 2 2))
           (title (or (widest #'romacs-agent-log-threads--title) 0))
           (model (or (widest #'romacs-agent-log-threads-model) 0))
           (plain (if over (or (widest #'romacs-agent-log-threads-label) 0) romacs-agent-log-threads--state-columns))
           (states (if (cl-some (lambda (row) (> (length (romacs-agent-log-threads-label row)) plain)) rows)
                       (list romacs-agent-log-threads--timed-columns plain)
                     (list plain))))
      (or (and (> model 0)
               (cl-loop for state in states when (<= (+ title state romacs-agent-log-threads--model-gap model) room) return (list state model)))
          (list (or (cl-loop for state in states when (<= (+ title state) room) return state)
                    ;; A title keeps eight columns.
                    (max 1 (min plain (- room 8))))
                nil)))))

(defun romacs-agent-log-threads--card (&rest parts)
  "One line of the threads' card, of `romacs-ui-card's PARTS."
  (apply #'romacs-ui-card nil :id 'romacs-agent-log-threads parts))

(defun romacs-agent-log-threads--face (row)
  "The face of thread ROW's mark and state: a colour when it needs the user
or failed."
  (cond ((romacs-agent-log-threads-asks-p row) 'romacs-agent-approval)
        ((romacs-agent-log-threads-failed-p row) 'romacs-agent-error)
        (t 'romacs-ui-card-note)))

(defun romacs-agent-log-threads--state (row mark columns)
  "What thread ROW, marked with MARK, does, in COLUMNS."
  (let ((label (if (eq (romacs-agent-log-threads-key row) 'watching) "Waits for a job" (romacs-agent-log-threads-label row mark))))
    (when (and (eq (romacs-agent-log-threads-key row) 'limited) (> (length label) columns)) (setq label "Limit"))
    (propertize (romacs-agent-log-threads-clip label columns) 'face (romacs-agent-log-threads--face row))))

(defun romacs-agent-log-threads--mark (row)
  "The mark of thread ROW, not at work."
  (let ((face (romacs-agent-log-threads--face row)))
    (propertize (romacs-agent-glyph (pcase face ('romacs-agent-approval 'chip-you) ('romacs-agent-error 'failure) (_ 'chip-rests)))
                'face face)))

(defun romacs-agent-log-threads-line (row mark columns width)
  "Thread ROW's line on a card WIDTH columns wide, after MARK, two columns,
if it is at work.  Its state and model stand at stops from the card's right
edge, in COLUMNS (`romacs-agent-log-threads-columns')."
  (pcase-let* ((`(,state ,model) columns)
               (state-at (+ 2 state (if model (+ romacs-agent-log-threads--model-gap model) 0))) (at romacs-agent-log-threads--title-column))
    (cl-flet ((stop (at) (propertize " " 'display `(space :align-to (- right ,at)))))
      (romacs-agent-log-threads--card
       :head (concat (or mark (romacs-agent-log-threads--mark row)) (propertize " " 'display `(space :align-to ,at))
                     (propertize (romacs-agent-log-threads-clip (romacs-agent-log-threads--title row) (max 1 (- width state-at at 2)))
                                 'romacs-agent-log-thread-title t)
                     (stop state-at) (romacs-agent-log-threads--state row mark state)
                     (when-let* ((name (and model (romacs-agent-log-threads-model row))))
                       (concat (stop (+ 2 model)) (propertize name 'face 'romacs-ui-card-note))))))))

;;; The round

(cl-defstruct (romacs-agent-log-threads (:constructor romacs-agent-log-threads--make) (:copier nil))
  "The threads of a round: when it began (SINCE), the rows of those LISTED,
in order, the cell of that list each has by its id (CELLS), and how many
there are of each kind, `romacs-agent-log-threads--kind' (COUNTS)."
  since listed (cells (make-hash-table :test #'equal)) (counts (make-hash-table :test #'eq)))

(defun romacs-agent-log-threads--tally (threads kind by)
  "Count BY more of KIND, if it is one, among THREADS."
  (when kind (cl-incf (gethash kind (romacs-agent-log-threads-counts threads) 0) by)))

(defun romacs-agent-log-threads-count (threads &rest kinds)
  "How many THREADS are of KINDS."
  (cl-loop for kind in kinds sum (gethash kind (romacs-agent-log-threads-counts threads) 0)))

(defun romacs-agent-log-threads-of (rows since)
  "The round that began SINCE, of worker ROWS."
  (let ((threads (romacs-agent-log-threads--make :since since)) (listed nil))
    (dolist (row rows)
      (let ((kind (romacs-agent-log-threads--kind row since)))
        (romacs-agent-log-threads--tally threads kind 1)
        (when (romacs-agent-log-threads--place kind) (push row listed))))
    (setq listed (sort listed (lambda (a b) (romacs-agent-log-threads--before-p a b since))))
    (cl-loop for cell on listed
             do (puthash (romacs-agent-log-threads-id (car cell)) cell (romacs-agent-log-threads-cells threads)))
    (setf (romacs-agent-log-threads-listed threads) listed)
    threads))

(defun romacs-agent-log-threads--insert (threads row)
  "List ROW in its place among THREADS, whose other cells stay."
  (let ((cell (list row)) (at (romacs-agent-log-threads-listed threads)) (since (romacs-agent-log-threads-since threads)))
    (if (or (null at) (romacs-agent-log-threads--before-p row (car at) since))
        (setf (cdr cell) at (romacs-agent-log-threads-listed threads) cell)
      (while (and (cdr at) (romacs-agent-log-threads--before-p (cadr at) row since)) (setq at (cdr at)))
      (setf (cdr cell) (cdr at) (cdr at) cell))
    (puthash (romacs-agent-log-threads-id row) cell (romacs-agent-log-threads-cells threads))))

(defun romacs-agent-log-threads--remove (threads row)
  "Take ROW off the list of THREADS, whose other cells stay."
  (let* ((id (romacs-agent-log-threads-id row)) (cells (romacs-agent-log-threads-cells threads)))
    (setf (romacs-agent-log-threads-listed threads) (delq (car (gethash id cells)) (romacs-agent-log-threads-listed threads)))
    (remhash id cells)))

(defun romacs-agent-log-threads-change (threads old row)
  "Have THREADS say ROW, nil for a thread gone, where they said OLD, nil for
a new one.  `moved' when that changes which rows there are or their order,
`counted' when only what is said of those without one, else nil."
  (let* ((since (romacs-agent-log-threads-since threads))
         (from (romacs-agent-log-threads--kind old since)) (to (romacs-agent-log-threads--kind row since))
         (was (romacs-agent-log-threads--place from)) (is (romacs-agent-log-threads--place to)))
    (unless (eq from to)
      (romacs-agent-log-threads--tally threads from -1)
      (romacs-agent-log-threads--tally threads to 1))
    (cond ((not (and (eq was is) (or (null is) (equal (plist-get old :started) (plist-get row :started)))))
           (when was (romacs-agent-log-threads--remove threads old))
           (when is (romacs-agent-log-threads--insert threads row))
           'moved)
          (t (when is (setcar (gethash (romacs-agent-log-threads-id row) (romacs-agent-log-threads-cells threads)) row))
             ;; One new to the round, or out of it, changes how many it has.
             (and (not (eq from to))
                  (or (null from) (null to)
                      (> (romacs-agent-log-threads-total threads) (romacs-agent-log-threads--room threads)))
                  'counted)))))

(defun romacs-agent-log-threads-total (threads)
  "How many threads THREADS' round has."
  (romacs-agent-log-threads-count threads 'asks 'failed 'working 'waiting 'done))

(defun romacs-agent-log-threads-over-p (threads)
  "Whether all THREADS ended."
  (zerop (romacs-agent-log-threads-count threads 'asks 'working 'waiting)))

(defun romacs-agent-log-threads--room (threads)
  "How many rows THREADS can show: all that need the user."
  (max romacs-agent-log-threads-cap (romacs-agent-log-threads-count threads 'asks)))

(defun romacs-agent-log-threads-shown (threads)
  "The rows THREADS show."
  (take (romacs-agent-log-threads--room threads) (romacs-agent-log-threads-listed threads)))

;;; What the card says of all of them

(defun romacs-agent-log-threads-head (threads)
  "The first line of THREADS' card: how many, and who waits or how they ended."
  (let ((total (romacs-agent-log-threads-total threads)) (asking (romacs-agent-log-threads-count threads 'asks))
        (done (romacs-agent-log-threads-count threads 'done)))
    (romacs-agent-log-threads--card
     :airy (and (romacs-agent-log-threads-listed threads) t)
     :head (romacs-ui-card-head
            (if (= total 1) "1 thread" (format "%d threads" total))
            :meta (cond ((> asking 0) (propertize (format "%d waiting on you" asking) 'face 'romacs-working-waiting))
                        ((not (romacs-agent-log-threads-over-p threads)) nil)
                        ((= done total) "all done")
                        ((> done 0) (format "%d done" done)))))))

(defun romacs-agent-log-threads--hidden (threads)
  "How many of THREADS without a row there are of each kind, as (KIND . N).
Once all ended the first line counts those that are done."
  (let ((shown (mapcar (lambda (row) (romacs-agent-log-threads--kind row (romacs-agent-log-threads-since threads)))
                       (romacs-agent-log-threads-shown threads))))
    (cl-loop for kind in (if (romacs-agent-log-threads-over-p threads) '(failed) '(failed working waiting done))
             for n = (- (romacs-agent-log-threads-count threads kind) (cl-count kind shown))
             when (> n 0) collect (cons kind n))))

(defun romacs-agent-log-threads-more (threads width)
  "The last line of THREADS' card, WIDTH columns wide, for those without a
row: how many of each kind.  Nil for none.  Those that wait for something
else are held up: the first line has who waits for the user."
  (when-let* ((hidden (romacs-agent-log-threads--hidden threads)))
    (romacs-agent-log-threads--card
     :airy t
     :footer (concat (propertize " " 'display `(space :align-to ,romacs-agent-log-threads--title-column))
                     (romacs-agent-log-threads-clip
                      (concat (format "%d more: " (apply #'+ (mapcar #'cdr hidden)))
                              (mapconcat (pcase-lambda (`(,kind . ,n))
                                           (let ((words (format "%d %s" n (if (eq kind 'waiting) "held up" kind))))
                                             (if (eq kind 'failed) (propertize words 'face 'romacs-agent-error) words)))
                                         hidden ", "))
                      (max 1 (- width romacs-agent-log-threads--title-column 2)))))))

(provide 'romacs-agent-log-threads)
;;; romacs-agent-log-threads.el ends here
