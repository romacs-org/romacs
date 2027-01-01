;;; romacs-complete.el --- Vertical minibuffer completion in a layer  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Portions Copyright (C) 2021-2026 Free Software Foundation, Inc.,
;; from vertico.el by Daniel Mendler, kept as the GPL requires.

;; Maintainer: Thanos Apollo <public@thanosapollo.org>
;; Keywords: convenience, files, matching, completion

;; Romacs: derived from vertico.el by Daniel Mendler
;; (https://github.com/minad/vertico), vertico commit c60d802 ("README:
;; Remove old section about Tramp"), version 2.15, with the sorting of
;; extensions/vertico-sort.el and the commands of
;; extensions/vertico-directory.el from the same commit.  What changed
;; is marked "Romacs:" below.

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Romacs: vertico's completion UI, shown in a layer over the frame
;; instead of in the minibuffer window's overlays.  With
;; `romacs-complete-mode' on, the frame reserves no minibuffer line: the
;; minibuffer window is hosted by a child frame (`romacs--host-minibuffer'),
;; which shows the prompt and input and, for `completing-read', the
;; candidates below them in a floating glass panel, centred across the
;; frame near its top, its middle or its bottom (`romacs-complete-position'
;; places it and changes nothing else).  The minibuffer
;; stays GNU's buffer and window, with its contents, prompt, point, hooks,
;; history and recursion; only where it is drawn changes.  Messages show
;; as toasts in the frame's top-right corner and stay in *Messages*
;; (ledger/divergences VM2-MINI-COMPLETION-LAYER, VM2-ECHO-LAYER).
;;
;; `romacs-complete-state' reads the table and keeps selection buffer-local.
;; `romacs-complete-rows' prepares visible matches in the source buffer
;; and formats them in any buffer.  `romacs-complete-panel' fits the rows
;; to the layer and shows file previews.
;; The provided feature is `romacs-complete', so a vertico the user
;; installs is a separate package; enabling it turns this mode off.

;;; Code:

