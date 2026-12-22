;;; romacs-live-restart.el --- Live files across a restart  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A session's image names the live files it ran (`romacs-live--image-part').
;; After a restart the same build runs them again, before any buffer comes
;; back.  Another build is what its own files say, and a session that ended
;; by itself may have ended because of them: these are left out, and the
;; command that loads them is named.

;;; Code:

(require 'cl-lib)
(require 'romacs-live)

(defvar warm-restart-activate-functions)
(defvar warm-restart-part-left)

(defvar romacs-live-left nil
  "The ledger of the live files the last restore left out, as this session
runs another build than theirs or theirs ended by itself;
`romacs-live-reapply' loads them.")

;;;###autoload
(defun romacs-live--image-part ()
  "The ledger as a session image's part (`warm-restart-image-part-functions'),
which the successor takes (`romacs-live-restore-ledger')."
  (and (plist-get romacs-live-ledger :entries)
       (cons 'romacs-live-restore-ledger (copy-tree romacs-live-ledger))))

;;;###autoload
(add-hook 'warm-restart-image-part-functions #'romacs-live--image-part)

(defun romacs-live--same-build-p (build)
  "Non-nil when BUILD, a ledger's, is the one this session runs.
A build whose executable is not known, an older ledger's too, is not.
One without a build.json is known by its runtime root as well."
  (let ((ours (romacs-live-build)))
    (and (plist-get build :executable)
         (cl-every (lambda (key) (equal (plist-get build key) (plist-get ours key)))
                   (if (plist-get ours :commit) '(:executable :commit :tree :epoch)
                     '(:executable :commit :root :epoch))))))

(defun romacs-live--replay (ledger done)
  "Load LEDGER's files over this session, then call DONE.
A session with live files or an update of its own refuses: its patches
would run unrecorded."
  (when (or romacs-live--running (plist-get romacs-live-ledger :entries))
    (user-error "This session runs live files of its own: the others are not put back"))
  (romacs-live-start (list :kind 'ledger :ledger ledger)
                     (lambda (report)
                       (message "%s" (romacs-live-summary report))
                       (romacs-live--refresh-mode-line)
                       (funcall done))))

(defun romacs-live--left-message (report)
  "What REPORT, a restart's that left live files out, asks of the user, or
nil when the build has them all."
  (cl-flet ((paths (&rest whys)
              (mapconcat (lambda (d) (plist-get d :path))
                         (cl-remove-if-not (lambda (d) (memq (plist-get d :why) whys)) (plist-get report :dropped))
                         ", ")))
    (let ((left (paths 'left)) (changed (paths 'superseded 'partial 'lost)))
      (unless (equal (concat left changed) "")
        (concat (if (plist-get report :ended) "The last session ended by itself, so its live files are not loaded."
                  "This build is not the one these live files were loaded into, so it runs its own.")
                (unless (equal left "") (format "\n%s: M-x romacs-live-reapply loads them again." left))
                (unless (equal changed "")
                  (format "\n%s: M-x romacs-live-update loads them from their source (M-x romacs-live-ledger says why)."
                          changed)))))))

(defun romacs-live--leave (ledger)
  "Load nothing of LEDGER, another build's or that of a session that ended
by itself: report its files, keeping for `romacs-live-reapply' those this
build neither has nor changed."
  (let* ((survey (romacs-live--replay-survey ledger))
         (paths (mapcar (lambda (f) (plist-get f :path)) (plist-get survey :files)))
         (entries (cl-remove-if-not (lambda (e) (member (plist-get e :path) paths)) (plist-get ledger :entries))))
    (setq romacs-live-left (and entries (list :build (plist-get ledger :build) :entries entries))
          romacs-live-last-report (list :label (plist-get survey :label) :ended (bound-and-true-p warm-restart-part-left)
                                        :dropped (append (mapcar (lambda (path) (list :path path :why 'left)) paths)
                                                         (plist-get survey :dropped))))
    (if-let* ((text (romacs-live--left-message romacs-live-last-report)))
        ;; Once the windows are laid out, which would cover it.
        (add-hook 'warm-restart-activate-functions (lambda () (display-warning 'romacs-live text)))
      (message "%s" (romacs-live-summary romacs-live-last-report)))))

;;;###autoload
(defun romacs-live-restore-ledger (ledger done)
  "Take LEDGER, the live files of the session this one follows, from its
image (`romacs-live--image-part'), and call DONE before any buffer comes
back.  On the build they were loaded into they load again, but for a file
whose copy or base is gone; on another they are left out and named, with
the command that loads them (`romacs-live-reapply'), as they are after a
session that ended by itself (`warm-restart-part-left').  The report is
`romacs-live-ledger''s."
  (if (and (not (bound-and-true-p warm-restart-part-left)) (romacs-live--same-build-p (plist-get ledger :build)))
      (romacs-live--replay ledger done)
    (romacs-live--leave ledger)
    (funcall done)))

;;;###autoload
(defun romacs-live-reapply ()
  "Load the live files the last restore left out: this build is not theirs,
or their session ended by itself.  One this build has or changed since
stays out."
  (interactive)
  (unless romacs-live-left (user-error "The last restore left out no live files"))
  (romacs-live--replay romacs-live-left
                       (lambda ()
                         (unless (plist-get romacs-live-last-report :refusals) (setq romacs-live-left nil)))))

(provide 'romacs-live-restart)
;;; romacs-live-restart.el ends here
