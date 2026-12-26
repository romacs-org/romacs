;;; romacs-film.el --- Small looping pictures in text  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A film is a small looping picture a few text columns wide.  Define one
;; with `define-film', and mark the text it is to be drawn over with the
;; text property `romacs-film':
;;
;;   (insert (propertize "⠤⠤⠤⠤⠤⠤" 'romacs-film 'my-wave 'face 'success))
;;
;; It is drawn in strokes, as sharp in text of any size, or in rows of
;; samples:
;;
;;   (define-film 'my-dash :columns 1
;;     :frames '((500 (0 (0.2 0 0.15 1) (0.8 0 0.15 1)))
;;               (500 (0 (0.5 -0.3 0.15 1) (0.5 0.3 0.15 1)))))
;;
;; Each character one column wide shows a column of the film, the first
;; from where the mark or its line starts, and round again when the mark is
;; wider than the film.  Marks of one film that touch are one mark.  The
;; face gives the colour.  The text is what is copied, saved, searched and
;; read, and what shows wherever films do not.
;;
;; Marks need no registering or stopping: a mark is its text.  Any number of
;; them cost what one does, and those not on screen nothing.  A window
;; without the focus, or a session with `romacs-motion-reduced' set, shows
;; each film's still.
;;
;; `romacs-motion-report' says which films the frame shows, and what moves in a
;; second, films or not.

;;; Code:

