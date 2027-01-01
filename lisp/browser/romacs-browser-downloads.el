;;; romacs-browser-downloads.el --- The browser's downloads  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Where a page's download goes, and what became of it.  A download is
;; saved under a fresh name in `romacs-browser-download-directory', or
;; where the user says on private pages or when prompting is enabled.  A
;; name given to a download stays taken until it ends, so two at once
;; never share a file.  `romacs-browser-downloads' holds the session's
;; downloads, newest first; the echo area says when one starts and ends,
;; and a browser buffer's mode line shows the running ones' progress,
;; which are a table of their own: a long history costs it nothing.
;; Commands cancel one, visit a finished one, or show one in Dired.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'romacs-browser)
(require 'romacs-browser-questions)

(defcustom romacs-browser-download-directory "~/Downloads/"
  "Directory the browser saves downloads in, made when missing."
  :type 'directory
  :group 'romacs-browser)

(defcustom romacs-browser-download-prompt nil
  "Non-nil means ask where to save each download.
Nil saves regular downloads in `romacs-browser-download-directory'
under the name the site suggests, made unique.  Private pages always ask."
  :type 'boolean
  :group 'romacs-browser)

(defface romacs-browser-downloads-progress
  '((t :inherit shadow))
  "Face of a download's progress in the mode line and the echo area."
  :group 'romacs-browser)

(defface romacs-browser-downloads-done
  '((t :inherit success))
  "Face of a download that completed."
  :group 'romacs-browser)

(defface romacs-browser-downloads-failed
  '((t :inherit error))
  "Face of a download that was canceled or interrupted."
  :group 'romacs-browser)

(defvar romacs-browser-downloads nil
  "The session's downloads, newest first.
Each is a `download' event's plist with :page added: (:download ID
:status STATUS :url URL :path PATH :received N :total N :speed N :page
PAGE), STATUS one of `progress', `paused', `complete', `canceled' or
`interrupted', :total -1 when unknown.  A download's later changes
update its plist in place.  Private downloads have an empty source URL.")

(defvar romacs-browser-downloads--by-id (make-hash-table)
  "The plists of `romacs-browser-downloads' by their :download.")

(defvar romacs-browser-downloads--live (make-hash-table)
  "What is known of each download that has not ended, by its :download: a
plist of :file, the file given to it, :quiet, whether the echo area does
not tell it, :order and :record once it has started, and :cancel for
downloads managed outside the browser helper.")

(defvar romacs-browser-downloads--order 0
  "Serial number of the latest download to start, across all owners.")

(defvar romacs-browser-downloads--external-id 0
  "Last ID assigned outside the browser helper's unsigned ID space.")

(defun romacs-browser-downloads--next-external-id ()
  "Allocate a download ID outside the browser helper's unsigned ID space."
  (cl-decf romacs-browser-downloads--external-id))

(defun romacs-browser-downloads--note (id key value)
  "Note VALUE as KEY of ID unless it ended before its question was answered."
  (unless (romacs-browser-downloads--ended-p (gethash id romacs-browser-downloads--by-id))
    (puthash id (plist-put (gethash id romacs-browser-downloads--live) key value)
             romacs-browser-downloads--live)))

(defun romacs-browser-downloads--taken-p (file)
  "Whether FILE exists or is given to a live download."
  (or (file-exists-p file)
      (file-symlink-p file)
      (cl-loop for live being the hash-values of romacs-browser-downloads--live
               thereis (equal (plist-get live :file) file))))

(defun romacs-browser-downloads--fresh-name (dir name)
  "A file named NAME in DIR that neither exists nor is given to a download
yet: NAME, else NAME with \" (N)\" before its extension, N counting
from 1."
  (let* ((name (if (string-empty-p (or name "")) "download" (file-name-nondirectory name)))
         (base (file-name-sans-extension name))
         (ext (file-name-extension name t))
         (file (expand-file-name name dir))
         (n 0))
    (while (romacs-browser-downloads--taken-p file)
      (setq n (1+ n)
            file (expand-file-name (format "%s (%d)%s" base n ext) dir)))
    file))

(defun romacs-browser-downloads--read-file (plist dir default)
  "Read the file to save the download PLIST asks about, from DIR offering
DEFAULT; an existing or already-reserved file only if the user says to
replace it."
  (let ((prompt (format "Save %s as: " (plist-get plist :name)))
        (suggestion (minibuffer-maybe-quote-filename default))
        (initial (file-name-nondirectory default))
        file)
    (while (not file)
      (let ((chosen (expand-file-name (read-file-name prompt dir suggestion nil initial))))
        (when (or (not (romacs-browser-downloads--taken-p chosen))
                  (if (plist-get plist :exclusive)
                      (user-error "Choose an unused download name")
                    (y-or-n-p (romacs-icons-question 'delete (format "%s exists; replace it? " (abbreviate-file-name chosen))))))
          (setq file chosen))))
    file))

(defun romacs-browser-downloads-quietly (id)
  "Have download ID's start and end not said in the echo area: one a
program asked for, which tells it itself."
  (romacs-browser-downloads--note id :quiet t))

(defun romacs-browser-downloads-release (id)
  "Download ID has ended, or never starts: its file is free for others."
  (remhash id romacs-browser-downloads--live))

(defun romacs-browser-downloads--prompt-p (plist)
  "Whether the download question PLIST needs a destination from the user."
  (or (plist-get plist :private) romacs-browser-download-prompt))

;;;###autoload
(defun romacs-browser-downloads-destination (plist)
  "The file to save the download PLIST asks about (a `download' prompt's):
a fresh file for its :name in `romacs-browser-download-directory', made
when missing, or the file the user names on a private page or when
`romacs-browser-download-prompt' is set.  With :exclusive, refuse
existing or reserved prompt answers."
  (let* ((dir (file-name-as-directory (expand-file-name romacs-browser-download-directory)))
         (prompt (romacs-browser-downloads--prompt-p plist))
         (_ (unless prompt (make-directory dir t)))
         (fresh (romacs-browser-downloads--fresh-name dir (plist-get plist :name)))
         (file (if prompt
                   (romacs-browser-downloads--read-file plist dir fresh)
                 fresh)))
    (romacs-browser-downloads--note (plist-get plist :download) :file file)
    file))

(defun romacs-browser-downloads--percent (download)
  "DOWNLOAD's progress in percent, or nil when its size is unknown."
  (let ((total (plist-get download :total)))
    (and (natnump total) (> total 0) (/ (* 100 (plist-get download :received)) total))))

(defun romacs-browser-downloads--describe (download)
  "One line saying what DOWNLOAD is and where it stands, in its status's face."
  (let ((name (file-name-nondirectory (or (plist-get download :path) "")))
        (url (plist-get download :url))
        (status (plist-get download :status))
        (percent (romacs-browser-downloads--percent download)))
    (concat (cond ((not (string-empty-p name)) name)
                  ((string-empty-p (or url "")) "Download")
                  (t url))
            " "
            (pcase status
              ('complete (propertize "done" 'face 'romacs-browser-downloads-done))
              ((or 'canceled 'interrupted) (propertize (symbol-name status) 'face 'romacs-browser-downloads-failed))
              (_ (propertize (if percent (format "%d%%" percent) (file-size-human-readable (plist-get download :received)))
                             'face 'romacs-browser-downloads-progress))))))

;;;###autoload
(defun romacs-browser-downloads-update (page plist)
  "Record PAGE's download change PLIST, a `download' event's, in
`romacs-browser-downloads', and say when a download starts or ends."
  (pcase-let* ((id (plist-get plist :download))
               (known (gethash id romacs-browser-downloads--by-id))
               (quiet (plist-get (gethash id romacs-browser-downloads--live) :quiet))
               (`(,record ,action ,announce)
                (romacs-browser-downloads--plan page plist known (romacs-browser--private-page-p page) quiet))
               (download (romacs-browser-downloads--record id known record)))
    (if (eq action 'release)
        (romacs-browser-downloads-release id)
      (when (eq action 'start)
        (romacs-browser-downloads--note id :order (cl-incf romacs-browser-downloads--order)))
      (romacs-browser-downloads--note id :record download))
    (when announce
      (message "Download: %s" (romacs-browser-downloads--describe download)))
    (force-mode-line-update t)))

(defun romacs-browser-downloads--record (id known plist)
  "Download ID's record, KNOWN's plist updated in place to PLIST, else
PLIST made a new one, newest."
  (if (null known)
      (progn (push plist romacs-browser-downloads)
             (puthash id plist romacs-browser-downloads--by-id))
    (cl-loop for (key value) on plist by #'cddr do (plist-put known key value))
    known))

(defun romacs-browser-downloads-badge ()
  "The mode line's word of the running downloads: their count and the
newest one's progress, or the empty string when none runs."
  (let ((newest nil) (order 0) (count 0))
    (cl-loop for live being the hash-values of romacs-browser-downloads--live
             for download = (plist-get live :record)
             when download
             do (setq count (1+ count))
             (when (> (or (plist-get live :order) 0) order)
               (setq newest download order (plist-get live :order))))
    (if (null newest)
        ""
      (let ((percent (romacs-browser-downloads--percent newest)))
        (propertize (format " ↓%d%s" count (if percent (format " %d%%" percent) ""))
                    'face 'romacs-browser-downloads-progress)))))

(defun romacs-browser-downloads--read (prompt keep)
  "Read with PROMPT one of the downloads KEEP accepts, by its description;
its plist.  Signals a user error when there is none."
  (let* ((choices (mapcar (lambda (download)
                            (cons (format "%d %s" (plist-get download :download)
                                          (substring-no-properties (romacs-browser-downloads--describe download)))
                                  download))
                          (seq-filter keep romacs-browser-downloads))))
    (unless choices (user-error "No such download"))
    (cdr (assoc (completing-read prompt choices nil t nil nil (caar choices)) choices))))

;;;###autoload
(defun romacs-browser-download-cancel (download)
  "Cancel DOWNLOAD, read among the active ones."
  (interactive (list (romacs-browser-downloads--read "Cancel download: " (lambda (d) (not (romacs-browser-downloads--ended-p d))))))
  (let* ((id (plist-get download :download))
         (cancel (plist-get (gethash id romacs-browser-downloads--live) :cancel)))
    (cond (cancel (funcall cancel))
          ((< id 0) (user-error "Download already ended"))
          (t (romacs-browser-download-action id 'cancel)))))

;;;###autoload
(defun romacs-browser-download-open (download)
  "Visit DOWNLOAD's file, read among the completed downloads."
  (interactive (list (romacs-browser-downloads--read "Open download: " (lambda (d) (eq (plist-get d :status) 'complete)))))
  (find-file (plist-get download :path)))

;;;###autoload
(defun romacs-browser-download-dired (download)
  "Show DOWNLOAD's file in Dired, read among the downloads with a file."
  (interactive (list (romacs-browser-downloads--read "Show download: " (lambda (d) (not (string-empty-p (plist-get d :path)))))))
  (dired-jump nil (plist-get download :path)))

;;;###autoload
(defun romacs-browser-downloads-status ()
  "Say in the echo area how each of the session's downloads stands."
  (interactive)
  (message "%s" (if romacs-browser-downloads
                    (mapconcat #'romacs-browser-downloads--describe romacs-browser-downloads "\n")
                  "No downloads")))

(provide 'romacs-browser-downloads)
;;; romacs-browser-downloads.el ends here
