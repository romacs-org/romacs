;;; romacs-list-rows.el --- A list's rows from a source  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A list (romacs-list.el) of the rows of a source (romacs-rows.el), however
;; many.  Its buffer holds one stretch of them as text: the page at point at
;; once, then more at either end while Emacs is idle, in slices no key waits
;; for, until every row is text.  A mode derived from `romacs-list-rows-mode'
;; sets, buffer-locally,
;;
;;   `romacs-list-rows-columns'  its columns
;;
;; and shows a source with `romacs-list-rows-show'.
;;
;; The stretch is of one state of the source: its pages :stamp'ed anew, or its
;; rows said to be changed (`romacs-rows-changed'), it is drawn again, every
;; window on its row, or only the lines of the rows named when each is where it
;; was.  What it shows stays until the rows that replace it are printed.

;;; Code:

(require 'cl-lib)
(require 'romacs-list)
(require 'romacs-rows)
(require 'romacs-list-rows-print)

(defcustom romacs-list-rows-limit 1000000
  "The most rows a list holds as text.  Past it the list ends in a line
saying how many it holds.  A filtered list may go past it by a slice."
  :type 'natnum
  :group 'romacs-list)

(defcustom romacs-list-rows-search-limit 2000
  "The most rows a list has where searching it searches its text."
  :type 'natnum
  :group 'romacs-list)

(defconst romacs-list-rows--budget 0.002 "The seconds a turn of growth takes.")
(defconst romacs-list-rows--rest 1 "The seconds growth rests after its source changed or failed.")
(defconst romacs-list-rows--often 0.1 "The seconds from a draw because rows changed to the next.")
(defvar romacs-list-rows--looks 200000 "The most lines looked at for rows that changed, before all are drawn.")

(defvar-local romacs-list-rows-slice 500
  "The rows one slice of growth asks for.  A list whose rows take Lisp to
make or print asks for fewer, so that no slice outlasts a key.")

(defvar-local romacs-list-rows--view nil "What it shows of them, as `romacs-rows-ask' takes it.")
(defvar-local romacs-list-rows--ends nil
  "The stretch, a plist: :first and :last, (ID . KEY) of its first and last
row, :less and :more, whether rows come past them, :rows, how many it has,
:stamp, the source's when it was last read, and :since and :read, its stamp
when all of it was and the time: a row read anew alone tells nothing of the
others.")
(defvar-local romacs-list-rows--ticket nil "What a page still to come goes by.")
(defvar-local romacs-list-rows--timer nil "The timer the stretch grows by.")
(defvar-local romacs-list-rows--rests nil
  "When the list may go on by itself, once its source changed or failed; t
once a command that draws it failed or was quit: when it is told to.")
(defvar-local romacs-list-rows--due nil
  "What draws the list, until it is drawn: the stretch, if any, is not what
it is to show, and does not grow.  (DRAW . AGAIN), functions: DRAW goes on
from where it got to, AGAIN starts over, as when the rows change.")
(defvar-local romacs-list-rows--named nil "The ids `romacs-list-rows--renew', when due, writes anew.")
(defvar-local romacs-list-rows--jump nil
  "A jump waiting for rows: called when some come, until it returns non-nil.")
(defvar-local romacs-list-rows--spots nil
  "What is to go to a row that has not come yet: each (WHERE . SPOT), WHERE a
window, or for the mark a marker where the mark was left.")
(defvar-local romacs-list-rows--asked nil
  "Where the windows and the mark were when the list was asked for: what
moves until it is drawn stays on the row it moved to.")
(defvar-local romacs-list-rows--moved nil "What had moved when the list was drawn: each (WHERE . SPOT).")

;;; The stretch

(defmacro romacs-list-rows--drawing (&rest body)
  "Change the list's text in BODY."
  (declare (indent 0) (debug t))
  `(let ((inhibit-read-only t)) (with-silent-modifications ,@body)))

(defun romacs-list-rows--start (page)
  "Make PAGE the stretch: all of it or, on an error or a quit, nothing changes."
  (let* ((width (romacs-list-columns (current-buffer)))
         (printed (romacs-list-rows--spec romacs-list-rows-columns width))
         (old (point-max))
         (moved (romacs-list-rows--moves)))
    (let ((inhibit-quit inhibit-quit))
      (save-excursion
        (romacs-list-rows--drawing
          (goto-char old)
          (let ((romacs-list-rows--printed printed)) (romacs-list-rows--insert page))
          (delete-region (point-min) old)))
      (setq romacs-list-drawn-width width
            romacs-list-rows--printed printed
            romacs-list-rows--due nil
            romacs-list-rows--moved moved
            romacs-list-rows--asked nil
            romacs-list-rows--ends
            (list :first (romacs-list-rows--end page nil) :last (romacs-list-rows--end page t)
                  :less (plist-get page :less) :more (plist-get page :more)
                  :rows (romacs-list-rows--size page) :stamp (plist-get page :stamp) :since (plist-get page :stamp)
                  :read (float-time)))
      ;; What could be undone is gone.
      (unless (eq buffer-undo-list t) (setq buffer-undo-list nil))))
  (romacs-list-rows--say))

(defun romacs-list-rows--add (page before)
  "Add PAGE to the stretch's end, or BEFORE its start."
  (let ((ends (copy-sequence romacs-list-rows--ends)) (size (romacs-list-rows--size page))
        (inhibit-quit inhibit-quit))
    (when (plist-get page (if before :first :last))
      (setq ends (plist-put ends (if before :first :last) (romacs-list-rows--end page (not before)))))
    (setq ends (plist-put ends (if before :less :more) (plist-get page (if before :less :more)))
          ends (plist-put ends :rows (+ size (plist-get ends :rows))))
    (romacs-list-rows--unsay)
    (if (= size 0) (progn (setq romacs-list-rows--ends ends) (romacs-list-rows--settle (point-min) (point-min) t))
      (let* ((at (if before (point-min) (point-max)))
             (starts (and before (seq-filter (lambda (w) (= (window-start w) at)) (romacs-list-windows (current-buffer)))))
             (to (save-excursion
                   (goto-char at)
                   (romacs-list-rows--drawing (romacs-list-rows--insert page before))
                   (setq romacs-list-rows--ends ends)
                   (point))))
        ;; What a window starts with stays.
        (dolist (window starts) (set-window-start window to t))
        (romacs-list-rows--settle at to t)))
    (romacs-list-rows--say)))

(defun romacs-list-rows--unsay ()
  "Remove the line saying the list is at its limit."
  (when (and (> (point-max) (point-min)) (get-text-property (1- (point-max)) 'romacs-list-rows-limit))
    (romacs-list-rows--drawing
      (delete-region (save-excursion (goto-char (1- (point-max))) (pos-bol)) (point-max)))))

(defun romacs-list-rows--say ()
  "Say there is no row, once none can come, or that the list is at its limit."
  (let ((rows (plist-get romacs-list-rows--ends :rows))
        (past (or (plist-get romacs-list-rows--ends :more) (plist-get romacs-list-rows--ends :less))))
    (cond ((and (= rows 0) (not past) (= (buffer-size) 0))
           (romacs-list-rows--drawing (romacs-list--insert-empty)))
          ((and past (> rows 0) (>= rows romacs-list-rows-limit))
           (save-excursion
             (goto-char (point-max))
             (romacs-list-rows--drawing (insert (propertize (format "⋯ %d rows shown\n" rows) 'face 'shadow 'romacs-list-rows-limit t))))))))

(defun romacs-list-rows--none-yet-p (page anchor)
  "Whether PAGE says its source has no row for ANCHOR yet."
  (and (= (romacs-list-rows--size page) 0)
       (if (or (eq anchor 'last) (eq (car-safe anchor) 'before))
           (and (plist-get page :less) (not (plist-get page :first)))
         (and (plist-get page :more) (not (plist-get page :last))))))

(defun romacs-list-rows--ask (anchor n then)
  "Ask for N rows at ANCHOR and call THEN with the page, in this buffer,
now or when it comes.  Non-nil when its rows came now."
  (let* ((buffer (current-buffer)) (asked (list nil))
         (take (lambda (page)
                 ;; With none yet, what shows stays: the source lands another page,
                 ;; or says its rows changed.
                 (let ((none (romacs-list-rows--none-yet-p page anchor)))
                   (setq romacs-list-rows--ticket (and none asked))
                   (unless none (funcall then page)))))
         (page (romacs-rows-ask romacs-list-rows--source romacs-list-rows--view anchor n
                                (lambda (page)
                                  (when (buffer-live-p buffer)
                                    (with-current-buffer buffer
                                      ;; One asked for since replaces it.
                                      (when (eq romacs-list-rows--ticket asked)
                                        ;; A narrowed list takes none: it is asked for again.
                                        (if (buffer-narrowed-p) (setq romacs-list-rows--ticket nil)
                                          (funcall take page)
                                          (romacs-list-rows--go-on))
                                        (romacs-list-rows--schedule))))))))
    (cond ((romacs-rows-page-p page)
           (funcall take page)
           (not (romacs-list-rows--none-yet-p page anchor)))
          (t (setcar asked page)
             (setq romacs-list-rows--ticket asked)
             nil))))

(defun romacs-list-rows--cancel ()
  "Stop waiting for a page and growing."
  (when romacs-list-rows--ticket
    (let ((ticket (car romacs-list-rows--ticket)))
      (setq romacs-list-rows--ticket nil)
      (when ticket (romacs-rows-cancel romacs-list-rows--source ticket))))
  (when romacs-list-rows--timer (cancel-timer romacs-list-rows--timer) (setq romacs-list-rows--timer nil)))

;;; Growth

(defun romacs-list-rows--wants (&optional end)
  "Which end grows next, `more' or `less', or nil: whole, or at its limit.
With END, whether that one does."
  (let ((ends romacs-list-rows--ends))
    (and ends (< (plist-get ends :rows) romacs-list-rows-limit)
         ;; With no KEY to go on from, the source has none yet, and says when.
         (cond ((and (not (eq end 'less)) (plist-get ends :more) (cdr (plist-get ends :last))) 'more)
               ((and (not (eq end 'more)) (plist-get ends :less) (cdr (plist-get ends :first))) 'less)))))

(defun romacs-list-rows--grow-once (end &optional n changed)
  "Add a slice at END, of N rows at most.  Non-nil when its rows came now;
`changed' when the source has changed since the stretch was read: nothing
is added, and CHANGED called, by default to draw the list again."
  (let* ((ends romacs-list-rows--ends) (before (eq end 'less)) (stale nil)
         (n (min (or n romacs-list-rows-slice) (- romacs-list-rows-limit (plist-get ends :rows))))
         (now (romacs-list-rows--ask (if before `(before . ,(plist-get ends :first)) `(after . ,(plist-get ends :last))) n
                                     (lambda (page)
                                       (cond ((not (eq buffer-undo-list t))) ; Asked for again, once it may be.
                                             ((equal (plist-get page :stamp) (plist-get ends :stamp))
                                              (romacs-list-rows--add page before))
                                             (t (setq stale t romacs-list-rows--jump nil)
                                                (funcall (or changed #'romacs-list-rows-redraw))))))))
    (if stale 'changed now)))

(defun romacs-list-rows--growable-p ()
  "Whether the list may grow now: shown whole, its text no one's to undo."
  (and (not romacs-list-rows--ticket) (not romacs-list-rows--due) (romacs-list-rows--wants) (not (buffer-narrowed-p))
       (eq buffer-undo-list t) (romacs-list-windows (current-buffer))))

(defun romacs-list-rows--drawable-p ()
  "Whether the list is to be drawn, and may be now."
  (and romacs-list-rows--due (not romacs-list-rows--ticket) (not (buffer-narrowed-p))
       (romacs-list-windows (current-buffer))))

(defun romacs-list-rows--turn (buffer)
  "Draw BUFFER's list or grow it for a turn, and arrange the next."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq romacs-list-rows--timer nil)
      (let ((until (+ (float-time) romacs-list-rows--budget)) (rest t))
        (unwind-protect
            (condition-case err
                (if (romacs-list-rows--drawable-p)
                    (progn
                      (when (eq (cdr romacs-list-rows--due) #'romacs-list-rows-redraw)
                        (setq romacs-list-rows--rests (+ (float-time) romacs-list-rows--often)))
                      (funcall (car romacs-list-rows--due))
                      (unless romacs-list-rows--due (romacs-list-rows--go-on))
                      (setq rest nil))
                  (while (and (romacs-list-rows--growable-p)
                              (eq (setq rest (romacs-list-rows--grow-once (romacs-list-rows--wants))) t)
                              (not (input-pending-p))
                              (< (float-time) until)))
                  (setq rest (and (eq rest 'changed) 'changed)))
              (error (message "Rows: %s" (error-message-string err))))
          (when rest (setq romacs-list-rows--rests (+ (float-time) romacs-list-rows--rest)))
          ;; After an error or a quit, the next command in the list goes on.
          (unless (eq rest t) (romacs-list-rows--schedule)))))))

(defun romacs-list-rows--schedule ()
  "Arrange the next turn, once Emacs is idle."
  (when (and (not romacs-list-rows--timer) (not (eq romacs-list-rows--rests t))
             (or (romacs-list-rows--drawable-p) (romacs-list-rows--growable-p)))
    (let ((rests (- (or romacs-list-rows--rests 0) (float-time))) (idle (current-idle-time)))
      (setq romacs-list-rows--timer
            (if (> rests 0)
                (run-at-time rests nil #'romacs-list-rows--turn (current-buffer))
              (run-with-idle-timer (if idle (time-add idle 0.001) 0.01) nil #'romacs-list-rows--turn (current-buffer)))))))

(defun romacs-list-rows--freshen (&optional whole)
  "Go on drawing the list, if it is to be drawn: for a turn, or until it is
when WHOLE."
  (while (and romacs-list-rows--due (not romacs-list-rows--ticket) (not (buffer-narrowed-p))
              (progn (funcall (car romacs-list-rows--due)) whole))))

(defun romacs-list-rows--grow-until (there end)
  "Grow at END, or both when nil, until THERE returns non-nil, which it
returns: while rows come now, and the source changes less than three times."
  (romacs-list-rows--freshen)
  (let ((changes 0) (got t) (is nil))
    (while (and (not romacs-list-rows--due) (not (setq is (funcall there))) got (romacs-list-rows--wants end) (< changes 3)
                (not romacs-list-rows--ticket) (not (buffer-narrowed-p)) (eq buffer-undo-list t))
      (setq got (romacs-list-rows--grow-once (romacs-list-rows--wants end)))
      (when (eq got 'changed) (setq changes (1+ changes))))
    is))

(defun romacs-list-rows-grow (&optional end)
  "Grow the list to its END, `less' or `more', or to both: C-g leaves it
where it got to.  Non-nil when it is there."
  (romacs-list-rows--freshen t)
  (romacs-list-rows--grow-until #'ignore end)
  (not (or romacs-list-rows--due (romacs-list-rows--wants end))))

(defun romacs-list-rows--until (jump end)
  "Grow at END until JUMP returns non-nil, now or as rows come."
  (setq romacs-list-rows--jump nil)
  (when (and (not (romacs-list-rows--grow-until jump end)) (or romacs-list-rows--ticket romacs-list-rows--due))
    (setq romacs-list-rows--jump (cons jump end))))

(defun romacs-list-rows--go-on ()
  "Go on with a jump that waits for rows."
  (pcase romacs-list-rows--jump
    (`(,jump . ,end) (romacs-list-rows--until jump end)
                     (dolist (window (romacs-list-windows (current-buffer)))
                       (when (eq window (selected-window)) (set-window-point window (point)))))))

(defun romacs-list-rows--drop-jump ()
  "Wait for no row: another command runs, and may move the selected window."
  (setq romacs-list-rows--jump nil
        romacs-list-rows--spots (assq-delete-all (selected-window) romacs-list-rows--spots)))

;;; Showing a source

(defun romacs-list-rows--page-size ()
  "The rows a list's first page has: what its windows show, twice."
  (min (max 1 romacs-list-rows-limit)
       (* 2 (apply #'max 30 (mapcar #'window-body-height (romacs-list-windows (current-buffer)))))))

(cl-defun romacs-list-rows--show (anchor place &key id first again (top (eq anchor 'first)))
  "Show the page at ANCHOR, then call PLACE.  With ID, the page must start
with the row it names, else the first is shown, and FIRST called.  Past the
last row, the last page is, and FIRST called with its last row's place.
While no row that matches the view's filter is found, what shows stays,
and the next turn looks on; AGAIN shows from the start.  With TOP no row
before ANCHOR matches."
  (romacs-list-rows--cancel)
  (widen)
  (let ((draw (lambda () (romacs-list-rows--show anchor place :id id :first first :again again :top top)))
        (done nil))
    (setq romacs-list-rows--due (cons draw (or again (setq again draw))) romacs-list-rows--named nil)
    (when (eq romacs-list-rows--rests t) (setq romacs-list-rows--rests nil))
    (unwind-protect
        (progn
          (romacs-list-rows--ask
           anchor (romacs-list-rows--page-size)
           (lambda (page)
             (let ((none (= (romacs-list-rows--size page) 0)))
               (cond ((and id (not (equal id (car (romacs-list-rows--end page nil)))))
                      (romacs-list-rows--show 'first first))
                     ((and none (plist-get page :more) (plist-get page :last)
                           (memq (or (car-safe anchor) anchor) '(first after at)))
                      (setcar romacs-list-rows--due
                              (lambda ()
                                (romacs-list-rows--show `(after nil . ,(plist-get page :last)) place :first first :again again :top top))))
                     ((and none (not top) (not (plist-get page :more)) (memq (car-safe anchor) '(at after)))
                      (romacs-list-rows--show 'last (lambda ()
                                                      (goto-char (point-max))
                                                      (unless (bobp) (forward-line -1))
                                                      (funcall (or first #'romacs-list-rows--place) (point)))
                                              :again again))
                     (t (romacs-list-rows--start (if (and top (consp anchor)) `(:less nil ,@page) page))
                        (funcall place)
                        (romacs-list-highlight))))))
          (setq done t))
      (unless done (setq romacs-list-rows--rests t))))
  (romacs-list-rows--schedule))

(defun romacs-list-rows-show (source &optional view keep)
  "Show SOURCE's rows in the current list, VIEW of them, from the first;
with KEEP, each window on the row it is on now, found by its id among
SOURCE's, as `romacs-list-rows-redraw' keeps them.  KEEP a spot
(`romacs-list-rows-spot'): on that row, or where it would be."
  (let ((spots (cond ((consp keep) (mapcar (lambda (w) (cons w keep)) (or (romacs-list-windows (current-buffer)) '(nil))))
                     ((and keep romacs-list-rows--ends) (romacs-list-rows--window-spots)))))
    (romacs-list-rows--leave)
    (romacs-list-rows--use source view)
    (if spots (romacs-list-rows--show-spots spots)
      (romacs-list-rows--show 'first (lambda () (romacs-list-rows--place (point-min)))))))

(defun romacs-list-rows--use (source view)
  "Make SOURCE, VIEW of it, the list's rows, none of them shown yet."
  (setq mode-line-process (romacs-list-filter-lighter (plist-get view :filter)))
  (setq romacs-list-rows--source source romacs-list-rows--view view romacs-list-rows--ends nil
        romacs-list-rows--spots nil romacs-list-rows--jump nil romacs-list-rows--rests nil romacs-list-rows--due nil
        romacs-list-rows--asked nil romacs-list-rows--named nil)
  (let ((buffer (current-buffer)))
    (romacs-rows-listen source buffer (lambda (ids) (romacs-list-rows--changed buffer ids)))))

(defun romacs-list-rows--leave ()
  "Show the source no more: its buffer goes, or leaves the mode."
  (romacs-list-rows--cancel)
  (when romacs-list-rows--source
    (romacs-rows-unlisten romacs-list-rows--source (current-buffer))))

(defun romacs-list-rows--changed (buffer ids)
  "Draw BUFFER's list again soon, when it shows: its source's rows changed,
those named IDS alone when non-nil."
  (with-current-buffer buffer
    (romacs-list-rows--cancel)
    (let ((renews (eq (car romacs-list-rows--due) #'romacs-list-rows--renew)))
      (setq renews (and ids (if romacs-list-rows--due (and renews romacs-list-rows--named) t))
            romacs-list-rows--named (and renews (append ids romacs-list-rows--named))
            romacs-list-rows--due
            (cond (renews (cons #'romacs-list-rows--renew #'romacs-list-rows-redraw))
                  (romacs-list-rows--due (cons (cdr romacs-list-rows--due) (cdr romacs-list-rows--due)))
                  (t (cons #'romacs-list-rows-redraw #'romacs-list-rows-redraw)))))
    (when (eq romacs-list-rows--rests t) (setq romacs-list-rows--rests nil))
    (romacs-list-rows--schedule)))

(defun romacs-list-rows--place (position)
  "Point, and the list's windows, at POSITION."
  (goto-char position)
  (dolist (window (romacs-list-windows (current-buffer))) (set-window-point window position)))

;;; Where point is

(defun romacs-list-rows--spot (&optional window)
  "Where point is, or WINDOW's: (ID KEY LINE COLUMN), its row, how many lines
of the window are above it and its column; nil on no row.  With no KEY, as
some sources give none, it is found as rows come."
  (save-excursion
    (when window (goto-char (window-point window)))
    (when-let* ((ends romacs-list-rows--ends)
                (row (get-text-property (pos-bol) 'romacs-list-row)))
      (let ((key (romacs-list-rows--key row)) (start (and window (window-start window))))
        (list (get-text-property (pos-bol) 'romacs-list-id) key
              (if (and start (<= start (point))) (min (window-body-height window) (count-lines start (pos-bol))) 0)
              (current-column))))))

(defun romacs-list-rows-spot ()
  "The row at point as plain data, for `romacs-list-rows-show' to find it
again in another session, or nil."
  (romacs-list-rows--spot (get-buffer-window nil t)))

(defun romacs-list-rows--key (row)
  "The KEY of ROW, point's, where the source gives one for any row."
  (when-let* ((key (romacs-rows-source-key romacs-list-rows--source)))
    (funcall key row (cdr (plist-get romacs-list-rows--ends :first)) (count-lines (point-min) (pos-bol)))))

(defun romacs-list-rows--here-p (where)
  "Whether WHERE is as it was left: a window that shows the list, a marker
the mark is still at."
  (if (markerp where) (and (eq (marker-buffer where) (current-buffer)) (equal (mark t) (marker-position where)))
    (and (window-live-p where) (eq (window-buffer where) (current-buffer)))))

(defun romacs-list-rows--find (id from to)
  "Where in FROM..TO the row named ID starts, or nil."
  (or (text-property-any from to 'romacs-list-id id)
      ;; One read anew is `equal' at most.
      (unless (or (symbolp id) (fixnump id))
        (cl-loop for at = from then (next-single-property-change at 'romacs-list-id nil to)
                 while (< at to)
                 when (equal (get-text-property at 'romacs-list-id) id) return at))))

(defun romacs-list-rows--put (window spot position)
  "Put WINDOW, if it still shows the list, at SPOT, whose row is at
POSITION; return where."
  (pcase-let* ((`(,_ ,_ ,line ,column) spot)
               (`(,position . ,start)
                (save-excursion
                  (goto-char position)
                  (move-to-column (or column 0))
                  (cons (point) (progn (forward-line (- line)) (point))))))
    (when (romacs-list-rows--here-p window)
      (set-window-start window start t)
      (set-window-point window position))
    position))

(defvar romacs-list-rows--settling nil "Non-nil during synchronous redraw growth so fallback runs before drop.")
(defun romacs-list-rows--settle (from to &optional exhaust)
  "Put what waits for rows in FROM..TO; with EXHAUST, drop unfound windows
once an unfiltered source has both `:more' and `:less' nil."
  (let ((done (and exhaust (not romacs-list-rows--settling) romacs-list-rows--ends (not (plist-get romacs-list-rows--view :filter)) (not (plist-get romacs-list-rows--ends :more)) (not (plist-get romacs-list-rows--ends :less)))))
    (setq romacs-list-rows--spots
          (seq-remove (pcase-lambda (`(,where . ,spot))
                        (or (not (romacs-list-rows--here-p where))
                            (when-let* ((at (romacs-list-rows--find (car spot) from to)))
                              (if (markerp where) (progn (set-marker (mark-marker) (romacs-list-rows--put nil spot at)) (set-marker where nil))
                                (romacs-list-rows--put where spot at)) t)
                            (and done (windowp where))))
                      romacs-list-rows--spots))))

(defun romacs-list-rows--await (spots)
  "Put the windows and the mark of SPOTS, or where they have moved since, on
their rows, now or as they come."
  (setq romacs-list-rows--spots
        (mapcar (pcase-lambda (`(,where . ,spot)) (cons (if (eq where 'mark) (copy-marker (mark-marker)) where) spot))
                (append romacs-list-rows--moved
                        (seq-remove (lambda (spot) (or (null (car spot)) (assq (car spot) romacs-list-rows--moved)
                                                       (and (markerp (car spot)) (assq 'mark romacs-list-rows--moved))))
                                    spots)))
        romacs-list-rows--moved nil)
  (romacs-list-rows--settle (point-min) (point-max))
  ;; No region ends at a row that does not show.
  (when (seq-some (lambda (spot) (markerp (car spot))) romacs-list-rows--spots) (deactivate-mark)))

(defun romacs-list-rows--points ()
  "Where each window and the mark are: each (WHERE . POSITION)."
  `(,@(when (mark t) `((mark . ,(mark t))))
    ,@(mapcar (lambda (window) (cons window (window-point window))) (romacs-list-windows (current-buffer)))))

(defun romacs-list-rows--moves ()
  "What has moved since the list was asked for, on a row: each (WHERE . SPOT)."
  (let ((asked romacs-list-rows--asked))
    (seq-filter #'cdr
                (mapcar (pcase-lambda (`(,where . ,position))
                          (cons where (and (not (eql position (cdr (assq where asked))))
                                           (if (eq where 'mark) (save-excursion (goto-char position) (romacs-list-rows--spot))
                                             (romacs-list-rows--spot where)))))
                        (and asked (romacs-list-rows--points))))))

(defun romacs-list-rows--bol (window)
  "Beginning of WINDOW's current row in this buffer."
  (save-excursion (goto-char (window-point window)) (pos-bol)))

(defun romacs-list-rows--settle-windows (base-pos offsets)
  "Grow up to OFFSETS' span (capped at 200 rows) to settle waiting windows;
drop unfound windows once both `:more' and `:less' are nil."
  (let* ((have (or (plist-get romacs-list-rows--ends :rows) 0)) (pending nil)
         (target (min (+ (count-lines (point-min) base-pos) (apply #'max 0 (mapcar #'cdr offsets)) 2) (+ have 200))))
    (let ((romacs-list-rows--settling t))
      (while (and (seq-some (lambda (s) (windowp (car s))) romacs-list-rows--spots)
                  (< (plist-get romacs-list-rows--ends :rows) target) (romacs-list-rows--wants 'more)
                  (let ((res (romacs-list-rows--grow-once 'more (- target (plist-get romacs-list-rows--ends :rows)))))
                    (if (eq res t) t (setq pending (null res)) nil)))))
    (unless pending
      (dolist (spot (copy-sequence romacs-list-rows--spots))
        (when-let* (((windowp (car spot))) (off (cdr (assq (car spot) offsets))))
          (let ((pos (save-excursion (goto-char base-pos) (forward-line off)
                       (while (and (not (bobp)) (or (eobp) (not (get-text-property (pos-bol) 'romacs-list-row)))) (forward-line -1)) (pos-bol))))
            (romacs-list-rows--put (car spot) (cdr spot) pos))))
      (romacs-list-rows--settle (point-min) (point-min) t))))

(defun romacs-list-rows--show-spots (spots &optional strict)
  "Show the rows at SPOTS, each (WHERE . SPOT): the first window's at once,
the others' and the mark's as they come.  With no spot, or, STRICT, its row
not shown, from the first row."
  (setq romacs-list-rows--asked (cons t (romacs-list-rows--points)))
  (let* ((one (seq-find (lambda (spot) (and (or (null (car spot)) (windowp (car spot))) (caddr spot))) spots))
         (others (remq one spots))
         (offsets (when (and (windowp (car one)) (romacs-list-rows--here-p (car one)))
                    (let ((base (romacs-list-rows--bol (car one))))
                      (cl-loop for (w . _) in others
                               when (and (windowp w) (romacs-list-rows--here-p w) (>= (romacs-list-rows--bol w) base))
                               collect (cons w (count-lines base (romacs-list-rows--bol w)))))))
         (first (lambda (&optional position)
                  (romacs-list-rows--place (or position (point-min)))
                  (romacs-list-rows--await others))))
    (pcase one
      (`(,window . (,id ,key ,line . ,_))
       (romacs-list-rows--show
        `(at ,id . ,key)
        (lambda ()
          (setq romacs-list-rows--spots nil)
          (let ((at (copy-marker (or (romacs-list-rows--find id (point-min) (point-max)) (point-min)))))
            (when (and (> line 0) (romacs-list-rows--wants 'less)) (romacs-list-rows--grow-once 'less line #'ignore))
            (goto-char (romacs-list-rows--put window (cdr one) at))
            (set-marker at nil))
          (let ((base (pos-bol))) (romacs-list-rows--await others) (romacs-list-rows--settle-windows base offsets))
          (when (eq (window-buffer (selected-window)) (current-buffer)) (goto-char (window-point (selected-window)))))
        :id (and strict id) :first first))
      (_ (romacs-list-rows--show 'first first)))))

(defun romacs-list-rows--window-spots ()
  "Every window's spot, the selected one's first (or the earliest when all
windows fit inside `romacs-list-rows-limit'), and the mark's."
  (let* ((windows (romacs-list-windows (current-buffer)))
         (windows (if (memq (selected-window) windows) (cons (selected-window) (delq (selected-window) windows)) windows))
         (waiting (seq-filter (lambda (spot) (romacs-list-rows--here-p (car spot))) romacs-list-rows--spots))
         (sorted (and (cdr windows) (not waiting)
                      (sort (copy-sequence windows) (lambda (a b) (< (romacs-list-rows--bol a) (romacs-list-rows--bol b))))))
         (windows (if (and sorted (< (count-lines (romacs-list-rows--bol (car sorted))
                                                  (romacs-list-rows--bol (car (last sorted))))
                                     romacs-list-rows-limit)) sorted windows)))
    (seq-filter #'cdr
                `(,@(if windows (mapcar (lambda (w) (cons w (or (cdr (assq w waiting)) (romacs-list-rows--spot w)))) windows)
                      (list (cons nil (romacs-list-rows--spot))))
                  ,@(when (and (mark t) (not (seq-some (lambda (spot) (markerp (car spot))) waiting)))
                      (list (cons 'mark (save-excursion (goto-char (mark t)) (romacs-list-rows--spot)))))
                  ,@(seq-remove (lambda (spot) (memq (car spot) windows)) waiting)))))

(defun romacs-list-rows-redraw (&optional asked)
  "Draw the list again, its rows read anew: each window keeps its row.  A
narrowed list only when ASKED: it is widened."
  (when romacs-list-rows--source
    (if (or asked (not (buffer-narrowed-p)))
        (if (and romacs-list-rows--due (not (eq (cdr romacs-list-rows--due) #'romacs-list-rows-redraw)))
            ;; Not drawn yet: from the start.
            (funcall (cdr romacs-list-rows--due))
          (romacs-list-rows--show-spots (romacs-list-rows--window-spots)))
      (when (memq (car romacs-list-rows--due) '(nil romacs-list-rows--renew))
        (setq romacs-list-rows--due (cons #'romacs-list-rows-redraw #'romacs-list-rows-redraw)
              romacs-list-rows--named nil)))))

;;; Rows as they were, or changed in place

(defun romacs-list-rows--laid-out-p ()
  "Whether the list is text, laid out as it would be now."
  (let ((width (romacs-list-columns (current-buffer))))
    (and romacs-list-rows--ends (eql romacs-list-drawn-width width)
         (equal romacs-list-rows--printed (romacs-list-rows--spec romacs-list-rows-columns width)))))

(defun romacs-list-rows-current-p ()
  "Whether the list, but for rows its source named, shows what a draw would."
  (and (memq (car romacs-list-rows--due) '(nil romacs-list-rows--renew)) (romacs-list-rows--laid-out-p)
       (romacs-rows-current-p romacs-list-rows--source (plist-get romacs-list-rows--ends :since)
                              (plist-get romacs-list-rows--ends :read))))

(defun romacs-list-rows--shown ()
  "Bring the list, shown again, up to its source: its `romacs-list-shown-function'."
  (if (romacs-list-rows-current-p) (romacs-list-rows--freshen) (romacs-list-rows-redraw))
  (romacs-list-rows--schedule))

(defun romacs-list-rows--renewal (id)
  "The row named ID read anew: (POSITION . PAGE), POSITION of its line, nil
when neither the list nor its source has it; or `moved'."
  (let* ((at (romacs-list-rows--find id (point-min) (point-max)))
         (key (if at (save-excursion (goto-char at) (romacs-list-rows--key (get-text-property at 'romacs-list-row)))
                (cdr (plist-get romacs-list-rows--ends :first))))
         (page (romacs-rows-ask romacs-list-rows--source romacs-list-rows--view `(at ,id . ,key) 1 #'ignore)))
    (if (not (romacs-rows-page-p page)) (progn (romacs-rows-cancel romacs-list-rows--source page) 'moved)
      (let ((there (and (> (romacs-list-rows--size page) 0) (equal id (car (romacs-list-rows--end page nil))))))
        (if (and (eq there (and at t)) (or (not at) (equal key (plist-get page :first)))) (cons at page) 'moved)))))

(defun romacs-list-rows--rewrite (at page)
  "Write the line at AT anew as PAGE's row, each window, the mark and point at
its column."
  (let* ((windows (seq-filter (lambda (window) (= (romacs-list-rows--bol window) at)) (romacs-list-windows (current-buffer))))
         (columns (mapcar (lambda (window) (save-excursion (goto-char (window-point window)) (current-column))) windows))
         (column (and (= (pos-bol) at) (current-column)))
         (mark (and (mark t) (save-excursion (goto-char (mark t)) (and (= (pos-bol) at) (current-column))))))
    (save-excursion
      (goto-char at)
      (romacs-list-rows--drawing
        ;; Its newline last: what is on the next line's start stays there.
        (delete-region at (pos-eol))
        (romacs-list-rows--insert page)
        (delete-char 1)))
    (when mark (set-marker (mark-marker) (save-excursion (goto-char at) (move-to-column mark) (point))))
    (when column (goto-char at) (move-to-column column))
    (cl-loop for window in windows for column in columns
             do (set-window-point window (save-excursion (goto-char at) (move-to-column column) (point))))))

(defun romacs-list-rows--renew ()
  "Write the rows of `romacs-list-rows--named' anew, each in its place; draw
the list again when one came, went or moved, or they are too many to look for."
  (let* ((ids (delete-dups (prog1 romacs-list-rows--named (setq romacs-list-rows--named nil))))
         (renewals (and ids (length< ids (romacs-list-rows--page-size)) (romacs-list-rows--laid-out-p)
                        (< (* (length ids) (plist-get romacs-list-rows--ends :rows)) romacs-list-rows--looks)
                        (not (plist-get romacs-list-rows--view :filter))
                        (mapcar #'romacs-list-rows--renewal ids)))
         (stamps (delete-dups (mapcar (lambda (renewal) (plist-get (cdr-safe renewal) :stamp)) renewals))))
    (if (or (null renewals) (memq 'moved renewals) (cdr stamps)) (romacs-list-rows-redraw)
      (let ((inhibit-quit t))
        ;; Last first: a line written anew moves no line before it.
        (pcase-dolist (`(,at . ,page) (sort (seq-filter #'car renewals) (lambda (a b) (> (car a) (car b)))))
          (romacs-list-rows--rewrite at page))
        (setq romacs-list-rows--ends (plist-put (copy-sequence romacs-list-rows--ends) :stamp (car stamps))
              romacs-list-rows--due nil))
      (romacs-list-highlight))))

;;; The filter

(defun romacs-list-rows--filter (text spots)
  "Show the rows matching TEXT, all when it is empty: the row of SPOTS in
its place if it does, else from the first.  On an error, as before.  The
region, whose rows these are no more, is not active."
  (let ((filter (and (not (string-empty-p text)) text))
        (view romacs-list-rows--view) (process mode-line-process)
        (due romacs-list-rows--due) (rests romacs-list-rows--rests) (asked romacs-list-rows--asked) (done nil))
    (setq romacs-list-rows--view (plist-put (plist-put (copy-sequence view) :filter filter)
                                            :cells (mapcar #'cadr romacs-list-rows-columns))
          mode-line-process (romacs-list-filter-lighter filter))
    (deactivate-mark)
    (unwind-protect (progn (romacs-list-rows--show-spots spots t) (setq done t))
      (unless done
        ;; A page asked for then was given back: it is asked for again.
        (setq romacs-list-rows--view view mode-line-process process
              romacs-list-rows--due due romacs-list-rows--rests rests romacs-list-rows--asked asked)
        (romacs-list-rows--schedule)))))

(defvar-local romacs-list-rows-filter-command nil
  "When non-nil, command that owns filtering for this list buffer.
`romacs-list-rows-filter' delegates to it instead of applying a local row view.")

(defun romacs-list-rows-filter-text ()
  "Return the active row filter text for the current list, or nil."
  (plist-get romacs-list-rows--view :filter))

(defun romacs-list-rows-filter ()
  "Read words and show only the rows that match them, as they are typed
\(`romacs-match-rows').  Quitting shows what was shown."
  (interactive nil romacs-list-rows-mode)
  (if romacs-list-rows-filter-command
      (call-interactively romacs-list-rows-filter-command)
    (let* ((list (current-buffer))
           (before (or (plist-get romacs-list-rows--view :filter) ""))
           (spots (romacs-list-rows--window-spots))
           (shown before))
      (romacs-list-read-filter
       before
       (lambda (text)
         (when (buffer-live-p list)
           (with-current-buffer list
             (unless (equal text shown)
               (romacs-list-rows--filter text spots)
               (setq shown text))
             ;; What failed goes on.
             (romacs-list-rows--schedule))))))))

(defun romacs-list-rows-search ()
  "Filter a list of more than `romacs-list-rows-search-limit' rows; search
a shorter one's text."
  (interactive nil romacs-list-rows-mode)
  (let ((until (+ (float-time) (* 4 romacs-list-rows--budget))))
    (romacs-list-rows--grow-until
     (lambda () (or (> (or (plist-get romacs-list-rows--ends :rows) 0) romacs-list-rows-search-limit) (> (float-time) until)))
     nil))
  (call-interactively
   (if (or romacs-list-rows--due (romacs-list-rows--wants)
           (> (or (plist-get romacs-list-rows--ends :rows) 0) romacs-list-rows-search-limit))
       #'romacs-list-rows-filter
     #'isearch-forward)))

;;; Commands

(defun romacs-list-rows-last ()
  "Move to the list's last row."
  (interactive nil romacs-list-rows-mode)
  (push-mark)
  (romacs-list-rows--until
   (lambda ()
     (goto-char (point-max))
     (while (and (not (bobp)) (or (eobp) (not (get-text-property (pos-bol) 'romacs-list-row)))) (forward-line -1))
     (or (buffer-narrowed-p) (not (plist-get romacs-list-rows--ends :more))))
   'more))

(defun romacs-list-rows-show-last ()
  "Move to the list's last row, the mark left on the row point was on, by
showing its source's last page without the rows before it when the list
does not reach there yet: those come as they are scrolled to, and the
mark goes to its row as it comes (`romacs-list-rows--pop-mark')."
  (if (and romacs-list-rows--ends (not romacs-list-rows--due) (not (plist-get romacs-list-rows--ends :more)))
      (romacs-list-rows-last)
    (let ((spot (romacs-list-rows--spot)))
      (push-mark)
      (romacs-list-rows--show 'last (lambda ()
                                      (goto-char (point-max))
                                      (while (and (not (bobp)) (or (eobp) (not (get-text-property (pos-bol) 'romacs-list-row))))
                                        (forward-line -1))
                                      (romacs-list-rows--place (point))
                                      (when spot (romacs-list-rows--await (list (cons 'mark spot)))))))))

(defun romacs-list-rows--pop-mark ()
  "Before the mark is popped while its row has not come, show that row
and put the mark on it, so the pop goes there."
  (when-let* (((and (eq this-command 'set-mark-command) (consp current-prefix-arg)))
              (spot (cdr (seq-find (lambda (spot) (and (markerp (car spot)) (romacs-list-rows--here-p (car spot))))
                                   romacs-list-rows--spots))))
    (save-excursion
      (romacs-list-rows--show-spots (list (cons (selected-window) spot)) t)
      (when (equal (get-text-property (pos-bol) 'romacs-list-id) (car spot))
        (set-marker (mark-marker) (point))))))

(defun romacs-list-rows-first ()
  "Move to the list's first row."
  (interactive nil romacs-list-rows-mode)
  (push-mark)
  (romacs-list-rows--until
   (lambda ()
     (goto-char (point-min))
     (or (buffer-narrowed-p) (not (plist-get romacs-list-rows--ends :less))))
   'less))

(defun romacs-list-rows-find (id key)
  "Move to the row named ID, of the source's KEY; return its start, or nil.
No text yet, its page is shown; with more windows, it is grown to if it can."
  (let ((there (lambda () (romacs-list-goto id))) (windows (romacs-list-windows (current-buffer))))
    (cond ((or (funcall there) (and (cdr windows) (romacs-list-rows--grow-until there nil))))
          ((not (or (buffer-narrowed-p) (and (cdr windows) (< (plist-get romacs-list-rows--ends :rows) romacs-list-rows-limit))))
           (romacs-list-rows--show-spots
            `((,(car windows) ,id ,key ,(if windows (/ (window-body-height (car windows)) 2) 0) 0)
              ,@(assq-delete-all (car windows) (romacs-list-rows--window-spots))) t)
           (funcall there)))))

(defun romacs-list-rows-goto (n)
  "Move to row N, counted from 1."
  (interactive "NRow: " romacs-list-rows-mode)
  (push-mark)
  (romacs-list-rows--until
   (lambda ()
     (unless (plist-get romacs-list-rows--ends :less)
       (romacs-list-rows--until
        (lambda ()
          (goto-char (point-min))
          (and (= (forward-line (1- n)) 0) (get-text-property (point) 'romacs-list-row)))
        'more)
       (unless (get-text-property (pos-bol) 'romacs-list-row) (forward-line -1))
       t))
   'less))

(defvar-keymap romacs-list-rows-mode-map
  :doc "Keys of a list of a source's rows."
  :parent romacs-list-mode-map
  "<remap> <end-of-buffer>" #'romacs-list-rows-last
  "<remap> <beginning-of-buffer>" #'romacs-list-rows-first
  "<remap> <isearch-forward>" #'romacs-list-rows-search
  "/" #'romacs-list-rows-filter
  "<remap> <goto-line>" #'romacs-list-rows-goto)

(define-derived-mode romacs-list-rows-mode romacs-list-mode "Rows"
  "A list of a source's rows, however many (romacs-list-rows.el)."
  :interactive nil
  (setq-local buffer-undo-list t
              romacs-list-redraw-function #'romacs-list-rows-redraw
              romacs-list-shown-function #'romacs-list-rows--shown)
  (add-hook 'pre-command-hook #'romacs-list-rows--drop-jump nil t)
  (add-hook 'pre-command-hook #'romacs-list-rows--pop-mark nil t)
  ;; Widened, shown again or past an error, it goes on.
  (add-hook 'post-command-hook #'romacs-list-rows--schedule nil t)
  (add-hook 'kill-buffer-hook #'romacs-list-rows--leave nil t)
  (add-hook 'change-major-mode-hook #'romacs-list-rows--leave nil t))

(provide 'romacs-list-rows)
;;; romacs-list-rows.el ends here
