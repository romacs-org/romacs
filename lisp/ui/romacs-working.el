;;; romacs-working.el --- A thread that says how work goes  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A row at work, in a list or a chat, is marked by a text of its own:
;;
;;   (insert (romacs-working-mark COLS))   ; a twisted thread, 2 or 4 columns
;;
;; It is a film (romacs-film.el), so any number of rows cost what one does
;; and none is registered.  Work nothing was heard of lately takes the same
;; mark with SILENT, one loose strand, and `romacs-working-turn' shows a
;; mark just written unwind or wind to what it is.
;;
;; The working thread: a row of cells in a buffer's text that the render
;; thread animates by itself (romacs-animate.el), so it moves while the
;; evaluator is busy, and tells "alive, working" from "frozen".  It says
;; how a piece of work goes:
;;
;;   idle     slack and still: a line sagging in its middle
;;   running  a wave travels along it; a knot, thicker and in the
;;            text's colour, rides it a step for each piece of progress
;;   waiting  a taut, solid bar, still (no clock runs while the user is
;;            asked): the work waits on its user
;;   failed   cut, still
;;
;; Any module shows one over COLS characters of its own text (a long
;; command, a mail send, a build, an agent's turn):
;;
;;   (romacs-working-show ID BUFFER START COLS &optional WORK)
;;   (romacs-working-set ID WORK)
;;   (romacs-working-advance ID &optional N)  ; N pieces of progress
;;   (romacs-working-stop ID)
;;
;; START is where a line of BUFFER begins: a position, or a marker of the
;; caller's that the thread follows as text before it changes.  The
;; caller puts `romacs-working-still' there, COLS braille characters; the
;; thread then owns their look: it rewrites its still frame in place (no
;; marker moves, nothing is recorded to undo), and the display draws its
;; motion over them.  Each state's colour is a
;; face's.  At rest (idle, failed) the display draws nothing for it.
;;
;; Waiting and failed are the kit's warning and error
;; (lisp/ui/romacs-ui-faces.el), which keep apart on any theme.  Running is
;; a colour of the theme's own that cannot read as an error: its accent,
;; else its blue or cyan, else what links are drawn in, the first far from
;; what `error' is drawn in and from the background
;; (`romacs-working--derive', on every theme change).

;;; Code:

