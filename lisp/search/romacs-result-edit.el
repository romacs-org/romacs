;;; romacs-result-edit.el --- Write back editable search rows  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; A protected prefix holds a (TEXT . MARKER) cell.  Updating the cell
;; stays outside undo: undoing the row is itself another source edit.
;; A different but identical line at the marker is indistinguishable.

;;; Code:

(require 'romacs-quantity)

(defvar-local romacs-result-edit--locate nil
  "Function returning the source marker from the start of a row.")

(defvar-local romacs-result-edit--decode nil
  "Function mapping displayed row text to source text.")

(defun romacs-result-edit--text ()
  (let* ((end (pos-eol))
         (start (next-single-property-change (pos-bol) 'occur-prefix nil end)))
    (funcall romacs-result-edit--decode (buffer-substring-no-properties start end))))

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

(defun romacs-result-edit-start (&optional locate decode)
  "Remember shown rows and write edits to the markers returned by LOCATE.
By default use the Occur target at the start of the row.
DECODE converts the text after the prefix to source text."
  (setq romacs-result-edit--decode (or decode #'identity))
  (setq romacs-result-edit--locate (or locate #'occur-mode-find-occurrence))
  (romacs-result-edit--rows t)
  (add-hook 'after-change-functions #'occur-after-change-function nil t))

(defun romacs-result-edit-finish (mode)
  "Stop editing and return a message for the switch back to MODE."
  (remove-hook 'after-change-functions #'occur-after-change-function t)
  (let ((count (romacs-result-edit--rows nil)))
    (concat "Switching to " mode " mode."
            (unless (zerop count)
              (format "  %s not written." (romacs-counted count "row"))))))

(defun romacs-result-edit--refusal (expected actual read-only)
  "Return why EXPECTED cannot be written over ACTUAL, or nil to proceed."
  (cond (read-only "the source buffer is read-only")
        ((not (equal expected actual)) "the source line has changed")))

(defun romacs-result-edit--write (row text line)
  (let* ((marker (or (cdr row) (setcdr row (funcall romacs-result-edit--locate))))
         (buffer (marker-buffer marker)))
    (unless buffer (error "Source buffer was killed"))
    (with-selected-window (or (get-buffer-window buffer)
                              (display-buffer buffer '(nil (inhibit-same-window . t)
                                                           (inhibit-switch-frame . t))))
      (unless (eq buffer (current-buffer)) (error "Cannot display source buffer"))
      (without-restriction
        (goto-char marker)
        (recenter line)
        (let* ((actual (buffer-substring-no-properties (pos-bol) (pos-eol)))
               (reason (romacs-result-edit--refusal (car row) actual buffer-read-only))
               (inhibit-read-only nil))
          (if reason
              (message "Not written: %s" reason)
            ;; A later replacement run may hit protected text.
            (atomic-change-group
              (replace-region-contents (pos-bol) (pos-eol) text))
            (setcar row text)))))))

(defun occur-after-change-function (beg end _length)
  "Write the row changed from BEG to END only over its last known text."
  ;; An escaping error would disable the hook for the remaining rows.
  (condition-case err
      (save-excursion
        (without-restriction
          (goto-char beg)
          (when-let* ((row (get-text-property (pos-bol) 'romacs-result-row)))
            (unless undo-in-progress
              (when-let* ((targets (get-text-property (pos-bol) 'occur-target)))
                (put-text-property beg end 'occur-target targets))
              ;; A multi-line yank into one row contributes its first line.
              (save-excursion
                (when (search-forward "\n" end t)
                  (delete-region (1- (point)) end))))
            (beginning-of-line)
            (romacs-result-edit--write row (romacs-result-edit--text)
                                       (- (line-number-at-pos)
                                          (line-number-at-pos (window-start)))))))
    (error (message "Not written: %s" (error-message-string err)))))

(provide 'romacs-result-edit)
;;; romacs-result-edit.el ends here