(eval-when-compile
  (require 'cl-lib)
  (require 'subr-x))
(require 'romacs-layer)
(require 'romacs-complete-state)

(require 'romacs-complete-panel)
(require 'completion-region)
(declare-function rmc-after-question "rmc-card" (function))

(defvar-keymap romacs-complete-map
  :doc "Minibuffer keymap of `romacs-complete-mode'.
It inherits from `minibuffer-local-map'."
  :parent minibuffer-local-map
  "<remap> <beginning-of-buffer>" #'romacs-complete-first
  "<remap> <minibuffer-beginning-of-buffer>" #'romacs-complete-first
  "<remap> <end-of-buffer>" #'romacs-complete-last
  "<remap> <scroll-down-command>" #'romacs-complete-scroll-down
  "<remap> <scroll-up-command>" #'romacs-complete-scroll-up
  "<remap> <next-line>" #'romacs-complete-next
  "<remap> <previous-line>" #'romacs-complete-previous
  "<remap> <next-line-or-history-element>" #'romacs-complete-next
  "<remap> <previous-line-or-history-element>" #'romacs-complete-previous
  "<remap> <backward-paragraph>" #'romacs-complete-previous-group
  "<remap> <forward-paragraph>" #'romacs-complete-next-group
  "<remap> <exit-minibuffer>" #'romacs-complete-directory-enter
  "<remap> <kill-ring-save>" #'romacs-complete-save
  "C-c C-p" #'romacs-complete-toggle-preview
  "C-c C-v" #'romacs-complete-play-preview
  "M-RET" #'romacs-complete-exit-input
  ;; Romacs: fido's M-j too: exit with the input as typed.
  "M-j" #'romacs-complete-exit-input
  "TAB" #'romacs-complete-insert
  ;; Romacs: vertico-directory's file name editing, on by default.
  "DEL" #'romacs-complete-directory-delete-char
  "M-DEL" #'romacs-complete-directory-delete-word)

(defvar romacs-complete--locals
  '((scroll-margin . 0)
    (romacs-complete--panel-columns . nil)
    (romacs-complete--provider . nil)
    (romacs-complete--preview-limit . nil)
    (romacs-complete--list-columns . nil)
    (romacs-complete--input-hints (romacs-complete-exit-input . "use typed text"))
    (completion-auto-help . nil)
    ;; Romacs: the layer grows with the input, never the frame's windows.
    (truncate-lines . nil))
  "Minibuffer local variables of `romacs-complete-mode'.")

(defvar-local romacs-complete--reader-map nil
  "Keymap to restore if the mode is disabled during a read.")

(defvar-local romacs-complete--input-face nil
  "Cookie for the input colour on glass.")

(defvar-local romacs-complete--reader-locals nil
  "Reader settings to restore as (VARIABLE . VALUE) or an inherited VARIABLE.")

;;;; Minibuffer updates

(defun romacs-complete--reader-compute (input)
  "Compute INPUT using the current reader's table and selection policy."
  (romacs-complete--compute input minibuffer-completion-table minibuffer-completion-predicate
                            #'romacs-complete--default minibuffer--require-match
                            romacs-complete--metadata minibuffer-history-variable))

(defvar-local romacs-complete--late nil
  "In a reader's minibuffer, the timer of its update that input put off.")

(defun romacs-complete--update-late ()
  "Show this reader's candidates once no more input comes.  The input that
put them off need not run a command, whose hook shows them: a click that
is nobody's does not.  A reader opened in this one is waited for."
  (let ((minibuffer (current-buffer)))
    (setq romacs-complete--late
          (run-with-idle-timer
           0.1 t (lambda ()
                   (when-let* ((window (active-minibuffer-window)) ((eq (window-buffer window) minibuffer)))
                     (with-selected-window window (romacs-complete--exhibit))))))))

(defun romacs-complete--late-off ()
  "Drop this reader's update that input put off: it is made or its reader ends."
  (when romacs-complete--late
    (cancel-timer romacs-complete--late)
    (setq romacs-complete--late nil)))

(defun romacs-complete--update (&optional interruptible refresh)
  "Update state, optionally INTERRUPTIBLE: when input waits, later."
  (pcase-let (((and input `(,str . ,pt)) (romacs-complete--query)))
    (romacs-complete--late-off)
    (cond
     ((and (not refresh) (equal romacs-complete--input input)))
     ((and romacs-complete--panel-columns interruptible (input-pending-p)) (romacs-complete--update-late))
     (t
      ;; Romacs: no redisplay before the candidates are computed (vertico
      ;; shows the input first, gh:minad/vertico#89): a redisplay here
      ;; paints and waits for the frame, which costs a key more than the
      ;; computation; `while-no-input' still lets typing interrupt it.
      (pcase (let ((romacs-complete--metadata (completion-metadata (substring str 0 pt)
                                                                   minibuffer-completion-table
                                                                   minibuffer-completion-predicate)))
               (romacs-complete--choose-width)
               ;; If Tramp is used, do not compute the candidates in an
               ;; interruptible fashion, since this will break the Tramp
               ;; password and user name prompts (See gh:minad/vertico#23).
               (cond
                ((and interruptible (input-pending-p)) t)
                ((or (not interruptible)
                     (and (eq 'file (romacs-complete--metadata-get 'category))
                          (or (romacs-complete--remote-p str) (romacs-complete--remote-p default-directory))))
                 (romacs-complete--reader-compute input))
                (t (let ((non-essential t))
                     (while-no-input (romacs-complete--reader-compute input))))))
        ('nil (abort-recursive-edit))
        ((and state (pred consp))
         (romacs-complete--reset-column (alist-get 'romacs-complete--candidates state))
         (dolist (s state) (set (car s) (cdr s))))
        (_ (romacs-complete--update-late)))))))

(defun romacs-complete--debug (&rest _)
  "Debugger used by `romacs-complete--protect'."
  (let ((inhibit-message t))
    (require 'backtrace)
    (declare-function backtrace-to-string "backtrace")
    (message "romacs-complete detected an error:\n%s" (backtrace-to-string)))
  (let (message-log-max)
    (message "%s %s"
             (propertize "romacs-complete detected an error:" 'face 'error)
             (substitute-command-keys "Press \\[view-echo-area-messages] to see the stack trace")))
  nil)

(defun romacs-complete--protect (fun)
  "Protect FUN such that errors are caught.
The stack trace of an error is shown in the *Messages* buffer."
  (ignore-errors
    (handler-bind ((error #'romacs-complete--debug))
      (funcall fun))))

(defun romacs-complete--count-message (_symbol value operation _where)
  "Give a temporary message the count's space, even between commands.
When the message overlay goes away, restore the count at once."
  (when-let* (((eq operation 'set)) (window (active-minibuffer-window)))
    (with-selected-window window
      (when romacs-complete--count-ov
        (if value (overlay-put romacs-complete--count-ov 'after-string nil)
          (romacs-complete--display-count))))))

(defun romacs-complete--exhibit ()
  "Exhibit completion UI, once no question has the next key."
  (unless (romacs-layer-question-reads-p) (romacs-complete--exhibit-now)))

(defvar-local romacs-complete--caret nil
  "The `cursor-type' of this reader, in a list, while a question hides it.")

(defun romacs-complete--question ()
  "Hide the caret and the key of the reader that waits under a question by key."
  (when-let* (((romacs-layer-question-reads-p)) (window (active-minibuffer-window)))
    (with-current-buffer (window-buffer window)
      (when (and romacs-complete--count-ov (not romacs-complete--caret))
        (let ((reader (current-buffer)) (caret (list cursor-type)))
          (when (rmc-after-question (lambda () (romacs-complete--go-on reader caret)))
            (romacs-complete--preview-stop)
            (setq romacs-complete--caret caret)
            (setq-local cursor-type nil)
            (when romacs-complete-count-hint
              (setq romacs-complete-count-hint nil)
              (romacs-complete--display-count))
            (when (if romacs-complete--candidates (romacs-complete--given) (romacs-complete--unmatched-p))
              (with-selected-window window (romacs-complete--lay-out)))))))))

(defun romacs-complete--go-on (reader caret)
  "Give READER its CARET back after a question, and show what came meanwhile.
Its caret is its own even if the mode is off by now."
  (when (and (buffer-live-p reader) (eq caret (buffer-local-value 'romacs-complete--caret reader)))
    (with-current-buffer reader
      (setq-local romacs-complete--caret nil cursor-type (car caret))
      (when-let* (((overlayp romacs-complete--count-ov)) (window (get-buffer-window reader t)))
        (with-selected-window window (romacs-complete--exhibit))))))
(add-hook 'romacs-layer-question-hook #'romacs-complete--question)

(defun romacs-complete--exhibit-now ()
  "Exhibit completion UI."
  (romacs-complete--protect
   (lambda ()
     (let ((buffer-undo-list t)) ;; Overlays affect point position and undo list!
       (romacs-complete--update 'interruptible)
       (romacs-complete--prompt-selection)
       (romacs-complete--display-count)
       ;; Romacs: as many rows as the panel has room for, below the
       ;; input as it wraps at the panel's width.
       (romacs--resize-mini-window)
       (romacs-complete--lay-out)
       (romacs-complete--preview romacs-complete--layer)))))

(defun romacs-complete-choice (&optional refresh)
  "Return the current candidate, including edits typed just before this key.
With REFRESH, ask the table again and keep the selected position."
  (let ((at romacs-complete--index))
    (romacs-complete--update nil refresh)
    (when refresh (romacs-complete--goto at))
    (romacs-complete--candidate)))

(defun romacs-complete-refresh (minibuffer)
  "Refresh a pending completion in MINIBUFFER or a source buffer.
Under another prompt the minibuffer refreshes once that is left."
  (when (and (buffer-live-p minibuffer) (eq minibuffer romacs-capf--source))
    (with-current-buffer minibuffer (completion-region-refresh)))
  (when (and (buffer-live-p minibuffer) (buffer-local-value 'romacs-complete--count-ov minibuffer))
    (with-current-buffer minibuffer (setq romacs-complete--input t))
    (when-let* ((window (get-buffer-window minibuffer t)))
      (with-selected-window window (romacs-complete--exhibit)))))

(defun romacs-complete--prepare ()
  "Ensure that the state is prepared before running the next command."
  (when-let* ((cmd (and (symbolp this-command) (symbol-name this-command)))
              ((string-prefix-p "romacs-complete-" cmd))
              ((not (and romacs-complete--metadata (string-prefix-p "romacs-complete-directory-" cmd)))))
    (romacs-complete--update)))

(defun romacs-complete--setup ()
  "Setup completion UI."
  (remove-hook 'minibuffer-setup-hook #'romacs-complete--setup)
  ;; Romacs: icomplete, when the user enables it, owns its minibuffers.
  (when (and romacs-complete-mode (not (bound-and-true-p icomplete-mode)))
    ;; Give wrapped lines back as the input shortens.
    (pcase-dolist (`(,variable . ,value) (if resize-mini-windows
                                             (cons '(resize-mini-windows . t) romacs-complete--locals)
                                           romacs-complete--locals))
      (push (if (local-variable-p variable) (cons variable (symbol-value variable)) variable)
            romacs-complete--reader-locals)
      (set (make-local-variable variable) value))
    (setq-local face-remapping-alist (mapcar #'romacs-faces-copy-remapping face-remapping-alist)
                romacs-complete--reader-map (current-local-map)
                romacs-complete--input-face (face-remap-add-relative 'default 'romacs-complete-name)
                romacs-complete--input t
                romacs-complete--count-ov (make-overlay (point-min) (point-min) nil t t))
    ;; Romacs: the prompt's label recedes; the input is what the panel shows.
    (let ((inhibit-read-only t))
      (add-face-text-property (point-min) (minibuffer-prompt-end) 'romacs-complete-prompt))
    (overlay-put romacs-complete--count-ov 'priority 1) ;; For `minibuffer-depth-indicate-mode'
    (use-local-map romacs-complete-map)
    (add-hook 'pre-command-hook #'romacs-complete--prepare nil 'local)
    (add-hook 'post-command-hook #'romacs-complete--exhibit nil 'local)))

(defun romacs-complete--advice (&rest app)
  "Advice for completion function, apply APP."
  (unwind-protect ;; Do not use `minibuffer-setup-hook' for idempotency.
      (dlet ((completion-eager-display nil))
        (add-hook 'minibuffer-setup-hook #'romacs-complete--setup)
        (apply app))
    (remove-hook 'minibuffer-setup-hook #'romacs-complete--setup)))

;;;; Commands

(defun romacs-complete-first ()
  "Go to first candidate, or to the prompt when the first candidate is selected."
  (interactive)
  (romacs-complete--goto (if (> romacs-complete--index 0) 0 -1)))

(defun romacs-complete-last ()
  "Go to last candidate."
  (interactive)
  (romacs-complete--goto (1- romacs-complete--total)))

(defun romacs-complete-scroll-down (&optional n)
  "Go back by N pages."
  (interactive "p")
  (let ((rows (romacs-complete--rows)) (pages (or n 1)))
    (dotimes (_ (min (abs pages) romacs-complete--total))
      (romacs-complete--page rows (if (> pages 0) -1 1)))))

(defun romacs-complete-scroll-up (&optional n)
  "Go forward by N pages."
  (interactive "p")
  (romacs-complete-scroll-down (- (or n 1))))

(defun romacs-complete-next (&optional n)
  "Go forward N candidates."
  (interactive "p")
  (let ((index (+ romacs-complete--index (or n 1))))
    (romacs-complete--goto
     (cond
      ((not romacs-complete-cycle) index)
      ((= romacs-complete--total 0) -1)
      (romacs-complete--allow-prompt (1- (mod (1+ index) (1+ romacs-complete--total))))
      (t (mod index romacs-complete--total))))))

(defun romacs-complete-previous (&optional n)
  "Go backward N candidates."
  (interactive "p")
  (romacs-complete-next (- (or n 1))))

(defun romacs-complete--match-p (input)
  "Return t if INPUT is a valid match."
  (let ((rm minibuffer--require-match))
    (or (memq rm '(nil confirm-after-completion))
        (equal "" input) ;; Null completion, returns default value
        (if (functionp rm) (funcall rm input) ;; require-match can be a function
          (test-completion input minibuffer-completion-table minibuffer-completion-predicate))
        (if (eq rm 'confirm) (eq (ignore-errors (read-char "Confirm")) 13)
          (minibuffer-message "Match required") nil))))

(defun romacs-complete-exit (&optional arg)
  "Exit minibuffer with current candidate or input if prefix ARG is given.
When the selected candidate is an unfinished term prefix, insert it and
stay in the minibuffer so its values can be completed."
  (interactive "P")
  (if (and (not arg) (romacs-complete--term-prefix-selected-p))
      (romacs-complete-insert)
    (when (and (not arg) (>= romacs-complete--index 0))
      (romacs-complete-insert t))
    (when (romacs-complete--match-p (minibuffer-contents-no-properties))
      (exit-minibuffer))))

(defun romacs-complete-next-group (&optional n)
  "Cycle N groups forward.
When the prefix argument is 0, the group order is reset."
  (interactive "p")
  (when (cdr romacs-complete--groups)
    (setq romacs-complete--groups (and (not (eq n 0))
                                       (romacs-complete--cycle romacs-complete--groups
                                                               (let ((len (length romacs-complete--groups)))
                                                                 (- len (mod (- (or n 1)) len)))))
          romacs-complete--lock-groups romacs-complete--groups
          romacs-complete--lock-candidate nil
          romacs-complete--input nil)))

(defun romacs-complete-previous-group (&optional n)
  "Cycle N groups backward.
When the prefix argument is 0, the group order is reset."
  (interactive "p")
  (romacs-complete-next-group (- (or n 1))))

(defun romacs-complete-exit-input ()
  "Exit minibuffer with input."
  (interactive)
  (romacs-complete-exit t))
(put 'romacs-complete-exit-input :advertised-binding (kbd "M-RET"))

(defun romacs-complete-save ()
  "Save current candidate to kill ring."
  (interactive)
  (if (or (use-region-p) (not transient-mark-mode))
      (call-interactively #'kill-ring-save)
    (kill-new (substring-no-properties (romacs-complete--candidate)))))

;;;; File names (vertico-directory.el)

(defun romacs-complete-directory-enter (&optional arg)
  "Enter directory or exit completion with current candidate.
Before a later field, accept a valid path or a new file in a valid
directory as typed unless a candidate was explicitly selected.
Exit with current input if prefix ARG is given."
  (interactive "P")
  ;; Romacs: RET runs this in every minibuffer, and `romacs-complete--prepare'
  ;; leaves directory commands to the state the last key left; keys typed
  ;; faster than candidates compute leave that state behind the input.
  (romacs-complete--update)
  (cond
   ((or arg (< romacs-complete--index 0) (not (eq 'file (romacs-complete--metadata-get 'category))))
    (romacs-complete-exit arg))
   ((and (not (eobp)) (not (string-empty-p (romacs-complete--suffix))))
    ;; An earlier component's default candidate can change an already valid path.
    (romacs-complete-exit
     (and (not romacs-complete--lock-candidate)
          (let ((input (minibuffer-contents-no-properties))
                (table minibuffer-completion-table)
                (pred minibuffer-completion-predicate))
            (or (test-completion input table pred)
                (when-let* ((dir (file-name-directory input)))
                  (test-completion dir table pred)))))))
   (t (romacs-complete--accept-final-field))))

(defun romacs-complete--accept-final-field ()
  "Enter a directory in the final field, or accept the selected file."
  (if-let* (((not (equal romacs-complete--base "")))
            (cand (romacs-complete--candidate))
            ((or (string-suffix-p "/" cand)
                 (and (romacs-complete--remote-p cand)
                      (string-suffix-p ":" cand))))
            ;; Handle /./ and /../ manually instead of via `expand-file-name'
            ;; and `abbreviate-file-name', such that we don't accidentally
            ;; perform unwanted substitutions in the existing completion.
            ((progn
               (setq cand (string-replace "/./" "/" cand))
               (unless (string-suffix-p "/../../" cand)
                 (setq cand (replace-regexp-in-string "/[^/|:]+/\\.\\./\\'" "/" cand)))
               (not (equal (minibuffer-contents-no-properties) cand)))))
      (progn
        (delete-minibuffer-contents)
        (insert cand))
    (romacs-complete-exit)))

(defun romacs-complete-directory-up (&optional n)
  "Delete N names before point."
  (interactive "p")
  (when (and (> (point) (minibuffer-prompt-end))
             (eq 'file (romacs-complete--metadata-get 'category)))
    (let ((path (buffer-substring-no-properties (minibuffer-prompt-end) (point)))
          found)
      (when (string-match-p "\\`~[^/]*/\\'" path)
        (delete-minibuffer-contents)
        (insert (expand-file-name path)))
      (dotimes (_ (or n 1) found)
        (save-excursion
          (let ((end (point)))
            (goto-char (1- end))
            (when (search-backward "/" (minibuffer-prompt-end) t)
              (delete-region (1+ (point)) end)
              (setq found t))))))))

(defun romacs-complete-directory-delete-char (n)
  "Delete N directories or chars before point."
  (interactive "p")
  (unless (and (not (and (use-region-p) delete-active-region (= n 1)))
               (eq (char-before) ?/) (romacs-complete-directory-up n))
    (with-no-warnings (delete-backward-char n))))

(defun romacs-complete-directory-delete-word (n)
  "Delete N directories or words before point."
  (interactive "p")
  (unless (and (eq (char-before) ?/) (romacs-complete-directory-up n))
    (delete-region (prog1 (point) (backward-word n)) (point))))

(defun romacs-complete-directory-tidy ()
  "Tidy shadowed file names, see `rfn-eshadow-overlay'."
  (when (and romacs-complete-mode (eq this-command #'self-insert-command))
    (dolist (ov '(tramp-rfn-eshadow-overlay rfn-eshadow-overlay))
      (when (and (boundp ov)
                 (setq ov (symbol-value ov))
                 (overlay-buffer ov)
                 (= (point) (point-max))
                 (> (point) (overlay-end ov)))
        (delete-region (overlay-start ov) (overlay-end ov))))))

;;;; Minibuffer hooks

(defun romacs-complete--prompt-follow (buffer)
  "Refit BUFFER's visible panel when its prompt geometry changes."
  (let ((frame romacs-complete--layer))
    (when (and romacs-complete-mode (frame-live-p frame))
      (let ((prompt (and (romacs-complete--prompt-only-p buffer) buffer)))
        (when (and (romacs-complete--prompt-record frame prompt t) (frame-visible-p frame))
          (romacs-complete--refit-panel frame 0)
          (when prompt
            (setq romacs-complete--prompt-height
                  (window-pixel-height (minibuffer-window (frame-parent frame))))))))))

(declare-function face-remap-remove-relative "face-remap" (cookie))

(defun romacs-complete--detach ()
  "Return the current minibuffer to its reader without ending the read."
  (remove-hook 'after-change-functions #'romacs-complete--prompt-edited t)
  (romacs-complete--late-off)
  (when romacs-complete--count-ov
    (remove-hook 'pre-command-hook #'romacs-complete--prepare t)
    (remove-hook 'post-command-hook #'romacs-complete--exhibit t)
    (face-remap-remove-relative romacs-complete--input-face)
    (kill-local-variable 'romacs-complete--input-face)
    (delete-overlay romacs-complete--count-ov)
    (kill-local-variable 'romacs-complete--count-ov)
    (kill-local-variable 'romacs-complete--input)
    (dolist (entry romacs-complete--reader-locals)
      (if (consp entry)
          (set (make-local-variable (car entry)) (cdr entry))
        (kill-local-variable entry)))
    (kill-local-variable 'romacs-complete--reader-locals)
    (when (eq (current-local-map) romacs-complete-map)
      (use-local-map romacs-complete--reader-map))))

(defun romacs-complete--release-candidates (depth)
  "Release the candidate buffer for minibuffer DEPTH."
  (when-let* ((buffer (get-buffer (romacs-complete--candidates-name depth))))
    (romacs--release-claim buffer)))

(defun romacs-complete--prompt-hooks-off ()
  "Detach the mode from every minibuffer, including suspended reads."
  (romacs-complete--prompt-clear-metrics)
  (dotimes (level (minibuffer-depth))
    (romacs-complete--release-candidates (1+ level)))
  (dolist (buffer (buffer-list))
    (when (string-prefix-p " *Minibuf-" (buffer-name buffer))
      (with-current-buffer buffer (romacs-complete--detach)))))

(defun romacs-complete--prompt-edited (&rest _)
  "`after-change-functions' of a prompt-only minibuffer: its text changed
\(typed, deleted, the prompt replaced), so its widest line may have."
  (romacs-complete--prompt-follow (current-buffer)))

(defun romacs-complete--minibuffer-setup ()
  "Hide the message toasts, as the minibuffer replaces the echo area's
message (minibuf.c `clear_message').  Show the minibuffer's layer for a
minibuffer without candidates, as wide as its prompt asks; a completion
one records no prompt width."
  (when romacs-complete-mode
    (romacs-layer-toast-clear)
    (romacs-complete--preview-clear)
    (if (local-variable-p 'romacs-complete--input)
        (romacs-complete--prompt-clear-metrics)
      (let ((frame (romacs-complete--frame)))
        (romacs-complete--prompt-record frame (current-buffer))
        (add-hook 'after-change-functions #'romacs-complete--prompt-edited nil t)
        (let ((buffer (romacs-complete--candidates-buffer)))
          (with-current-buffer buffer (let ((inhibit-read-only t)) (erase-buffer)))
          (romacs-complete--show buffer 0))
        (setq romacs-complete--prompt-height
              (window-pixel-height (minibuffer-window (frame-parent frame))))))))

(defun romacs-complete--outer-panel (depth)
  "Return (MINIBUFFER . CANDIDATES) to resume after DEPTH, or nil to hide."
  (when-let* ((outer (1- depth))
              ((> outer 0))
              (mini (get-buffer (format " *Minibuf-%d*" outer)))
              (candidates (get-buffer (romacs-complete--candidates-name outer))))
    (cons mini candidates)))

(defun romacs-complete--minibuffer-exit ()
  "Release this prompt's candidates before its caller can park.
Restore the outer panel before its minibuffer becomes current again."
  (kill-local-variable 'romacs-complete-loading)
  (romacs-complete--late-off)
  (let ((depth (minibuffer-depth)))
    (romacs-complete--release-candidates depth)
    (romacs-complete--preview-clear)
    (when (frame-live-p romacs-complete--layer)
      (romacs-complete--prompt-clear-metrics)
      (pcase (romacs-complete--outer-panel depth)
        (`(,mini . ,candidates)
         (with-current-buffer mini
           ;; Its place too: the frame may have another size since.
           (romacs-complete--prompt-clear-metrics)
           (when (romacs-complete--prompt-only-p mini)
             (romacs-complete--prompt-record romacs-complete--layer mini))
           (romacs-complete--show candidates (min (length romacs-complete--lines) (romacs-complete--rows))
                                  (romacs-complete--marked-line))
           (when romacs-complete--preview-limit
             (romacs-complete--preview-open romacs-complete--layer))
           (romacs-complete--preview romacs-complete--layer)))
        (_ (romacs-floater-hide-frame romacs-complete--layer :keep-focus t))))))

;;;; Messages (Romacs): toasts (romacs-layer.el)

(defvar romacs-echo-area-functions nil
  "Functions the host calls with the echo area's new message, a string,
or nil once the echo area is cleared.")

(defvar romacs--startup-read-prompt nil
  "During an initial keyboard read, its (ECHO . BUFFER) or nil.")

(defun romacs-complete--fit-read (buffer root)
  "Center BUFFER in ROOT, as large as its text wrapped there."
  (romacs-layer-show buffer :root root :position 'center
                     :parameters (romacs-layer-glass-parameters romacs-layer-glass)))

(defun romacs-complete--show-read (text)
  "Keep TEXT visible for the read even when notifications replace each other."
  (unless (buffer-live-p (cdr romacs--startup-read-prompt))
    (let* ((buffer (generate-new-buffer " *romacs-startup-prompt*"))
           (root (romacs-chrome-root-frame))
           ;; A configure can arrive before input or during a nested read.
           (follow (lambda (frame)
                     (when (eq frame root)
                       (romacs-complete--fit-read buffer root)))))
      (setcdr romacs--startup-read-prompt buffer)
      (with-current-buffer buffer
        (setq-local mode-line-format nil header-line-format nil cursor-type nil)
        (romacs-layer-wrap-words)
        (insert text)
        (goto-char (point-min))
        (add-hook 'window-size-change-functions follow)
        (add-hook 'kill-buffer-hook
                  (lambda () (remove-hook 'window-size-change-functions follow)) nil t))
      (romacs-complete--fit-read buffer root))))

(defun romacs-complete--read-ended (_symbol _value operation _where)
  "Release this read's buffer and child frame when OPERATION unbinds it."
  (when (and (eq operation 'unlet) (buffer-live-p (cdr romacs--startup-read-prompt)))
    (kill-buffer (cdr romacs--startup-read-prompt))))

(add-variable-watcher 'romacs--startup-read-prompt #'romacs-complete--read-ended)

(defun romacs-complete--message (text)
  "Show TEXT in a startup read layer or as a toast, unless a function
of `romacs-layer-echo-claim-functions' shows it otherwise, which hides a
toast of the same text.  TEXT nil,
the echo area's clearing, hides the toasts, as the echo area clears;
a clearing that makes way for the message a command left keeps that
message's kind (`romacs-layer-toast-kind')."
  (cond
   ((null text)
    (unless (current-message) (setq romacs-layer--command-error nil))
    (romacs-layer-toast-clear))
   ((equal text ""))
   ((and romacs--startup-read-prompt (eq (car romacs--startup-read-prompt) (current-message)))
    (romacs-complete--show-read text))
   ((seq-some (lambda (regexp) (string-match-p regexp text)) romacs-layer-toast-ignore)
    (setq romacs-layer--command-error nil))
   ((run-hook-with-args-until-success 'romacs-layer-echo-claim-functions text)
    (setq romacs-layer--command-error nil)
    (romacs-layer-toast-hide-text text))
   (t (romacs-layer-toast text (romacs-layer-toast-kind)))))

;;;; The mode

(defun romacs-complete--command-p (_sym buffer)
  "Return non-nil if `romacs-complete-mode' is active in BUFFER."
  (buffer-local-value 'romacs-complete--input buffer))

(defun romacs-complete--yield-to-vertico ()
  "Restore the current reader and let Vertico handle the next read."
  (when (bound-and-true-p vertico-mode)
    (romacs-complete-mode -1)))

(defun romacs-complete--disable-other-modes ()
  "Turn off competing minibuffer completion modes."
  (dolist (mode '(vertico-mode fido-vertical-mode fido-mode icomplete-vertical-mode icomplete-mode))
    (when (and (fboundp mode) (boundp mode) (symbol-value mode))
      (funcall mode -1)
      (message "romacs-complete-mode turned %s off" mode))))

(defun romacs-complete--configure-readers (enable)
  "Install or remove the completion readers, preserving a custom region function."
  (when (eq (default-value 'completion-in-region-function)
            (if enable #'completion--in-region #'romacs-complete-at-point))
    (setq-default completion-in-region-function
                  (if enable #'romacs-complete-at-point #'completion--in-region)))
  (dolist (variable '(minibuffer--message-overlay minibuffer-message-overlay))
    (funcall (if enable #'add-variable-watcher #'remove-variable-watcher)
             variable #'romacs-complete--count-message))
  (dolist (fun '(completing-read-default completing-read-multiple))
    (if enable
        (advice-add fun :around #'romacs-complete--advice)
      (advice-remove fun #'romacs-complete--advice))))

;;;###autoload
(define-minor-mode romacs-complete-mode
  "Vertical minibuffer completion, with the minibuffer shown in a layer.
The frame then reserves no minibuffer line: the prompt, the input and
the candidates show in a panel, a child frame over the frame's windows,
placed by `romacs-complete-position', and messages show briefly as toasts in the
frame's top-right corner (`romacs-layer-toast').  Turning it on turns
Fido, Icomplete and Vertico off.  Enabling Vertico turns this mode off."
  :global t :group 'romacs-complete
  (romacs-complete--configure-readers romacs-complete-mode)
  (cond
   (romacs-complete-mode
    (romacs-complete--disable-other-modes)
    (add-hook 'vertico-mode-hook #'romacs-complete--yield-to-vertico)
    (add-hook 'minibuffer-setup-hook #'romacs-complete--minibuffer-setup)
    (add-hook 'minibuffer-exit-hook #'romacs-complete--minibuffer-exit)
    (add-hook 'window-configuration-change-hook #'romacs-complete--preview-resize)
    (add-hook 'romacs-echo-area-functions #'romacs-complete--message)
    (advice-add 'romacs--cmd-error :before #'romacs-layer--note-command-error)
    (advice-add 'undefined :before #'romacs-layer--note-undefined)
    (add-hook 'rfn-eshadow-update-overlay-hook #'romacs-complete-directory-tidy)
    (add-hook 'after-make-frame-functions #'romacs-complete--host)
    (mapc #'romacs-complete--host (frame-list))
    (romacs-complete--frame))
   (t
    (remove-hook 'vertico-mode-hook #'romacs-complete--yield-to-vertico)
    (remove-hook 'after-make-frame-functions #'romacs-complete--host)
    (remove-hook 'minibuffer-setup-hook #'romacs-complete--minibuffer-setup)
    (remove-hook 'minibuffer-exit-hook #'romacs-complete--minibuffer-exit)
    (remove-hook 'window-configuration-change-hook #'romacs-complete--preview-resize)
    (remove-hook 'romacs-echo-area-functions #'romacs-complete--message)
    (advice-remove 'romacs--cmd-error #'romacs-layer--note-command-error)
    (advice-remove 'undefined #'romacs-layer--note-undefined)
    (remove-hook 'rfn-eshadow-update-overlay-hook #'romacs-complete-directory-tidy)
    (romacs-layer-toast-clear)
    (romacs-complete--preview-clear)
    (romacs-complete--prompt-hooks-off)
    (dolist (frame (frame-list))
      (when (frame-parameter frame 'romacs-complete-host) (delete-frame frame)))
    (setq romacs-complete--layer nil))))

;; Do not show the mode's commands in M-X
(dolist (sym '( romacs-complete-next romacs-complete-next-group romacs-complete-previous
                romacs-complete-previous-group romacs-complete-scroll-down romacs-complete-scroll-up
                romacs-complete-exit romacs-complete-insert romacs-complete-exit-input
                romacs-complete-play-preview
                romacs-complete-save romacs-complete-first romacs-complete-last
                romacs-complete-directory-up romacs-complete-directory-enter
                romacs-complete-directory-delete-char romacs-complete-directory-delete-word))
  (put sym 'completion-predicate #'romacs-complete--command-p))

(provide 'romacs-complete)
;;; romacs-complete.el ends here
