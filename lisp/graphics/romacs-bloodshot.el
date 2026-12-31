;;; romacs-bloodshot.el --- Bloodshot video jobs  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Project and film commands share executable discovery, output staging
;; and JSON response handling here.  The video runner owns job lifetimes.

;;; Code:

(require 'romacs-video)

(defcustom romacs-bloodshot-program "bloodshot"
  "Name or absolute path of the Bloodshot command-line tool."
  :type 'string
  :group 'romacs-media)

(defun romacs-bloodshot--program ()
  (or (executable-find romacs-bloodshot-program)
      (user-error "Install Bloodshot or set romacs-bloodshot-program")))

(defun romacs-bloodshot--stage (job)
  "Reserve cleanup for JOB and return a new path Bloodshot can create."
  (let* ((output (plist-get job :output))
         (prefix (expand-file-name ".romacs-video-" (file-name-directory output)))
         (suffix (file-name-extension output t)))
    ;; Relative media must resolve from the project directory.  Renders
    ;; leave .motion-* files, so give each its own directory instead.
    (if (string-equal (downcase suffix) ".json")
        (let ((file (make-temp-file-internal prefix 0 suffix nil)))
          (push file (plist-get job :temporary))
          file)
      (let ((dir (file-name-as-directory (make-temp-file prefix t))))
        (push dir (plist-get job :temporary))
        (expand-file-name (concat "render" suffix) dir)))))

(defun romacs-bloodshot--json (data)
  "Decode Bloodshot's DATA as a plist, raising any reported error."
  (let ((reply (json-parse-string data :object-type 'plist :array-type 'array)))
    (unless (listp reply) (error "Expected a Bloodshot JSON object"))
    (when (eq (plist-get reply :ok) :false)
      (error "Bloodshot: %s" (or (plist-get reply :message) (plist-get reply :error) data)))
    reply))

(provide 'romacs-bloodshot)
;;; romacs-bloodshot.el ends here
