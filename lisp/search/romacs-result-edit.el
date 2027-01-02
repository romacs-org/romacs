;;; romacs-result-edit.el --- Write back editable search rows  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; A protected prefix holds a (TEXT . MARKER) cell.  Updating the cell
;; stays outside undo: undoing the row is itself another source edit.
;; If the source and row undo the same edit independently, search again.
;; A different but identical line at the marker is indistinguishable, as when
;; the source changes before the first edit of an Xref row finds its lines.
;; A CR that ends a source line counts as its line ending.

;;; Code:

(require 'romacs-quantity)

(defvar-local romacs-result-edit--locate nil
  "Function returning the source marker from the start of a row.")

(defvar-local romacs-result-edit--own nil
  "Where the changed row's own prefix ends, nil outside a row.
The symbol `crossed' if the change reaches past the boundary of a row.")

(defun romacs-result-edit--start ()
  (next-single-property-change (pos-bol) 'occur-prefix nil (pos-eol)))

(defun romacs-result-edit--before (beg end)
  (setq romacs-result-edit--own
        (save-excursion
          (without-restriction
            (goto-char beg)
            (let ((row (get-text-property (pos-bol) 'romacs-result-row)))
              ;; Undo can temporarily restore discarded yank text, including its newlines.
              (cond ((and (not undo-in-progress) (> end (pos-eol))
                          (or row (text-property-not-all beg end 'romacs-result-row nil)))
                     'crossed)
                    (row (romacs-result-edit--start))))))))

(defun romacs-result-edit--text ()
  (buffer-substring-no-properties (romacs-result-edit--start) (pos-eol)))

(defun romacs-result-edit--rows (editing)
  "Protect row boundaries while EDITING.  On exit count unwritten rows."
  (with-silent-modifications
    (save-excursion
      (without-restriction
        (goto-char (point-min))
        (let ((pending 0))
          (while (< (point) (point-max))
            (let* ((end (pos-eol))
                   (prefix (get-text-property (point) 'occur-prefix))
                   (row (get-text-property (point) 'romacs-result-row)))
              (when prefix
                (cond ((and editing (not row))
                       (put-text-property (point) (1+ (point)) 'romacs-result-row
                                          (list (romacs-result-edit--text))))
                      ((and (not editing) row
                            (not (equal (car row) (romacs-result-edit--text))))
                       (cl-incf pending))))
              ;; Continuations have a target but no editable prefix.
              (when (and (< end (point-max))
                         (or prefix (get-text-property end 'occur-target)))
                (funcall (if editing #'add-text-properties #'remove-text-properties)
                         end (1+ end) '(read-only "Edit one result row at a time" rear-nonsticky t))))
            (forward-line))
          pending)))))

(defun romacs-result-edit-start (&optional locate)
  "Remember shown rows and write edits to the markers returned by LOCATE.
By default use the Occur target at the start of the row."
  (setq romacs-result-edit--locate (or locate #'occur-mode-find-occurrence))
  (romacs-result-edit--rows t)
  (add-hook 'before-change-functions #'romacs-result-edit--before nil t)
  (add-hook 'after-change-functions #'occur-after-change-function nil t))

(defun romacs-result-edit-finish (mode)
  "Stop editing and return a message for the switch back to MODE."
  (remove-hook 'before-change-functions #'romacs-result-edit--before t)
  (remove-hook 'after-change-functions #'occur-after-change-function t)
  (let ((count (romacs-result-edit--rows nil)))
    (concat "Switching to " mode " mode."
            (unless (zerop count)
              (format "  %s not written." (romacs-counted count "row"))))))

(defun romacs-result-edit--change (expected text actual read-only)
  "Return the text to write or a reason to refuse the edit."
  (cond (read-only 'read-only)
        ((equal expected actual) text)
        ;; Grep and Xref rows leave out the CR, which a file of mixed line endings keeps.
        ((equal (concat expected "\r") actual) (concat text "\r"))
        (t 'stale)))

(defun romacs-result-edit--replace (old new)
  ;; One splice preserves surrounding markers without a quadratic diff.
  (let* ((head (length (fill-common-string-prefix old new)))
         (tail (length (fill-common-string-prefix (reverse (substring old head))
                                                  (reverse (substring new head))))))
    (replace-region-contents (+ (pos-bol) head) (- (pos-eol) tail)
                             (substring new head (- (length new) tail)) 0)))

(defun romacs-result-edit--write (row text line column)
  (unless (and (cdr row) (marker-buffer (cdr row)))
    (setcdr row (funcall romacs-result-edit--locate)))
  (let ((buffer (marker-buffer (cdr row))))
    (unless buffer (error "Source buffer was killed"))
    (with-selected-window (or (get-buffer-window buffer)
                              (display-buffer buffer '(nil (inhibit-same-window . t)
                                                           (inhibit-switch-frame . t))))
      (unless (eq buffer (current-buffer)) (error "Cannot display source buffer"))
      (without-restriction
        (goto-char (cdr row))
        (recenter line)
        (let* ((actual (buffer-substring-no-properties (pos-bol) (pos-eol)))
               (change (romacs-result-edit--change (car row) text actual buffer-read-only))
               (inhibit-read-only nil))
          (pcase change
            ('read-only (message "Not written: the source buffer is read-only"))
            ('stale (message "Not written: the source line differs from this row"))
            (_ (unless (equal change actual) (romacs-result-edit--replace actual change))
               (setcar row text)
               (move-to-column column))))))))

(defun occur-after-change-function (beg end _length)
  "Write the row changed from BEG to END only over its last known text."
  ;; An escaping error would disable the hook for the remaining rows.
  (condition-case err
      (if (eq romacs-result-edit--own 'crossed)
          (message "Not written: edit one result row at a time")
        (save-excursion
          (without-restriction
            (goto-char beg)
            ;; A pasted row is text, here and on the next entry.
            (unless undo-in-progress
              (with-silent-modifications
                (add-text-properties
                 (min end (max beg (or romacs-result-edit--own beg))) end
                 '(romacs-result-row nil occur-prefix nil compilation-message nil))))
            (when-let* ((row (get-text-property (pos-bol) 'romacs-result-row)))
              (unless undo-in-progress
                (with-silent-modifications
                  (put-text-property beg end 'occur-target (get-text-property (pos-bol) 'occur-target)))
                ;; A multi-line yank into one row contributes its first line.
                (save-excursion
                  (when (search-forward "\n" end t)
                    (let ((inhibit-read-only t))
                      (delete-region (1- (point)) end)))))
              (beginning-of-line)
              (romacs-result-edit--write
               row (romacs-result-edit--text)
               (- (line-number-at-pos) (line-number-at-pos (window-start)))
               (- (romacs-result-edit--start) (point)))))))
    (error (message "Not written: %s" (error-message-string err)))
    ;; Let the caller stop once the hook has returned normally.
    (quit (message "Not written: quit") (setq quit-flag t))))

(provide 'romacs-result-edit)
;;; romacs-result-edit.el ends here
