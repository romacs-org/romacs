;;; romacs-dired-media.el --- Play a Dired selection  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Keep Dired's view command as the fallback for non-media selections.

;;; Code:

(require 'dired)
(require 'romacs-media)

;;;###autoload
(defun romacs-dired-view-or-play (&optional directory)
  "Play marked local media in listing order, or view the entry at point.
With no marks, play media in the directory at point if it has any.
With prefix DIRECTORY, play the current directory, ignoring marks.
Directory playback is nonrecursive and sorted by file name."
  (interactive "P" dired-mode)
  (let* ((marked (unless directory (dired-get-marked-files nil 'marked)))
         (entry (unless marked (if directory (dired-current-directory)
                                (dired-get-file-for-visit))))
         (files (cond
                 (marked marked)
                 ((file-remote-p entry) nil)
                 ((file-directory-p entry) (directory-files entry t))
                 (t (list entry)))))
    (or (romacs-media-play-files files)
        (if directory (user-error "No playable local media in this directory")
          (dired-view-file)))))

(provide 'romacs-dired-media)
;;; romacs-dired-media.el ends here
