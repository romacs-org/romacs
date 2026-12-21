;;; romacs-desktop-view.el --- Views saved as a recipe, filled when first shown  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A view whose text comes from elsewhere (a daemon, a repository, a
;; store) survives a restart as a recipe, (WHAT . HOW): WHAT says what it
;; shows, HOW where the user was in it.  Session images and desktop files
;; both carry it, through `desktop-save-buffer' and
;; `desktop-buffer-mode-handlers'.  Its buffer comes back in its mode with
;; no text of its own, asks for nothing, and is filled once, when a window
;; first shows it.  A mode takes part so:
;;
;;   (romacs-desktop-view-define 'foo-mode
;;     :save    #'foo--recipe      ; no arguments: (WHAT . HOW) or nil
;;     :fill    #'foo--restore     ; WHAT HOW: set the locals, then refresh
;;     :refresh #'foo-refresh)     ; the command that tries again
;;
;; with `desktop-save-buffer' set to `romacs-desktop-view-save' in its
;; body.  The recipe stays the buffer's, and is what it saves, until the
;; mode has the view's data and calls `romacs-desktop-view-settle'.  Until
;; then the mode's refresh, and any command that opens the view, calls
;; `romacs-desktop-view-refill' first.  A mode with a buffer format of its
;; own uses `romacs-desktop-view-when-shown' alone.

;;; Code:

(require 'cl-lib)
(require 'warm-restart-kept-out)

(defvar desktop-buffer-major-mode)
(defvar desktop-buffer-mode-handlers)
(defvar warm-restart-activate-functions)
(defvar warm-restart-handler-skipped)
(defvar warm-restart-passive)

;;;; Waiting for a window

(defvar-local romacs-desktop-view--fill nil
  "The function that fills this restored buffer when a window first shows
it, nil once it has run.")

(defun romacs-desktop-view-unseen-p ()
  "Whether the current buffer was restored and still waits to be shown."
  (and romacs-desktop-view--fill t))

(defun romacs-desktop-view--disarm ()
  "Have the current buffer wait for no window; return the fill that waited."
  (remove-hook 'window-buffer-change-functions #'romacs-desktop-view--shown t)
  (prog1 romacs-desktop-view--fill (setq romacs-desktop-view--fill nil)))

(defun romacs-desktop-view--fill-now ()
  "Run the current buffer's waiting fill, if any, for the only time."
  (when-let* ((fill (romacs-desktop-view--disarm))) (funcall fill)))

(defun romacs-desktop-view--shown (window)
  "Fill the current buffer if WINDOW now displays it."
  (when (and (window-live-p window) (eq (window-buffer window) (current-buffer)))
    (romacs-desktop-view--fill-now)))

(defun romacs-desktop-view--arm (buffer)
  "Fill BUFFER now if a window shows it, else when one first does."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (if (get-buffer-window buffer t)
          (romacs-desktop-view--fill-now)
        (when romacs-desktop-view--fill
          (add-hook 'window-buffer-change-functions #'romacs-desktop-view--shown nil t))))))

(defun romacs-desktop-view-when-shown (fill)
  "Call FILL once in the current buffer, when a window first shows it.
While a session is being restored nothing counts as shown: a buffer
already in a window is filled when the restore is over."
  (setq romacs-desktop-view--fill fill)
  (let ((buffer (current-buffer)))
    (if (bound-and-true-p warm-restart-passive)
        (push (lambda () (romacs-desktop-view--arm buffer)) warm-restart-activate-functions)
      (romacs-desktop-view--arm buffer))))

;;;; Recipes

(defvar-local romacs-desktop-view--recipe nil
  "The recipe, (WHAT . HOW), this buffer was restored from, until its view
has the data (`romacs-desktop-view-settle').")

(defvar romacs-desktop-view--filling nil "Non-nil while a mode's :fill runs.")

(cl-defun romacs-desktop-view-define (mode &key save fill refresh)
  "Have MODE's buffers saved as recipes and filled when first shown.
SAVE, called with no arguments in a buffer, returns its recipe or nil for
nothing to save.  FILL is called with a recipe's WHAT and HOW in a buffer
of MODE.  REFRESH is the command named to try again when FILL fails."
  (put mode 'romacs-desktop-view (list :save save :fill fill :refresh refresh))
  (setf (alist-get mode desktop-buffer-mode-handlers) #'romacs-desktop-view-restore))

(defun romacs-desktop-view--of-mode (key)
  "What the current buffer's mode declared for KEY."
  (plist-get (get major-mode 'romacs-desktop-view) key))

(defun romacs-desktop-view-recipe ()
  "The recipe this buffer was restored from while it is not settled, or nil."
  romacs-desktop-view--recipe)

(defun romacs-desktop-view-settle ()
  "Drop this buffer's recipe, its view now having the data; return its HOW."
  (prog1 (cdr romacs-desktop-view--recipe)
    (setq romacs-desktop-view--recipe nil)))

(defun romacs-desktop-view-refill ()
  "Fill this buffer from its recipe if it has one; return whether it did.
A failure is explained in the buffer, which keeps its recipe."
  (when (and romacs-desktop-view--recipe (not romacs-desktop-view--filling))
    (romacs-desktop-view--disarm)
    (condition-case err
        (let ((romacs-desktop-view--filling t))
          (funcall (romacs-desktop-view--of-mode :fill)
                   (car romacs-desktop-view--recipe) (cdr romacs-desktop-view--recipe)))
      (error (romacs-desktop-view-explain (error-message-string err))))
    t))

(defun romacs-desktop-view-explain (text)
  "Show TEXT, why this view has nothing to show, and the key that retries."
  (let ((inhibit-read-only t))
    (erase-buffer)
    (insert text (if (string-suffix-p "." text) "\n" ".\n")
            (substitute-command-keys
             (format "\\[%s] tries again." (romacs-desktop-view--of-mode :refresh))))
    (set-buffer-modified-p nil)
    (goto-char (point-min))))

(defun romacs-desktop-view-goto (position)
  "Move to POSITION here and in every window that shows this buffer."
  (goto-char position)
  (dolist (window (get-buffer-window-list nil nil t)) (set-window-point window position)))

;;;; Saving

(defun romacs-desktop-view--plain-p (data)
  "Whether DATA is lists of symbols, numbers and strings, none secret."
  (while (and (consp data) (romacs-desktop-view--plain-p (car data)))
    (setq data (cdr data)))
  (if (stringp data)
      (not (text-property-not-all 0 (length data) 'romacs-secret nil data))
    (or (symbolp data) (numberp data))))

(defun romacs-desktop-view--stripped (data)
  "DATA, which is plain, its strings without text properties."
  (cond ((stringp data) (substring-no-properties data))
        ((proper-list-p data) (mapcar #'romacs-desktop-view--stripped data))
        ((consp data) (cons (romacs-desktop-view--stripped (car data))
                            (romacs-desktop-view--stripped (cdr data))))
        (t data)))

(defun romacs-desktop-view--current ()
  "This buffer's recipe: the one it still waits on, else its live state's,
asked for with point where a window that shows it has it."
  (or romacs-desktop-view--recipe
      (save-excursion
        (when-let* ((window (get-buffer-window nil t))) (goto-char (window-point window)))
        (funcall (romacs-desktop-view--of-mode :save)))))

(defun romacs-desktop-view-save (_dirname)
  "This buffer's recipe as `desktop-save-buffer' saves it, or nil when it
has none or holds what may not be written."
  (when-let* (((get major-mode 'romacs-desktop-view))
              ((not (warm-restart-kept-out-reason)))
              (recipe (romacs-desktop-view--current))
              ((romacs-desktop-view--plain-p recipe)))
    (romacs-desktop-view--stripped recipe)))

;;;; Restoring

(defun romacs-desktop-view--live (name mode what)
  "The live buffer NAME if it is a MODE view of WHAT."
  (when-let* ((buffer (get-buffer name))
              ((eq (buffer-local-value 'major-mode buffer) mode))
              ((equal (car (with-current-buffer buffer (romacs-desktop-view--current))) what)))
    buffer))

(defun romacs-desktop-view--make (name mode recipe)
  "A buffer NAME in MODE that fills from RECIPE when first shown."
  (let ((buffer (generate-new-buffer name)))
    (with-current-buffer buffer
      (funcall mode)
      (let ((inhibit-read-only t))
        (insert "Restored.  This view is read when it is first shown."))
      (set-buffer-modified-p nil)
      (setq romacs-desktop-view--recipe recipe)
      (romacs-desktop-view-when-shown #'romacs-desktop-view-refill))
    buffer))

(defun romacs-desktop-view-restore (_file name recipe)
  "Bring back the view NAME from RECIPE, asking for nothing until it is shown.
Decline a buffer that saved no recipe."
  (if (consp recipe)
      (or (romacs-desktop-view--live name desktop-buffer-major-mode (car recipe))
          (romacs-desktop-view--make name desktop-buffer-major-mode recipe))
    (when (eq (bound-and-true-p warm-restart-handler-skipped) 'armed)
      (setq warm-restart-handler-skipped t))
    nil))

(provide 'romacs-desktop-view)
;;; romacs-desktop-view.el ends here
