;;; romacs-startup.el --- GUI session support -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Keep the native `window-child' for the host's window commands.
;; Loading window.el replaces the public definition.

;;; Code:

(fset 'romacs-gui--window-child (symbol-function 'window-child))
;; As in bindings.el, allow a buffer's process indicator to use :eval.
(put 'mode-line-process 'risky-local-variable t)
;; The default face's font: Iosevka at 14 points, which Romacs ships and
;; registers for itself (assets/fonts, ledger/divergences VM2-FONT-BUNDLED), so
;; every way of starting a session gets it without a launcher saying so;
;; its colours, and every other face's, are the stock theme's
;; (etc/themes/default-theme.el, lisp/ui/themes/romacs-theme.el).
(defface default '((t (:family "Iosevka" :height 140))) "The launch font.")
(defface romacs-comment '((t (:inherit font-lock-comment-face))) "A dim annotation.")
(defface romacs-code '((t (:inherit font-lock-string-face))) "Source shown as text.")
(defface romacs-result '((t (:inherit font-lock-constant-face))) "An evaluation's result.")
(setq romacs-gui-quit-requested nil)
;; Pending confirmation consumes future GUI keys, not read-string's macro input.
(defvar romacs-gui-pending nil
  "The quit question asked and not yet answered, (BUFFER . MAP): where it was
asked, and the map that takes its answers there, or nil.")
(declare-function romacs-checkpoint--clear "romacs-checkpoint-write" ())
(defun romacs-gui-dirty-p ()
  (and buffer-file-name (buffer-modified-p)))
(defun romacs-gui-echo (text)
  "Show TEXT in the echo area, unlogged.
It is the echo area's message, which the host shows and keeps until the
next command (crates/romacs-vm-gui/src/echo.rs): text put in the
minibuffer's buffer behind its back is erased by the next idle pass."
  (let ((message-log-max nil)) (message "%s" text)))
(declare-function romacs-popup-dismiss "romacs-popup" (&optional buffer))
(declare-function romacs-layer-question "romacs-layer" (text))
(defun romacs-gui-confirm-quit (&optional mail dirty)
  "Ask to confirm the quit with `y'/`n' in the current buffer, above its maps.
MAIL warns of outgoing mail, DIRTY of unsaved changes as well.
A menu taking keys is dismissed first: its map over every key would take
the answer.  The question shows until `romacs-gui-answer-no', which every
answer runs.  The answers are taken only once it shows: an error before
that leaves nothing for a `y' to consent to."
  (when (fboundp 'romacs-popup-dismiss) (romacs-popup-dismiss))
  (when romacs-gui-pending (romacs-gui-answer-no))
  (let ((question
         (substitute-command-keys
          (concat
           (and mail "Mail is still being sent and may be lost. ")
           (cond ((and (fboundp 'romacs-term-any-running-p) (romacs-term-any-running-p))
                  "Running terminals exist; close processes and discard changes?")
                 ((and mail (not dirty)) "Quit Romacs anyway?")
                 (t "Modified file buffers exist; discard unsaved changes?"))
           " (\\`y'/\\`n'; \\`C-g' cancels)"))))
    (when (fboundp 'romacs-layer-question) (romacs-layer-question question))
    (romacs-gui-echo question))
  (let ((map (make-sparse-keymap)) (buffer (current-buffer)))
    ;; Any other key cancels the question before it is looked up
    ;; (presentation.rs), so one that still comes here is an answer typed
    ;; under another layout: refused, whatever a search or a mode below makes
    ;; of it, it is tried as its Latin letter.
    (pcase-dolist (`(,key . ,command) '(([121] . romacs-gui-answer-yes) ([110] . romacs-gui-answer-no)
                                        ([7] . romacs-gui-answer-no) ([t] . undefined)))
      (define-key map key (list 'menu-item "" command
                                :filter (lambda (command) (and (eq (current-buffer) buffer) command)))))
    (setq romacs-gui-pending (cons buffer map))
    (internal-push-keymap map 'overriding-terminal-local-map)))
(defun romacs-gui-answer-no ()
  (interactive)
  (when romacs-gui-pending
    (let ((pending romacs-gui-pending))
      (setq romacs-gui-pending nil)
      (when (fboundp 'romacs-layer-question) (romacs-layer-question nil))
      (internal-pop-keymap (cdr pending) 'overriding-terminal-local-map)))
  (romacs-gui-echo "Cancelled"))
(defun romacs-gui--cancel-pending-unless (answer)
  "Cancel a pending confirmation before a command runs.
A confirmation belongs only to the next answer in the buffer that asked:
keep it when ANSWER is non-nil and that buffer is current."
  (when (and romacs-gui-pending
             (not (and answer (eq (current-buffer) (car romacs-gui-pending)))))
    (romacs-gui-answer-no)))
(defun romacs-gui-answer-yes ()
  (interactive)
  (let ((pending romacs-gui-pending))
    (romacs-gui-answer-no)
    (when pending (romacs-gui-quit-confirmed))))
(defun romacs-gui-quit-confirmed ()
  "End the session at the GUI's next turn, its unsaved text let go: the
crash checkpoint holding it goes too (romacs-checkpoint-write.el), as
this end runs no `kill-emacs-hook'.  C-g, with a disk that does not
answer, ends the wait for that, not the quit."
  (unwind-protect (when (fboundp 'romacs-checkpoint--clear) (romacs-checkpoint--clear))
    (setq romacs-gui-quit-requested t)))
(defun romacs-gui-application-quit ()
  "Answer a native quit before the interrupted key read continues."
  (when romacs-gui-pending (romacs-gui-answer-no))
  (romacs-gui-quit)
  (when romacs-gui-pending
    (unwind-protect
        (let* ((typed (read-event (current-message)))
               (answer (or (romacs-latin-key typed) typed)))
          (cond ((eq answer ?y) (romacs-gui-answer-yes))
                ((and typed (not (memq answer '(?n 7))))
                 (setq unread-command-events (cons typed unread-command-events)))))
      (when romacs-gui-pending (romacs-gui-answer-no))))
  (when romacs-gui-quit-requested (kill-emacs)))
(declare-function romacs-mail-sending-p "romacs-mail-send" ())
(defun romacs-gui-quit ()
  "Ask before quitting with modified files, running terminals or outgoing mail."
  (interactive)
  (let ((buffers (buffer-list)) (dirty nil)
        (mail (and (not noninteractive) (fboundp 'romacs-mail-sending-p) (romacs-mail-sending-p))))
    (while buffers
      (with-current-buffer (car buffers)
        (when (and buffer-file-name (romacs-gui-dirty-p)) (setq dirty t)))
      (setq buffers (cdr buffers)))
    (if (or dirty mail (and (fboundp 'romacs-term-any-running-p) (romacs-term-any-running-p)))
        (romacs-gui-confirm-quit mail dirty)
      (romacs-gui-quit-confirmed))))
;; M-x has nothing to answer, and GNU's name for quitting.
(put 'romacs-gui-answer-yes 'completion-predicate 'ignore)
(put 'romacs-gui-answer-no 'completion-predicate 'ignore)
(put 'romacs-gui-quit 'completion-predicate 'ignore)
