;;; romacs-agent-log-fit.el --- What a chat draws to its windows' width  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Prose wraps where a window ends.  A table, a tool's row and a thought are
;; drawn for the columns there are: those the narrowest window that shows the
;; chat gives its text, a page's (`romacs-agent-log-width') in one as wide as
;; its frame.  Each such piece holds in `romacs-agent-log-fit' the function
;; that fits it; `romacs-fit.el' drives visible-first and idle refitting.

;;; Code:

(require 'romacs-agent-log-core)
(require 'romacs-fit)

(defconst romacs-agent-log-fit-widest 240
  "The most columns of a line a chat keeps to cut to its windows' width: no
window is taken as wider, and RET shows all of it.")

(defvar romacs-agent-log-fit-rows-function #'ignore
  "Called in a chat fitted to a new width, to fit what waits under its
transcript: romacs-agent-log-queue.el.")

(defun romacs-agent-log-fit--set-page (option columns)
  "Set OPTION, the width of a chat's page, to COLUMNS, in the chats there are
too: a shown one is fitted now, another when a window shows it."
  (set-default-toplevel-value option columns)
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when romacs-agent-log--end
        (romacs-set-page-default columns)
        (when (get-buffer-window buffer 'visible) (romacs-agent-log-fit))))))

(defcustom romacs-agent-log-width 100
  "The columns of a chat's page: its prose, tables, cards and composer
take no more, and what a chat cuts, a tool's row or a thought, is cut to
them.  A narrower window leaves fewer, and one beside another takes what
it has (`romacs-measure')."
  :type 'natnum :group 'romacs-agent :set #'romacs-agent-log-fit--set-page)

(defun romacs-agent-log-fit--window-width ()
  "The columns the narrowest window gives the text, beside its line numbers,
or the last layout width when hidden, the page's for a chat no window
showed yet."
  (if-let* ((windows (get-buffer-window-list nil nil t)))
      (apply #'min (mapcar #'window-max-chars-per-line windows))
    (or (romacs-fit-pieces-target) romacs-measure romacs-agent-log-width)))

(defun romacs-agent-log-fit-to (width)
  "Take the current chat, which no window shows, as fitted to WIDTH columns."
  (romacs-fit-pieces-to width))

(defun romacs-agent-log-fit-width ()
  "The columns a piece may take: the narrowest window showing the chat."
  (max 20 (romacs-agent-log-fit--window-width)))

(defun romacs-agent-log-fit-known-width ()
  "The columns the chat was last fitted to, read off its windows only when
it never was: what streams asks often."
  (or (romacs-fit-pieces-target) (romacs-agent-log-fit-width)))

(defun romacs-agent-log-fit--range (span width)
  "Fit every piece in SPAN to WIDTH, following its moving end."
  (when romacs-agent-log--end
    (romacs-fit-pieces-range (car span) (min (cdr span) romacs-agent-log--end)
                             width 'romacs-agent-log-fit)))

(defun romacs-agent-log-fit (&rest _)
  "At a new width fit the shown spans, then schedule a pass at idle."
  (romacs-fit-pieces))

(defun romacs-agent-log-fit-setup ()
  "Give the current chat its page, and keep it fitted to its windows' columns."
  (romacs-set-page-default romacs-agent-log-width)
  (romacs-fit-watch-pieces 'romacs-agent-log-fit
                           :width #'romacs-agent-log-fit-width
                           :end (lambda () romacs-agent-log--end)
                           :after (lambda () (funcall romacs-agent-log-fit-rows-function))))

(defun romacs-agent-log-fit-again ()
  "Fit all of the current chat anew, whatever its width was."
  (romacs-fit-pieces-again))

(provide 'romacs-agent-log-fit)
;;; romacs-agent-log-fit.el ends here
