;;; romacs-working.el --- A thread that says how work goes  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A row at work, in a list or a chat, is marked by a text of its own:
;;
;;   (insert (romacs-working-mark COLS))   ; a thread in an eight, 2 or 4 columns
;;
;; It is a film (romacs-film.el), so any number of rows cost what one does
;; and none is registered.  Work that told of itself and then fell silent
;; takes the same mark with SILENT, one loose strand with a slow wave along
;; it.  `romacs-working-turn' shows a mark just written unwind or wind to what
;; it is, and `romacs-working-heard' that something was heard of its work.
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
(defface romacs-working-news '((t :inherit romacs-working-running))
  "The running mark for the moment something was heard of its work.
Its colour is the running one's, further from the background.")
(defface romacs-working-waiting '((t :inherit romacs-ui-warning))
  "Work that waits on its user: the working thread, and every view's
mark of it, in the colour that tints the card it is on.")
(defface romacs-working-failed '((t :inherit romacs-ui-error)) "The working thread, failed.")

(defconst romacs-working-fps 30 "Frames a second of a moving thread.")

(declare-function romacs-theme-color "romacs-theme" (slot &optional theme))
(declare-function color-name-to-rgb "color" (color &optional frame))
(declare-function color-rgb-to-hex "color" (red green blue &optional digits-per-component))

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

(defun romacs-working--news-colour ()
  "The running face's colour, its lightness 0.1 further from the background's.
Its hue stays, so that it is the same mark on a dark theme and a light one."
  (when-let* ((rgb (romacs-working--rgb (face-foreground 'romacs-working-running nil t)))
              (back (romacs-working--rgb (face-background 'default nil t))))
    (pcase-let* ((`(,hue ,saturation ,light) (apply #'color-rgb-to-hsl rgb))
                 (step (if (> light (nth 2 (apply #'color-rgb-to-hsl back))) 0.1 -0.1)))
      (apply #'color-rgb-to-hex (append (color-hsl-to-rgb hue saturation (max 0.0 (min 1.0 (+ light step)))) '(2))))))

(defun romacs-working--derive ()
  "Make the running face the theme's colour for it, readable on its
background, as its default spec: a theme's or the user's own spec still
wins."
  (let ((colour (romacs-color-legible (romacs-working--running-colour))))
    (romacs-faces-derive 'romacs-working-running
                         (if colour (list :foreground colour) '(:inherit default)))
    (romacs-faces-derive 'romacs-working-news
                         (if-let* ((news (romacs-working--news-colour))) (list :foreground news) '(:inherit romacs-working-running)))))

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
;; At work it lies in an eight, whole and still, and a light goes round it:
;; the strand the light is on passes in front of the other.  Quiet it lies
;; loose, softer, with a slow wave along it.  In between, on its way from one
;; to the other, it is as far along as it is wound.

(defconst romacs-working--breadth 0.17 "How broad a strand is: about as broad as a letter's stem.")
(defconst romacs-working--end 0.12 "How far from the ends of its columns a thread stops.")
(defconst romacs-working--dim 0.45 "How much of its colour a thread at work takes where its light is not.")
(defconst romacs-working--quiet 0.7
  "How much of its colour a quiet thread takes.
Less of it is lost on the cards of some light themes.")

(defun romacs-working--light (behind)
  "How bright a thread is BEHIND its light, in rounds: 1 at it.
Before it the light comes up fast, and behind it falls all the way round."
  (let ((light (max (- 1 behind) (- (* 11 behind) 10)))) (* light light (- 3 (* 2 light)))))

(defun romacs-working--point (cols wound at round sway)
  "The point AT, in rounds, of a thread COLS columns long and WOUND, 0 to 1.
Its light is at ROUND, and the wave of a loose one at SWAY."
  (let* ((half (/ cols 2.0)) (angle (* 2 float-pi at)) (near (/ 1 (+ 1 (* 0.7 (expt (sin angle) 2)))))
         (x (- half (* (- half romacs-working--end) near (cos angle))))
         (level (min 1.0 (/ (min x (- cols x)) (* 0.3 cols)))) (level (* level level (- 3 (* 2 level))))
         (light (romacs-working--light (mod (- round at) 1.0))))
    (list x (- (+ (* wound (+ 0.42 (* 0.07 cols)) near (sin (* 2 angle)))
                  ;; Up, then down: the other way round is a tick, for what is done.
                  (* (- 1 wound) level 0.18 (sin (- (/ (* 2 float-pi x) cols) sway)))))
          (* romacs-working--breadth (+ 1 (* wound 0.24 (- light 0.5))))
          (+ (* wound (+ romacs-working--dim (* (- 1 romacs-working--dim) light))) (* (- 1 wound) romacs-working--quiet)))))

(defun romacs-working--picture (cols wound time)
  "The strokes of a thread COLS columns long and WOUND, at TIME in seconds.
Its light goes round in two and its wave along it in four."
  (let* ((half (* 8 cols))
         (strand (lambda (from) (cl-loop for i to half collect
                                         (romacs-working--point cols wound (+ from (/ i 2.0 half)) (/ time 2.0) (/ (* float-pi time) 2)))))
         (one (funcall strand 0)) (other (funcall strand 0.5)))
    (if (zerop wound) (list (cons 0 one))
      ;; The brighter where they cross is in front, the more so the clearer.
      (let ((brighter (- (nth 3 (nth (/ half 2) one)) (nth 3 (nth (/ half 2) other)))))
        (when (< brighter 0) (cl-rotatef one other))
        (list (cons 0 other) (cons (* 0.12 wound (min 1 (/ (abs brighter) 0.3))) one))))))

(defconst romacs-working--stages [0.0 0.15 0.4 0.75 1.0]
  "How far a thread is wound in what it goes through, from quiet to at work.
The last step is one to be seen: it is there with the word that says so.")
(defconst romacs-working--at-work 4 "The stage of a thread at work.")

(defun romacs-working--frames (cols wound)
  "The frames of a thread COLS columns long and WOUND.
A loop takes as long as its light or wave needs, so that threads at any
stage are in step.  Holds are two ticks of a display's thirty in a second,
six for the slow wave, or three on the way."
  (pcase-let ((`(,hold ,count ,seconds) (cond ((zerop wound) '(195 20 4.0)) ((= wound 1) '(66 30 2.0)) (t '(98 40 4.0)))))
    (cl-loop for i below count
             collect (cons hold (romacs-working--picture cols wound (/ (* i seconds) count))))))

(defun romacs-working--film (cols stage)
  "The film of a thread COLS columns long at STAGE.
That is a number of `romacs-working--stages'.  It is drawn when first
asked for: much that loads this shows none."
  (let ((film (intern (format "romacs-working-%d-%d" cols stage))))
    (unless (get film 'romacs-film)
      (define-film film :columns cols :frames (romacs-working--frames cols (aref romacs-working--stages stage)))
      (put film 'romacs-working-stage stage))
    film))

(defun romacs-working-mark (cols &optional face silent)
  "COLS characters, 2 or 4, that say work goes on here, in FACE.
A thread in an eight with a light going round it, or with SILENT one that
lies loose, for work that told of itself and has not lately.  It is its text:
nothing is registered, and any number cost what one does."
  (propertize (if silent (make-string cols ?⠤) (romacs-working-still cols 'running))
              'face (or face 'romacs-working-running)
              'romacs-film (romacs-working--film cols (if silent 0 romacs-working--at-work))))

(defun romacs-working--stage-at (pos)
  "The stage of the thread at POS of this buffer, or nil."
  (when-let* ((film (get-text-property pos 'romacs-film))) (get film 'romacs-working-stage)))

(defun romacs-working-mark-silent-p (text)
  "Whether the mark TEXT starts with is a silent one's."
  (eq 0 (get (get-text-property 0 'romacs-film text) 'romacs-working-stage)))

(defvar romacs-working--turning nil
  "The marks on their way, a list each: a marker at its end, its columns,
its stage, and the stages it has yet to go through.
The end stays with a mark when the line above it is written anew.")
(defvar romacs-working--turner nil "The timer that takes them on.")

(defun romacs-working--turn (mark)
  "Take MARK of `romacs-working--turning' a step on.
Whether it has some to go: not where its text is no more what was put there."
  (pcase-let ((`(,end ,cols ,stage ,next . ,rest) mark))
    (when-let* ((buffer (marker-buffer end)) (start (- end cols)))
      (with-current-buffer buffer
        (save-restriction
          (widen)
          (when (and (>= start (point-min)) (eql (romacs-working--stage-at start) stage))
            (setf (cddr mark) (cons next rest))
            (with-silent-modifications
              (put-text-property start end 'romacs-film (romacs-working--film cols next)))
            rest))))))

(defun romacs-working--turn-all ()
  "Take every mark a step on; the timer ends with the last.
One that cannot be is given up, and holds up no other."
  (setq romacs-working--turning
        (seq-filter (lambda (mark)
                      (or (condition-case err (romacs-working--turn mark)
                            (error (message "A working mark stopped turning: %s" (error-message-string err)) nil))
                          (ignore (set-marker (car mark) nil))))
                    romacs-working--turning))
  (unless romacs-working--turning
    (when romacs-working--turner (cancel-timer romacs-working--turner))
    (setq romacs-working--turner nil)))

(defun romacs-working--go (start cols stages)
  "Take the mark of COLS columns at START of this buffer through STAGES.
All threads turn in step, so one at another stage is the same thread."
  (with-silent-modifications
    (put-text-property start (+ start cols) 'romacs-film (romacs-working--film cols (car stages))))
  (push (cons (copy-marker (+ start cols)) (cons cols stages)) romacs-working--turning)
  (unless romacs-working--turner
    (setq romacs-working--turner (run-at-time 0.07 0.07 #'romacs-working--turn-all))))

(defun romacs-working-turn (start cols)
  "Show the mark of COLS columns at START of this buffer come to what it is.
A silent one unwinds and another is wound, in a few steps.  The first is
taken now, with what is written beside the mark.  One that nobody sees is
what it is at once."
  (when (and (romacs-animate-motion-p) (romacs-animate-seen-p start))
    (romacs-working--go start cols
                        (if (eql (romacs-working--stage-at start) 0) (number-sequence (1- romacs-working--at-work) 0 -1)
                          (number-sequence 1 romacs-working--at-work)))))

(defconst romacs-working--news-time 0.1
  "How long, in seconds, a mark is in the face of news.
The display takes as long to ease it there, and then eases it back.")
(defvar romacs-working--heard nil
  "The marks shown in the face of news, the last heard first.
Each is its start, its end, its own face and when it takes that again.
Text put before a mark goes before its start, and none is left between the
two when it is written anew, in its own face.")

(defun romacs-working--unhear ()
  "Give the marks heard long enough ago their own faces back.
While others are left the timer runs again, when the next is due."
  (let ((now (float-time)) (left nil))
    (pcase-dolist ((and mark `(,start ,end ,face ,due)) (prog1 romacs-working--heard (setq romacs-working--heard nil)))
      (if (> due now) (push mark left)
        (when-let* ((buffer (marker-buffer end)) ((< start end)))
          (with-current-buffer buffer
            (save-restriction
              (widen)
              (with-silent-modifications (put-text-property start end 'face face)))))
        (set-marker start nil)
        (set-marker end nil)))
    (when left
      (run-at-time (- (nth 3 (car left)) now) nil #'romacs-working--unhear)
      (setq romacs-working--heard (nreverse left)))))

(defun romacs-working-heard (start cols)
  "Show that something was heard of the work the mark at START tells of.
The mark, of COLS columns, is brighter for a moment; the display eases it
there and back.  Return non-nil if so: one that is quiet, on its way or
that nobody sees is left as it is."
  (let ((face (get-text-property start 'face)) (due (+ (float-time) romacs-working--news-time)))
    (when (and (romacs-animate-motion-p) (eql (romacs-working--stage-at start) romacs-working--at-work)
               (not (eq face 'romacs-working-news)) (romacs-animate-seen-p start))
      (with-silent-modifications (put-text-property start (+ start cols) 'face 'romacs-working-news))
      (unless romacs-working--heard (run-at-time romacs-working--news-time nil #'romacs-working--unhear))
      (push (list (copy-marker start t) (copy-marker (+ start cols)) face due) romacs-working--heard))))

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
