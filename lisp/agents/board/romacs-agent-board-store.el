;;; romacs-agent-board-store.el --- What the board reads, after it paints  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The local board lists the loaded sessions and, from the index of the
;; store (`romacs-agent-index-window'), the first of the view shown.  It
;; never waits for the index: it paints the sessions as the store was last
;; read, or the loaded alone in an editor that just started, says so, and
;; draws again once it is read.  The harness transcripts of the Settled view
;; are listed after a paint too.

;;; Code:
(require 'cl-lib)
(require 'romacs-agent-fold)
(require 'romacs-agent-index)
(require 'romacs-agent-summary)
(require 'romacs-agent-history-read)
(require 'romacs-agent-source)

(declare-function romacs--release-claim "crates/romacs-vm/src/prims/turn_claims.rs" (buffer))

(defvar romacs-agent-board-source romacs-agent-log-local
  "Whose sessions the board shows and opens: this editor's or a remote's.")

(defvar-local romacs-agent-board--settled nil "Non-nil: the Settled view shows.")

(defvar-local romacs-agent-board--know-timer nil
  "The pending `romacs-agent-board--know' of the board.")

(defvar-local romacs-agent-board--unread nil
  "What the store holds past the board drawn (`romacs-agent-index-window'):
`reading' while it is read, `comparing' while it is looked at for changes.")

(defvar-local romacs-agent-board--history-stale t
  "Non-nil when the transcripts are to be listed after the next paint.")

(defvar-local romacs-agent-board--history-listed nil
  "Non-nil once the transcripts were listed for this board.")

(defun romacs-agent-board--now-p ()
  "Whether the board paints what is held rather than wait for the store."
  (not noninteractive))

(defun romacs-agent-board--history-p ()
  "Whether the view shown lists this machine's transcripts."
  (and romacs-agent-board--settled (romacs-agent-log-local-source-p romacs-agent-board-source)))

(defun romacs-agent-board--history-wanted-p ()
  "Whether the view shown has transcripts to be listed."
  (and romacs-agent-board--history-stale (romacs-agent-board--history-p)))

(defun romacs-agent-board--reading-p ()
  "Whether what the board shows is still being read."
  (or (eq romacs-agent-board--unread 'reading)
      (and (not romacs-agent-board--history-listed) (romacs-agent-board--history-p))))

(defun romacs-agent-board--list-history ()
  "List the transcripts the current board wants; non-nil when that changed
what it shows.  Once for whatever asks meanwhile; quit, it is asked again."
  (when (romacs-agent-board--history-wanted-p)
    (let ((board (current-buffer)) (before romacs-agent-history--listing) (done nil))
      (setq romacs-agent-board--history-stale nil)
      (unwind-protect (progn (romacs-agent-history-list) (setq done t))
        (when (buffer-live-p board)
          (with-current-buffer board
            (if done (setq done (not (and romacs-agent-board--history-listed (equal before romacs-agent-history--listing)))
                           romacs-agent-board--history-listed t)
              (setq romacs-agent-board--history-stale t)))))
      done)))

(defun romacs-agent-board--compare ()
  "Look at the store for changes the system cannot tell of, off this thread
where the board paints first (`romacs-agent-index-compare')."
  (when (romacs-agent-log-local-source-p romacs-agent-board-source)
    (romacs-agent-index-compare)
    (unless (romacs-agent-board--now-p) (romacs-agent-index-compare t))))

(defun romacs-agent-board--know-soon (redraw)
  "Know what others recorded once the current board has painted, then call
REDRAW in it when that, or what was read meanwhile, changed it."
  (unless (or (timerp romacs-agent-board--know-timer) (not (romacs-agent-board--now-p)))
    (setq romacs-agent-board--know-timer
          (run-with-idle-timer 0 nil #'romacs-agent-board--know (current-buffer) redraw))))

(defun romacs-agent-board--know (buffer redraw)
  "Wait for the store, load the sessions recorded since the last look, and
list the transcripts the board BUFFER wants, calling REDRAW there after
each that showed more: what was read waits for no session to load.  The
board drawn is no longer this turn's, which holds up no key as it waits."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer (setq romacs-agent-board--know-timer nil))
    (cl-flet ((draw-if (changed)
                (when (romacs-agent-board--buffer-p buffer)
                  (with-current-buffer buffer (when (funcall changed) (funcall redraw)))
                  (romacs--release-claim buffer))))
      (ignore-error romacs-agent-store-unread (romacs-agent-index-compare t))
      (draw-if (lambda () romacs-agent-board--unread))
      (let ((loaded (hash-table-count romacs-agent--sessions)))
        (romacs-agent-know-sessions)
        (draw-if (lambda () (/= loaded (hash-table-count romacs-agent--sessions)))))
      (draw-if #'romacs-agent-board--list-history))))

(defun romacs-agent-board--buffer-p (buffer)
  "Whether BUFFER, whose look this is, is live and a board still after a
wait: another mode would have forgotten its timer."
  (and (buffer-live-p buffer) (local-variable-p 'romacs-agent-board--know-timer buffer)))

(defun romacs-agent-board--know-stop ()
  "Cancel the board's pending timer: its buffer goes or changes mode."
  (when (timerp romacs-agent-board--know-timer) (cancel-timer romacs-agent-board--know-timer))
  (setq romacs-agent-board--know-timer nil romacs-agent-board--unread nil))

(provide 'romacs-agent-board-store)
;;; romacs-agent-board-store.el ends here
