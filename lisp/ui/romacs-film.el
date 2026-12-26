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

;;; Code:

(require 'cl-lib)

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

(provide 'romacs-film)
;;; romacs-film.el ends here