(require 'cl-lib)
(require 'romacs-animate)
(require 'romacs-film)
(require 'romacs-theme)
(require 'romacs-chrome)
(require 'romacs-ui-faces)

(defface romacs-working-idle '((t :inherit shadow)) "The working thread, idle.")
(defface romacs-working-running '((t :inherit link :underline nil))
  "Work that runs: the working thread, and every view's running mark.
Its colour is derived from the theme (`romacs-working--derive').")
(defface romacs-working-waiting '((t :inherit romacs-ui-warning))
  "Work that waits on its user: the working thread, and every view's
mark of it, in the colour that tints the card it is on.")
(defface romacs-working-failed '((t :inherit romacs-ui-error)) "The working thread, failed.")

(defconst romacs-working-fps 30 "Frames a second of a moving thread.")

(declare-function romacs-theme-color "romacs-theme" (slot &optional theme))
(declare-function color-name-to-rgb "color" (color &optional frame))

(defun romacs-working--rgb (colour)
  "COLOUR as (R G B) in [0, 1]: a #rrggbb's own channels, else as the
frame resolves its name; nil when it cannot."
  (if (and (stringp colour) (string-match "\\`#\\([[:xdigit:]]\\{2\\}\\)\\([[:xdigit:]]\\{2\\}\\)\\([[:xdigit:]]\\{2\\}\\)\\'" colour))
      (mapcar (lambda (i) (/ (string-to-number (match-string i colour) 16) 255.0)) '(1 2 3))
    (ignore-errors (color-name-to-rgb colour))))

(defun romacs-working--far-p (colour others)
  "Whether COLOUR is far from each of OTHERS, colours: their RGB distance
over a quarter of the widest (a red and an amber are far)."
  (when-let* ((rgb (romacs-working--rgb colour)))
    (cl-every (lambda (other)
                (let ((o (and other (romacs-working--rgb other))))
                  (or (null o) (> (sqrt (apply #'+ (cl-mapcar (lambda (a b) (expt (- a b) 2)) rgb o))) 0.25))))
              others)))

(defun romacs-working--hue (colour)
  "COLOUR's hue in degrees, or nil for a grey (saturation under a tenth)."
  (when-let* ((rgb (romacs-working--rgb colour)))
    (let* ((hi (apply #'max rgb)) (lo (apply #'min rgb)) (span (- hi lo)))
      (unless (< span 0.1)
        (pcase-let ((`(,r ,g ,b) rgb))
          (mod (* 60 (cond ((= hi r) (/ (- g b) span))
                           ((= hi g) (+ 2 (/ (- b r) span)))
                           (t (+ 4 (/ (- r g) span)))))
               360.0))))))

(defun romacs-working--hue-gap (a b)
  "Degrees between hues A and B round the circle; 180 when either is a grey."
  (if (and a b) (let ((d (abs (- a b)))) (min d (- 360 d))) 180))

(defun romacs-working--colour (candidates &rest fits)
  "The first of CANDIDATES, colours of the theme, standing off the
background and error's hue, that the first of FITS (functions of a hue,
nil for a grey) holds for, else the next of FITS, else any; else the
theme's foreground.  Hue, not a slot's name, decides: a theme may name a
red its yellow."
  (let* ((error (romacs-working--hue (face-foreground 'error nil t)))
         (off (lambda (colour) (and (stringp colour)
                                    (romacs-working--far-p colour (list (face-background 'default nil t)))
                                    (>= (romacs-working--hue-gap (romacs-working--hue colour) error) 30)))))
    (or (cl-some (lambda (fit) (cl-find-if (lambda (colour) (and (funcall off colour) (funcall fit (romacs-working--hue colour))))
                                          candidates))
                 fits)
        (cl-find-if off candidates)
        (face-foreground 'default nil t))))

(defun romacs-working--palette (&rest slots)
  (and (fboundp 'romacs-theme-color) (mapcar #'romacs-theme-color slots)))

(defun romacs-working--running-colour ()
  "The theme's colour for running work: of its accent, blue, cyan and link
colours, a cool one first, else a grey, else any whose hue stands off its
error's, so a warm theme keeps its amber for waiting."
  (romacs-working--colour
   (append (romacs-working--palette 'accent 'blue 'cyan 'bright-blue 'bright-cyan)
           (list (face-foreground 'link nil t) (face-foreground 'minibuffer-prompt nil t)))
   (lambda (hue) (and hue (<= 160 hue 290)))
   #'null))

(defun romacs-working--derive ()
  "Make the running face the theme's colour for it, readable on its
background, as its default spec: a theme's or the user's own spec still
wins."
  (let ((colour (romacs-color-legible (romacs-working--running-colour))))
    (romacs-faces-derive 'romacs-working-running
                         (if colour (list :foreground colour) '(:inherit default)))))

(defun romacs-working-colour (face)
  "FACE's colour for a kind of work that runs; where the theme's error is
nearly that, the colour of all work that runs."
  (romacs-color-legible (romacs-working--colour (list (face-foreground face nil t) (romacs-working--running-colour)))))

(add-hook 'romacs-chrome-faces-functions #'romacs-working--derive)
(romacs-working--derive)

(defvar romacs-working--threads (make-hash-table :test #'equal)
  "Each thread shown, by id: a plist of :buffer, :start (a marker), :own
\(whether the thread made the marker), :cols, :work, :beats,
:kill (its cleanup hook) and :animated (whether the display draws its motion).")

(defun romacs-working--face (work)
  "The face of WORK."
  (intern (format "romacs-working-%s" work)))

(defun romacs-working--moving-p (work)
  (eq work 'running))

(defun romacs-working-still (cols work)
  "COLS characters of the thread for WORK at rest, in its face: idle a
line sagging in its middle, waiting a taut solid bar, failed cut in
two, running a line the display sets moving."
  (propertize (pcase work
                ('idle (if (< cols 3) (make-string cols ?⠤)
                         (concat "⠤" (make-string (- cols 2) ?⣀) "⠤")))
                ('waiting (make-string cols ?⠿))
                ('failed (if (< cols 3) (make-string cols ?⠤)
                           (let* ((gap (max 1 (/ cols 6))) (left (- (/ cols 2) gap)))
                             (concat (make-string left ?⠤) (make-string gap ?⠀)
                                     (make-string (- cols left gap) ?⠤)))))
                (_ (if (= cols 1) "⣶" (make-string cols ?⠤))))
              'face (romacs-working--face work)))

;;; The thread of rows at work
;;
;; A thread is COLS columns of 8 by 16 samples, wound from 0, at rest, to 1.
;; At work two strands go round one another, once in 4 columns and less in 2,
;; where a whole turn closes to a blot, and meet at its ends.  At rest it lies
;; a little slack, one line that is neither a rule nor a cursor.  It has all its
;; ink there too: quiet text is only just far enough from some themes' cards.

(defun romacs-working--lay (long)
  "How far round the strands of a thread LONG samples long go in one of them."
  (/ (* 2 float-pi (if (< long 32) 0.75 1)) long))

(defun romacs-working--strand (at angle wound long)
  "How far from its middle a strand of a thread LONG samples long is at AT.
It is at ANGLE there round the other, and the thread is WOUND so far."
  (let* ((open (min 1.0 (max 0.0 (/ (min at (- long at)) (* 0.3 long))))) (open (* open open (- 3 (* 2 open)))))
    (* open (- (* (min 4.0 (* 0.22 long)) wound (sin angle))
               ;; Up, then down: the other way round is a tick, for what is done.
               (* (min 2.0 (* 0.08 long)) (- 1 wound) (sin (/ (* 2 float-pi at) long)))))))

(defun romacs-working--strand-slice (at angle wound long half)
  "Where a strand (`romacs-working--strand') of HALF a breadth is at AT.
A function of a place across the thread and how much broader to take it: its
ink there, from 0 to 1."
  (let* ((by (/ (romacs-working--lay long) 2)) (middle (romacs-working--strand at angle wound long))
         (climbs (- (romacs-working--strand (+ at 0.5) (+ angle by) wound long)
                    (romacs-working--strand (- at 0.5) (- angle by) wound long)))
         ;; Across a strand that climbs is more than its breadth.
         (lean (sqrt (1+ (* climbs climbs)))))
    (lambda (across more) (max 0.0 (min 1.0 (- (+ half more 0.5) (/ (abs (- across middle)) lean)))))))

(defun romacs-working--slice (at step wound long)
  "The inks of the 16 samples across a thread LONG samples long at AT.
STEP of 20 turns its strands until each is where the other was."
  (let* ((angle (- (* (- at (/ long 2.0)) (romacs-working--lay long)) (/ (* step float-pi) 20))) (depth (cos angle))
         (angles (list angle (+ angle float-pi))) (angles (if (< depth 0) (nreverse angles) angles)) (depth (abs depth))
         (near (romacs-working--strand-slice at (car angles) wound long (+ 0.7 (* 0.2 (max (- 1 wound) (* depth wound))))))
         (far (romacs-working--strand-slice at (cadr angles) wound long (- 0.7 (* 0.2 depth))))
         (all (min 1.0 (/ (min at (- long at)) 2.5))) (behind (- 1 (* 0.25 depth))))
    (cl-loop for across from -7.5 to 7.5 collect
             ;; The one behind is thinner, and cut where the other passes.
             (let ((ink (funcall far across 0)))
               (* all (max (funcall near across 0)
                           (if (zerop ink) 0 (* behind ink (- 1 (funcall near across 0.9))))))))))

(defun romacs-working--picture (cols step wound)
  "The rows of a thread COLS columns long at STEP."
  (apply #'cl-mapcar #'string
         (cl-loop with long = (* 8 cols) for at below long collect
                  (mapcar (lambda (ink) (aref "0123456789abcdef" (round (* 15 ink))))
                          (romacs-working--slice (+ at 0.5) step wound long)))))

(defun romacs-working--frames (cols wound)
  "The frames of a thread COLS columns long: a loop of two seconds.
One on its way is seen for a moment, and has fewer."
  (if (zerop wound) `((1000 . ,(romacs-working--picture cols 0 wound)))
    (let* ((by (if (= wound 1) 1 2)) (hold (* 99 by))
           (first (cl-loop for step from 0 to 10 by by collect (romacs-working--picture cols step wound))))
      ;; From there on it is what it was, seen from the other end.
      (mapcar (lambda (rows) (cons hold rows))
              (append first (mapcar (lambda (rows) (reverse (mapcar #'reverse rows)))
                                    (reverse (butlast (cdr first)))))))))

(defconst romacs-working--wound [0.0 0.35 0.72 1.0]
  "How far a thread is wound, from rest to work.")

(defun romacs-working--film (cols wound)
  "The film of a thread COLS columns long at WOUND of `romacs-working--wound'.
It is drawn when first asked for: much that loads this shows none."
  (let ((film (intern (format "romacs-working-%d-%d" cols wound))))
    (unless (get film 'romacs-film)
      ;; Still, it shows the first: its strands cross in the middle.
      (define-film film :columns cols
        :frames (romacs-working--frames cols (aref romacs-working--wound wound)))
      (put film 'romacs-working-wound wound))
    film))

(defun romacs-working-mark (cols &optional face silent)
  "COLS characters, 2 or 4, that say work goes on here, in FACE.
A thread of two strands the display turns, or with SILENT one that lies
loose, for work nothing was heard of lately.  It is its text:
nothing is registered, and any number cost what one does."
  (propertize (if silent (make-string cols ?⠤) (romacs-working-still cols 'running))
              'face (or face 'romacs-working-running)
              'romacs-film (romacs-working--film cols (if silent 0 (1- (length romacs-working--wound))))))

(defun romacs-working-mark-silent-p (text)
  "Whether the mark TEXT starts with is a silent one's."
  (eq 0 (get (get-text-property 0 'romacs-film text) 'romacs-working-wound)))

(defvar romacs-working--turning nil
  "The marks on their way from one state to the other, a list each:
a marker at its end, its columns, what it is wound to and will be.
The end stays with a mark when the line above it is written anew.")
(defvar romacs-working--turner nil "The timer that takes them on.")

(defun romacs-working--turn (mark)
  "Take MARK of `romacs-working--turning' a step on.
Whether it has some to go: not where its text is no more what was put there."
  (pcase-let ((`(,end ,cols ,wound ,goal) mark))
    (when-let* ((buffer (marker-buffer end)) (start (- end cols)))
      (with-current-buffer buffer
        (save-restriction
          (widen)
          (when (and (>= start (point-min))
                     (eq (get-text-property start 'romacs-film) (romacs-working--film cols wound)))
            (setf (nth 2 mark) (+ wound (if (< wound goal) 1 -1)))
            (with-silent-modifications
              (put-text-property start end 'romacs-film (romacs-working--film cols (nth 2 mark))))
            (/= (nth 2 mark) goal)))))))

(defun romacs-working--turn-all ()
  "Take every mark a step on; the timer ends with the last.
One that cannot be is given up, and holds up no other."
  (setq romacs-working--turning
        (seq-filter (lambda (mark)
                      (condition-case err (romacs-working--turn mark)
                        (error (message "A working mark stopped turning: %s" (error-message-string err)) nil)))
                    romacs-working--turning))
  (unless romacs-working--turning
    (when romacs-working--turner (cancel-timer romacs-working--turner))
    (setq romacs-working--turner nil)))

(defun romacs-working-turn (start cols)
  "Show the mark of COLS columns at START of this buffer come to what it is.
A silent one unwinds and another is wound, in a few steps: all threads
turn in step, so one looser is the same thread."
  (when (romacs-animate-motion-p)
    (let* ((goal (get (get-text-property start 'romacs-film) 'romacs-working-wound))
           (from (- (1- (length romacs-working--wound)) goal)))
      (with-silent-modifications
        (put-text-property start (+ start cols) 'romacs-film (romacs-working--film cols from)))
      (push (list (copy-marker (+ start cols)) cols from goal) romacs-working--turning)
      (unless romacs-working--turner
        (setq romacs-working--turner (run-at-time 0.08 0.08 #'romacs-working--turn-all))))))

;;; Threads the display draws from a registration

(defun romacs-working--paint (thread)
  "Write THREAD's still frame over its cells, in place: every braille
character replaced where it stands, so no marker moves and the text
keeps its other properties.  A character that is no braille is not
the thread's, and is left."
  (let* ((buffer (plist-get thread :buffer))
         (start (marker-position (plist-get thread :start)))
         (still (romacs-working-still (plist-get thread :cols) (plist-get thread :work))))
    (when (and start (buffer-live-p buffer))
      (with-current-buffer buffer
        (with-silent-modifications
          (let ((inhibit-read-only t))
            (dotimes (i (min (length still) (- (save-excursion (goto-char start) (line-end-position)) start)))
              (let* ((at (+ start i)) (old (char-after at)) (new (aref still i)))
                (when (and old (<= #x2800 old #x28ff))
                  (unless (eq old new) (subst-char-in-region at (1+ at) old new t))
                  (put-text-property at (1+ at) 'face (get-text-property i 'face still)))))))))))

(defun romacs-working--element (id)
  "What the display draws of thread ID: its cells from its marker, which
the display reads as it freezes each frame, its state, colour and beats."
  (when-let* ((thread (gethash id romacs-working--threads))
              ((marker-position (plist-get thread :start))))
    (list :start (plist-get thread :start) :cols (plist-get thread :cols) :rows 1
          :kind (list 'working (plist-get thread :work) 0
                      (romacs-working--face (plist-get thread :work))
                      (plist-get thread :beats)))))

(defun romacs-working--animate (id thread)
  "Let the display draw THREAD's motion while its work moves, its motion
going on from one moving state to the other; at rest, nothing is
registered for it."
  (cond ((not (romacs-working--moving-p (plist-get thread :work)))
         (plist-put thread :animated nil)
         (romacs-animate-stop id))
        ((plist-get thread :animated) (romacs-animate-refresh id))
        (t (plist-put thread :animated t)
           (romacs-animate-start id (plist-get thread :buffer) romacs-working-fps
                                 (lambda (_dt) (romacs-working--paint thread))
                                 (lambda (_window) (romacs-working--element id))))))

(defun romacs-working-show (id buffer start cols &optional work)
  "Show thread ID over the COLS characters from START, a line's start in
BUFFER (a marker, followed as it moves), its work WORK (`idle' by
default).  A thread ID shown already moves there."
  (romacs-working-stop id)
  (let ((thread (list :buffer buffer
                      :start (if (markerp start) start (with-current-buffer buffer (copy-marker start)))
                      :own (not (markerp start)) :cols cols :work (or work 'idle)
                      :beats 0 :kill nil)))
    (puthash id thread romacs-working--threads)
    (with-current-buffer buffer
      (let ((kill (lambda () (when (eq (gethash id romacs-working--threads) thread) (romacs-working-stop id)))))
        (plist-put thread :kill kill)
        (add-hook 'kill-buffer-hook kill nil t)))
    (romacs-working--paint thread)
    (romacs-working--animate id thread))
  id)

(defun romacs-working-set (id work)
  "Thread ID's work goes as WORK now: `idle', `running', `waiting' or `failed'."
  (when-let* ((thread (gethash id romacs-working--threads))
              ((not (eq (plist-get thread :work) work))))
    (plist-put thread :work work)
    (romacs-working--paint thread)
    (romacs-working--animate id thread)))

(defun romacs-working-advance (id &optional n)
  "Thread ID's work made N pieces of progress (one by default): its bead
steps on as many cells."
  (when-let* ((thread (gethash id romacs-working--threads))
              ((eq (plist-get thread :work) 'running))
              ((> (or n 1) 0)))
    (plist-put thread :beats (+ (plist-get thread :beats) (or n 1)))
    (romacs-animate-refresh id)))

(defun romacs-working-stop (id)
  "Show thread ID no more."
  (when-let* ((thread (gethash id romacs-working--threads)))
    (when (plist-get thread :own) (set-marker (plist-get thread :start) nil))
    (when-let* ((kill (plist-get thread :kill)) ((buffer-live-p (plist-get thread :buffer))))
      (with-current-buffer (plist-get thread :buffer)
        (remove-hook 'kill-buffer-hook kill t)))
    (remhash id romacs-working--threads)
    (romacs-animate-stop id)))

(provide 'romacs-working)
;;; romacs-working.el ends here
