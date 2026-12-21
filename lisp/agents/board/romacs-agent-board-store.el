;;; romacs-agent-board-store.el --- The board's last store read  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The local board paints from the loaded sessions and its last read of
;; the store's unloaded rows, then reads the store once it has painted:
;; opening it, or a loaded session's event, waits on no disk.  A read
;; that waits lets other work run; one outdated meanwhile is dropped.

;;; Code:
(require 'cl-lib)
(require 'romacs-agent-index)
(require 'romacs-agent-summary)

(defvar-local romacs-agent-board--unloaded nil
  "The last store read of unloaded rows as (SOURCE LIMIT MORE . ROWS).
LIMIT is how many roots it asked for, 0 when none was read yet.")

(defvar-local romacs-agent-board--store-epoch 0
  "Bumped as each store read is kept: a read that began earlier is dropped.")

(defvar-local romacs-agent-board--store-timer nil
  "The pending read of the store after the board paints, `reading' while
it runs.")

(defvar-local romacs-agent-board--store-stale nil
  "Non-nil when the store may have changed since the last read: the board
reads it after its next paint while shown.")

(defvar romacs-agent-board--after-paint 'interactive
  "Whether the local board paints from its last store read and reads the
store after it paints.  `interactive' means unless `noninteractive';
nil reads the store before every paint whose listing changed.")

(defun romacs-agent-board--after-paint-p ()
  "Whether the board reads the store after it paints."
  (if (eq romacs-agent-board--after-paint 'interactive)
      (not noninteractive)
    romacs-agent-board--after-paint))

(defun romacs-agent-board--store-rows (source target)
  "SOURCE's newest TARGET unloaded roots read from the store now, as
\(SOURCE TARGET MORE . ROWS), through `romacs-agent-summary'."
  (let ((romacs-agent-summary--window-more 0)
        (romacs-agent-summary--unloaded-rows nil))
    (romacs-agent-summary nil source target)
    (cl-list* source target romacs-agent-summary--window-more romacs-agent-summary--unloaded-rows)))

(defun romacs-agent-board--read-window (source target)
  "Read SOURCE's newest TARGET unloaded roots from the store and keep them."
  (romacs-agent-board--keep-unloaded (romacs-agent-board--store-rows source target)))

(defun romacs-agent-board--keep-unloaded (unloaded)
  "Keep UNLOADED as the last store read, outdating any read under way."
  (cl-incf romacs-agent-board--store-epoch)
  (setq romacs-agent-board--store-stale nil
        romacs-agent-board--unloaded unloaded))

(defun romacs-agent-board--store-wanted (&optional outdated)
  "Read the store after the board's next paint while shown.  OUTDATED: a
read under way may have missed the change, and is read again."
  (when outdated (cl-incf romacs-agent-board--store-epoch))
  (setq romacs-agent-board--store-stale t))

(defun romacs-agent-board--store-stop ()
  "Cancel the board's pending store read: its buffer goes or changes mode."
  (when (timerp romacs-agent-board--store-timer) (cancel-timer romacs-agent-board--store-timer))
  (setq romacs-agent-board--store-timer nil))

(defun romacs-agent-board--window-rows (source target)
  "SOURCE's newest TARGET unloaded roots as (SOURCE LIMIT MORE . ROWS).
After paint, the last store read while it covers TARGET, or none yet;
a larger window is read now, as the user scrolled for it."
  (let ((kept romacs-agent-board--unloaded))
    (cond ((not (romacs-agent-board--after-paint-p)) (romacs-agent-board--read-window source target))
          ((not (and kept (eq (car kept) source))) (list source 0 0))
          ((or (<= target (nth 1 kept)) (and (> (nth 1 kept) 0) (zerop (nth 2 kept)))) kept)
          (t (romacs-agent-board--read-window source target)))))

(defun romacs-agent-board--store-read (read)
  "Keep READ (`romacs-agent-board--store-rows'); non-nil when it changed."
  (let ((old romacs-agent-board--unloaded))
    (romacs-agent-board--keep-unloaded read)
    (not (equal old read))))

(defun romacs-agent-board--reread-row (id)
  "Read unloaded session ID's row afresh into the last store read: one
session's files, never the history, after a user acted on it unloaded.
The window is read again after paint, refilling what settling emptied."
  (when-let* ((kept romacs-agent-board--unloaded) ((> (nth 1 kept) 0)))
    (pcase-let* ((`(,source ,limit ,more . ,rows) kept)
                 (row (romacs-agent-index-one id))
                 (rest (cl-remove id rows :key #'car :test #'equal)))
      (when (and row (null (romacs-agent-store-row-parent row)))
        (setq rest (romacs-agent-index--sort-desc (cons row rest))))
      (romacs-agent-board--keep-unloaded (cl-list* source limit more rest))))
  (romacs-agent-board--store-wanted t))

(provide 'romacs-agent-board-store)
;;; romacs-agent-board-store.el ends here
