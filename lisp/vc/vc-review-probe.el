;;; vc-review-probe.el --- Ask the state of a repository's worktrees, a few at once  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; What the views of a repository's worktrees, `vc-review' and
;; `vc-status', share: the trunk the user names, and a queue asking
;; worktrees their state, `vc-review-probe-limit' at once.
;;
;; A probe is (dirty PATH), whether worktree PATH has uncommitted changes,
;; or (counts PATH REV), a detached head's commits ahead of and behind the
;; trunk.  A view picks the probes and keeps the answers.  Each refresh
;; stops its queue and makes another: a stopped one answers nothing more.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'vc)

;;;###autoload
(put 'vc-review-trunk 'safe-local-variable #'stringp)
(defcustom vc-review-trunk nil
  "The branch work is reviewed against, or nil to find it: the one the
origin's HEAD names, else main, else master.  A directory may set it in
its .dir-locals.el."
  :type '(choice (const :tag "Find it" nil) string)
  :group 'vc-review)

(defcustom vc-review-probe-limit 8
  "How many queries of worktrees' states a view runs at once, at least one."
  :type 'natnum
  :group 'vc-review)

(defun vc-review-probe--dir-trunk (directory)
  "The `vc-review-trunk' DIRECTORY's directory-local variables set, or nil."
  (with-temp-buffer
    (setq default-directory (file-name-as-directory directory))
    (hack-dir-local-variables-non-file-buffer)
    (and (local-variable-p 'vc-review-trunk) vc-review-trunk)))

(defun vc-review-named-trunk (&rest directories)
  "The trunk the user names: the first DIRECTORIES' directory-local
variables set, else the option `vc-review-trunk'; nil to find it."
  (or (seq-some #'vc-review-probe--dir-trunk directories)
      (default-value 'vc-review-trunk)))

(defun vc-review-cancel (handle)
  "Stop HANDLE, what a backend call returned: a process, a function
stopping it, or a list of them."
  (dolist (item (ensure-list handle))
    (cond ((functionp item) (funcall item))
          ((and (processp item) (process-live-p item)) (delete-process item)))))

;;;; The queue

(cl-defstruct (vc-review-probe-queue
               (:constructor vc-review-probe-queue-make
                             (backend root trunk learnt &optional wanted dropped
                                      &aux (buffer (current-buffer))))
               (:copier nil))
  "Probes of BACKEND's repository ROOT against TRUNK for the view BUFFER.
LEARNT is called there with a worktree and the properties its probe
answered.  WANTED, unless nil, gives the worktrees still worth asking; a
waiting probe of another goes to DROPPED instead of running."
  backend root trunk learnt wanted dropped buffer
  waiting (running 0) handles stopped)

(defun vc-review-probe-busy-p (queue)
  "Whether QUEUE, or nil, has probes running or waiting."
  (and queue (or (> (vc-review-probe-queue-running queue) 0) (vc-review-probe-queue-waiting queue)) t))

(defun vc-review-probe-stop (queue)
  "Stop QUEUE, unless nil, for good: its processes die and no answer comes."
  (when queue
    (setf (vc-review-probe-queue-stopped queue) t
          (vc-review-probe-queue-waiting queue) nil
          (vc-review-probe-queue-running queue) 0)
    (mapc #'vc-review-cancel (vc-review-probe-queue-handles queue))
    (setf (vc-review-probe-queue-handles queue) nil)))

(defun vc-review-probes-of (row &optional known)
  "The probes ROW, a worktree's, needs beyond KNOWN, what its probes
learnt or wait on: its state, and a detached head's counts."
  (append (unless (plist-member known :dirty) (list (list 'dirty (plist-get row :path))))
          (and (not (plist-get row :branch)) (plist-get row :head) (not (plist-member known :counts))
               (list (list 'counts (plist-get row :path) (plist-get row :head))))))

(defun vc-review-probe-add (queue probes)
  "Run PROBES after those waiting in QUEUE, as its limit allows."
  (setf (vc-review-probe-queue-waiting queue) (append (vc-review-probe-queue-waiting queue) probes))
  (vc-review-probe--pump queue))

(defun vc-review-probe--pump (queue)
  "Start QUEUE's waiting probes, `vc-review-probe-limit' running at once."
  (let ((wanted 'unasked) (function (vc-review-probe-queue-wanted queue)))
    (while (and (vc-review-probe-queue-waiting queue)
                (< (vc-review-probe-queue-running queue) (max 1 vc-review-probe-limit)))
      (let ((probe (pop (vc-review-probe-queue-waiting queue))))
        (when (and function (eq wanted 'unasked)) (setq wanted (funcall function)))
        (if (or (not function) (member (nth 1 probe) wanted))
            (vc-review-probe--start queue probe)
          (funcall (vc-review-probe-queue-dropped queue) probe))))))

(defun vc-review-probe--ask (queue probe callback)
  "Call QUEUE's backend for PROBE's answer, given to CALLBACK."
  (let ((backend (vc-review-probe-queue-backend queue)) (root (vc-review-probe-queue-root queue)))
    (pcase probe
      (`(dirty ,path) (vc-call-backend backend 'review-dirty root path callback))
      (`(counts ,_ ,rev)
       (vc-call-backend backend 'review-counts root (vc-review-probe-queue-trunk queue) rev callback)))))

(defun vc-review-probe--learnt (probe answer)
  "The properties PROBE's ANSWER gives its worktree."
  (if (eq (car probe) 'dirty)
      (list :dirty (or answer 'clean))
    (list :ahead (plist-get answer :ahead) :behind (plist-get answer :behind) :counts 'done)))

(defun vc-review-probe--start (queue probe)
  "Run PROBE of QUEUE; its answer makes room for the next.  One that
cannot start answers what a backend that cannot tell does."
  (let* ((starting t) (landed nil)
         (land (lambda (answer)
                 (unless (or landed (vc-review-probe-queue-stopped queue)
                             (not (buffer-live-p (vc-review-probe-queue-buffer queue))))
                   (setq landed t)
                   (with-current-buffer (vc-review-probe-queue-buffer queue)
                     (cl-decf (vc-review-probe-queue-running queue))
                     (funcall (vc-review-probe-queue-learnt queue) (nth 1 probe) (vc-review-probe--learnt probe answer))
                     ;; Answered at once, the pump starting it goes on itself.
                     (unless starting (vc-review-probe--pump queue))))))
         (unknown (and (eq (car probe) 'dirty) 'unknown)))
    (cl-incf (vc-review-probe-queue-running queue))
    (condition-case nil
        (push (vc-review-probe--ask queue probe land) (vc-review-probe-queue-handles queue))
      (error (funcall land unknown))
      ;; The quit unwinds the pump: the others must not wait for it.
      (quit (setq starting nil)
            (funcall land unknown)
            (signal 'quit nil)))
    (setq starting nil)))

(provide 'vc-review-probe)
;;; vc-review-probe.el ends here