(require 'cl-lib)
(require 'romacs-animate)
(require 'romacs-key-hint)

;;;###autoload
(cl-defun define-film (name &key columns frames (still 0))
  "Define the symbol NAME as a film COLUMNS text columns wide.
FRAMES is a list of drawings in the order they are shown, over and over.
STILL is the number of the frame shown where nothing moves, from 0.
A drawing is (MS STROKE...), or (MS ROW...), as all of a film's are: the
milliseconds it is held, from 30, and what draws it.

A STROKE is (CLEAR POINT...): a line, round at its ends, that curves through
its points.  A POINT is (X Y BREADTH INK): columns from the left end and, in
the same measure, down from the middle of the line; how broad the stroke is
there, in columns; and how much of the text's colour it takes, 0 to 1.  A
stroke passes in front of those before it, which it clears CLEAR columns to
the sides of its middle, or with 0 lies on them.

A ROW is a string, the first at the top.  A character in it is how much of
the text's colour is there, a hexadecimal digit, or a space for none.  Every
row is as long as the others and spans all the columns.

A film has at most 16 columns, 64 frames, and 4096 points or 65536
characters in all, and a column at most 32 by 64 of these.  Signal an error
for one that is dearer or misdrawn, and leave NAME as it was.  Return NAME."
  (put name 'romacs-film (romacs--film-compile columns frames still))
  ;; Text already on screen may be marked with it.
  (force-window-update)
  name)

;;;; What moves

(defun romacs-motion--marks (window)
  "The marks in the text WINDOW shows: (FILM . COLUMNS) for each stretch."
  (with-current-buffer (window-buffer window)
    (let ((end (min (point-max) (window-end window t)))
          ;; Narrowed since it was last drawn, a window can start before the text.
          (pos (max (point-min) (window-start window))) marks)
      (while (< pos end)
        (let* ((hidden (invisible-p (get-char-property pos 'invisible window)))
               (film (and (not hidden) (get-text-property pos 'romacs-film)))
               (next (next-single-char-property-change pos 'invisible nil end)))
          ;; That sees no overlay of this window alone.
          (unless (invisible-p pos) (setq next (min next (next-overlay-change pos))))
          (unless hidden (setq next (next-single-property-change pos 'romacs-film nil next)))
          (when film
            (setq next (min next (max (1+ pos) (save-excursion (goto-char pos) (pos-eol))))))
          ;; A line cut at the window's edge goes on unseen.
          (when (and film (/= (char-after pos) ?\n) (pos-visible-in-window-p pos window t))
            (push (cons film (string-width (buffer-substring-no-properties pos next))) marks))
          (setq pos next)))
      (nreverse marks))))

(defun romacs-motion--films ()
  "The films the selected frame shows, as `romacs-motion-facts' gives them."
  (let ((moves (and (romacs-animate-motion-p) (romacs-animate--focused-p))) shown)
    (dolist (window (window-list))
      (pcase-dolist (`(,film . ,columns) (romacs-motion--marks window))
        (cl-incf (alist-get (cons (window-buffer window) film) shown 0 nil #'equal) columns)))
    (cl-loop for ((buffer . film) . columns) in (nreverse shown)
             ;; A film of one frame, or a name that is none, never moves.
             collect (list :buffer buffer :film film :columns columns
                           :plays (and moves (symbolp film) (nthcdr 5 (get film 'romacs-film)) t)))))

(defun romacs-motion--since (before now)
  "The movers with more frames in NOW than in BEFORE, each with how many more."
  (cl-loop for (mover . frames) in now
           for more = (- frames (alist-get mover before 0))
           when (> more 0) collect (cons mover more)))

(defun romacs-motion--counts (&optional since)
  "The part of `romacs-motion-facts' that is counted, SINCE as there."
  (let ((frames (romacs--moved-frames)))
    (nconc (list :frames frames :time (float-time))
           (and since (list :moved (romacs-motion--since (plist-get since :frames) frames))))))

;;;###autoload
(defun romacs-motion-facts (&optional since)
  "What moves on the screen, as a plist.
`:films' has a plist for each film in the visible text of each buffer in the
selected frame: its `:buffer', the `:film', the `:columns' that show it, and
whether it `:plays' or rests on its still.
`:frames' is ((MOVER . FRAMES)...): the frames drawn since the session began, in
all windows, in which each of these moved: `text' animations, `films', `faces'
easing into another, the `glow' a selection left, `layers' that open or close,
the `busy' mark and `documents' that scroll.  `:time' is when that was, as
`float-time'.
With SINCE, what an earlier call returned, `:moved' is the same for the frames
drawn since that call, without those that did not move.  Two calls a second
apart tell what moves now.  Nothing here waits."
  (nconc (list :films (romacs-motion--films)) (romacs-motion--counts since)))

(defvar-local romacs-motion-report--timer nil
  "The timer this report's count waits on.")

(defun romacs-motion-report--in (seconds function)
  "Call FUNCTION in this buffer in SECONDS, instead of what it waited for."
  (when romacs-motion-report--timer (cancel-timer romacs-motion-report--timer))
  (setq romacs-motion-report--timer
        (run-at-time seconds nil (lambda (buffer)
                                   (when (buffer-live-p buffer) (with-current-buffer buffer (funcall function))))
                     (current-buffer))))

(defun romacs-motion-report--begin ()
  "Count in this buffer what moves in the second that begins."
  (let ((before (romacs-motion--counts)))
    (romacs-motion-report--in 1 (lambda () (romacs-motion-report--count before)))))

(defun romacs-motion-report--count (before)
  "Say in this buffer what moved since BEFORE, counts of a while ago."
  (let* ((now (romacs-motion--counts before))
         (seconds (- (plist-get now :time) (plist-get before :time)))
         (inhibit-read-only t))
    (save-excursion
      (goto-char (point-max))
      (delete-region (pos-bol) (point))
      (pcase-dolist (`(,mover . ,frames) (plist-get now :moved))
        (insert (format "  %-9s %d frame%s\n" mover frames (if (= frames 1) "" "s"))))
      (insert (if (plist-get now :moved) (format "  Counted for %.1f seconds." seconds)
                (format "  Nothing moved in %.1f seconds." seconds))))))

(defun romacs-motion-report--write (facts)
  "Write the films of FACTS in this buffer, and then count what moves."
  (let ((inhibit-read-only t))
    (erase-buffer)
    (insert (propertize "Films in this frame's visible text" 'face 'bold) "\n")
    (dolist (film (plist-get facts :films))
      (insert (format "  %-24s %-28s %3d columns  %s\n" (plist-get film :buffer) (plist-get film :film)
                      (plist-get film :columns) (if (plist-get film :plays) "plays" "rests"))))
    (unless (plist-get facts :films) (insert "  None.\n"))
    (insert "\n" (propertize "What moved in a second, all windows" 'face 'bold) "\n  Counting."))
  (goto-char (point-min))
  ;; Not at once: the popup the command was read in is still closing.
  (romacs-motion-report--in 0.5 #'romacs-motion-report--begin))

(define-derived-mode romacs-motion-report-mode special-mode "Motion"
  "What moves on the screen, as `romacs-motion-report' found it."
  (setq-local revert-buffer-function (lambda (&rest _) (romacs-motion-report--write (romacs-motion-facts)))
              header-line-format '(:eval (romacs-key-hints '((revert-buffer . "Refresh") (quit-window . "Quit"))))
              ;; M-x would open a popup with a shorter name, which is counted.
              suggest-key-bindings nil
              truncate-lines t))

;;;###autoload
(defun romacs-motion-report ()
  "Say which films the selected frame shows and what moves in a second.
The films are there at once.  The frames each thing moved in follow, counted in
all windows for a second that begins once this command's popup has closed.
`romacs-motion-facts' gives the same to Lisp."
  (interactive)
  ;; Before the report covers what they are about.
  (let ((facts (romacs-motion-facts)))
    (pop-to-buffer (get-buffer-create "*Romacs Motion*"))
    (unless (derived-mode-p 'romacs-motion-report-mode) (romacs-motion-report-mode))
    (romacs-motion-report--write facts)))

(provide 'romacs-film)
;;; romacs-film.el ends here
