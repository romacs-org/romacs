;;; romacs-view-keys.el --- A view's keys in its pane header  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Show live key bindings in the pane header for commands registered by
;; romacs-mode-menu.el.  Keep any buffer-local header-line-format, even
;; nil, and leave a non-nil default in place.

;;; Code:

(require 'cl-lib)
(require 'romacs-menu-registry)
(require 'romacs-key-hint)
(require 'seq)

(defvar romacs-view-keys--modes (romacs-menu-registry-make)
  "Registry of major modes' header hints, (KEYS . MENU).
KEYS come most important first.  MENU opens the mode's menu, or is nil for
`romacs-view-keys-menu'.")

(defvar-local romacs-view-keys--generation nil
  "The key bindings that the columns' hints were made for, or nil for none.")

(defvar romacs-view-keys-menu)

(defun romacs-view-keys-register (mode keys &optional menu)
  "Show KEYS in MODE's pane header, followed by the key for MENU.
Pass a MENU command if MODE has its own way to open the menu.
KEYS are command and label pairs as in `romacs-key-hints'.  A derived
mode inherits the nearest registration unless it sets its own header."
  (romacs-view-keys--put (car romacs-view-keys--modes) mode keys menu))

(defun romacs-view-keys-register-default (mode keys &optional menu)
  "Show KEYS in MODE's pane header unless other keys are registered for MODE.
For Romacs's own views; KEYS and MENU are as in `romacs-view-keys-register',
which wins whichever comes first."
  (romacs-view-keys--put (cdr romacs-view-keys--modes) mode keys menu))

(defun romacs-view-keys--put (table mode keys menu)
  "Put KEYS and MENU for MODE in TABLE, for its open views too."
  (puthash mode (cons keys menu) table)
  (dolist (buffer (buffer-list))
    (when (provided-mode-derived-p (buffer-local-value 'major-mode buffer) mode)
      (with-current-buffer buffer
        (setq romacs-view-keys--generation nil)
        (romacs-view-keys--setup)
        (force-mode-line-update)))))

(defun romacs-view-keys--current ()
  "Return this view's hints, the menu's last."
  (when-let* ((hints (romacs-menu-registry-find romacs-view-keys--modes (derived-mode-all-parents major-mode))))
    (append (car hints) (if (cdr hints) (list (cons (cdr hints) "keys")) (or romacs-view-keys-menu '(nil))))))

(defun romacs-view-keys-binding (command)
  "Return the key description for COMMAND if advertised in this view's header."
  (when-let* ((entry (assq command (romacs-view-keys--current)))
              (key (romacs-key-hint-key command)))
    (key-description key)))

(defun romacs-view-keys-hints (keys room &optional face)
  "Fit KEYS as in `romacs-key-hints' in ROOM columns, labels in FACE.
Reserve the last key for the menu, dropping other actions from the end.
The pane can shorten a prefix to make room for the marked menu key."
  (let* ((face (or face 'romacs-ui-muted))
         (menu (romacs-key-hints (last keys) face))
         (gap (propertize " · " 'face face))
         (limit (and room (- room (string-width menu) (if (equal menu "") 0 3))))
         (full (and (not (equal menu ""))
                    (gethash major-mode (car romacs-mode-menu--modes))
                    (current-local-map) (keymap-popup--meta (current-local-map) 'launcher)))
         (actions (romacs-key-hints (append (butlast keys) (and full (list (cons full "full menu")))) face limit)))
    (string-join (delete "" (list actions (propertize menu 'romacs-pane-reserve t))) gap)))

;;;###autoload
(defun romacs-view-keys-after (prefix keys &optional all)
  "PREFIX, then those of KEYS that fit after it, the menu's the last to go.
For the local header of a view that says more than its keys, or whose keys
change with what it shows.  With ALL, leave fitting to the pane header.
Escape percent signs in the hints.  PREFIX is already header text."
  (let ((room (unless all
                (max 0 (- (window-width (unless (eq (window-buffer) (current-buffer)) (get-buffer-window)))
                          (string-width prefix))))))
    (concat prefix (romacs-key-hint-escape-percent
                    (romacs-view-keys-hints (append keys (or romacs-view-keys-menu '(nil))) room)))))

(defun romacs-view-keys-forms (prefixes keys &optional status)
  "Keep the first of KEYS beside the menu before adding any of PREFIXES.
PREFIXES are alternatives, shortest first.  Add the remaining keys
after the longest prefix.  Keep STATUS first, if given, even beside just
the menu key.  Each pane takes the widest form that fits."
  (let* ((main (romacs-view-keys-after "" (take 1 keys) t))
         (state (if status (concat status "  ") ""))
         (lead state)
         (line (concat " " lead main)))
    (when status
      (put-text-property 0 1 'romacs-header-narrower (romacs-view-keys-after (concat " " lead) nil t) line))
    (dolist (prefix (delete-dups (delq nil (copy-sequence prefixes))))
      (setq lead (concat state prefix "  ")
            line (concat (propertize " " 'romacs-header-narrower line) lead main)))
    (cl-loop for n from 2 to (length keys) do
             (setq line (concat (propertize " " 'romacs-header-narrower line)
                                (romacs-view-keys-after lead (take n keys) t))))
    line))

(defun romacs-view-keys-live-header (make inputs)
  "Set this buffer's header to MAKE's string of narrower forms.
Refresh when INPUTS or the active bindings change.  The renderer
chooses among forms before expanding :eval, so keep the string itself."
  (let ((shown (funcall make)) state)
    (setq-local header-line-format shown)
    (add-hook 'pre-redisplay-functions
              (lambda (&rest _)
                (when (eq header-line-format shown)
                  (let ((now (list (romacs-key-hint-generation) romacs-view-keys-menu (funcall inputs))))
                    (unless (equal now state)
                      (setq header-line-format (funcall make) shown header-line-format state now)))))
              nil t)))

(defvar compilation-locs)

(defun romacs-view-keys--build (keys)
  "Offer actions from KEYS that apply to the build so far."
  (let* ((proc (get-buffer-process (current-buffer)))
         (running (and proc (process-live-p proc)))
         (omit (unless (and (hash-table-p compilation-locs) (> (hash-table-count compilation-locs) 0))
                 '(compile-goto-error grep-change-to-grep-edit-mode))))
    (when running (push 'recompile omit))
    (let ((actions (if omit (seq-remove (lambda (key) (memq (car key) omit)) keys) keys)))
      (if running (cons '(kill-compilation . "stop") actions) actions))))

(defun romacs-view-keys--header ()
  ;; Wdired changes the mode and map in place.
  (when-let* ((keys (romacs-view-keys--current)))
    ;; The pane fits embedded hints beside the actual tab and process.
    (let* ((room (unless (zerop (window-header-line-height)) (window-width)))
           (actions (if (eq (caar keys) 'compile-goto-error) (romacs-view-keys--build keys) keys))
           (hints (romacs-view-keys-hints actions room)))
      (unless (equal hints "")
        (romacs-key-hint-escape-percent hints)))))

;; A column line stays below the tab.  Give the renderer one segment
;; per hint so two windows can keep different subsets of the same keys.
(defvar-local romacs-view-keys-first nil "Primary action beside a column header.")
(defvar-local romacs-view-keys-second nil "Second action beside a column header.")
(defvar-local romacs-view-keys-third nil "Remaining actions beside a column header.")
(defvar-local romacs-view-keys-help nil "Menu key beside a column header.")

(defun romacs-view-keys--columns (&rest _)
  "Refresh a column view's pane segments when its bindings change."
  (let ((generation (romacs-key-hint-generation)))
    (unless (eql generation romacs-view-keys--generation)
      (let* ((keys (romacs-view-keys--current))
             (menu (romacs-key-hints (last keys) 'romacs-ui-muted))
             (dot (unless (equal menu "") (propertize " ·" 'face 'romacs-ui-muted)))
             (hints (cl-loop for spec in (butlast keys)
                             for text = (romacs-key-hints (list spec) 'romacs-ui-muted)
                             unless (equal text "") collect text)))
        (setq romacs-view-keys--generation generation
              romacs-view-keys-first (when hints (concat "  " (pop hints) dot))
              romacs-view-keys-second (when hints (concat " " (pop hints) dot))
              romacs-view-keys-third (when hints (concat " " (string-join hints (concat dot " ")) dot))
              romacs-view-keys-help (unless (equal menu "") (concat " " menu)))))))

(defun romacs-view-keys--setup ()
  (when (romacs-view-keys--current)
    (cond
     ((and (boundp 'romacs-pane-header-column-modes)
           (apply #'derived-mode-p romacs-pane-header-column-modes))
      (add-hook 'pre-redisplay-functions #'romacs-view-keys--columns nil t))
     ((not (or (local-variable-p 'header-line-format) (default-value 'header-line-format)))
      (setq-local header-line-format '(:eval (romacs-view-keys--header)))))))

(add-hook 'after-change-major-mode-hook #'romacs-view-keys--setup)

(declare-function romacs-list-highlight "romacs-list-select" ())

(defun romacs-view-keys--next-error ()
  ;; From a source window the list gets no post-command hook.
  (when (and (buffer-live-p next-error-last-buffer)
             (fboundp 'romacs-list-highlight))
    (with-current-buffer next-error-last-buffer
      (romacs-list-highlight))))

(add-hook 'next-error-hook #'romacs-view-keys--next-error)

(provide 'romacs-view-keys)
;;; romacs-view-keys.el ends here
