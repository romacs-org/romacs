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
;; Each character one column wide shows a column of the film, the first
;; from where the mark or its line starts, and round again when the mark is
;; wider than the film.  Marks of one film that touch are one mark.  The
;; face gives the colour.  The text is what is copied, saved, searched and
;; read, and what shows wherever films do not.
;;
;; Films are not drawn yet: a mark shows its text until the renderer plays
;; them, so nothing loads this file by itself.
;;
;; Marks need no registering or stopping: a mark is its text.  Any number of
;; them cost what one does, and those not on screen nothing.

;;; Code:

(require 'cl-lib)

(cl-defun define-film (name &key columns frames (still 0))
  "Define the symbol NAME as a film COLUMNS text columns wide.
FRAMES is a list of drawings in the order they are shown, over and over.
Each is (MS ROW...): the milliseconds it is held, from 30, and strings
that draw it from the top.  A character in a row is how much of the text's
colour is there, a hexadecimal digit, or a space for none.  Every row is
as long as the others and spans all the columns.
STILL is the number of the frame shown where nothing moves, from 0.

A film has at most 16 columns, 64 frames and 65536 characters in all, and
a column at most 32 by 64.  Signal an error for one that is dearer or
misdrawn, and leave NAME as it was.  Return NAME."
  (put name 'romacs-film (romacs--film-compile columns frames still))
  ;; Text already on screen may be marked with it.
  (force-window-update)
  name)

;; A mark is where its maker put it: neither what is typed after it nor a
;; copy of its text is one.
(add-to-list 'text-property-default-nonsticky '(romacs-film . t))
(add-to-list 'yank-excluded-properties 'romacs-film)

(provide 'romacs-film)
;;; romacs-film.el ends here
