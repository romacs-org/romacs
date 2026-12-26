;;; romacs-agent-agy-subagents.el --- The ledger of Antigravity's subagents  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;; Purity: core

;;; Commentary:
;; Which subagents of an Antigravity session run, and which ended.  The
;; driver state keeps them as
;;   :subagents          the active ones, each (TOOL-ID CONV-ID TITLE PROMPT-ID);
;;   :retired-subagents  the completed ones, (TOOL-ID CONV-ID TITLE), which a
;;                       message to them starts again;
;;   :seen-subagents     the conversations of earlier ones, which the disk's
;;                       records are not to be matched to by title alone;
;;   :brain-stamp        what the disk was when they were last looked for.
;; TOOL-ID is the call that started one.  CONV-ID, its conversation, is nil
;; until the call's output or the disk names it.
;;
;; A change is a list of events: a handshake with the state it leaves, then
;; a task event for each subagent it moves.  `romacs-agent-agy-tools' reads
;; the calls that start and stop them, `romacs-agent-agy-brain' the disk.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defun romacs-agent--agy-non-blank (value)
  "Trimmed VALUE when it is a non-blank string, else nil."
  (when (stringp value)
    (let ((trimmed (string-trim value)))
      (unless (string-empty-p trimmed) trimmed))))

;;; Entries

(defun romacs-agent--agy-subagent-entry (subagents id)
  "Find SUBAGENTS entry (TOOL-ID CONV-ID TITLE PROMPT-ID) matching ID."
  (when (stringp id)
    (cl-find-if (lambda (entry) (or (equal (car entry) id) (equal (nth 1 entry) id)))
                subagents)))

(defun romacs-agent--agy-keep-seen (seen ids)
  "Return SEEN with non-nil string IDS added and deduped."
  (let ((next seen))
    (dolist (id ids next)
      (when (and (stringp id) (not (member id next)))
        (push id next)))))

(defun romacs-agent--agy-keep-retired (retired entries)
  "Return RETIRED with completed ENTRIES added and deduped by id."
  (let ((next retired))
    (dolist (entry entries next)
      (let ((tid (car entry)) (cid (nth 1 entry)) (title (nth 2 entry)))
        (setq next (cl-remove-if (lambda (r) (or (equal (car r) tid) (and cid (equal (nth 1 r) cid)))) next))
        (push (list tid cid title) next)))))

(defun romacs-agent--agy-merge-retired (retired active entries)
  "Add disk ENTRIES to RETIRED unless already tracked in ACTIVE or RETIRED."
  (let ((missing (cl-remove-if (lambda (e)
                                 (or (romacs-agent--agy-subagent-entry active (nth 1 e))
                                     (romacs-agent--agy-subagent-entry retired (nth 1 e))))
                               entries)))
    (if missing (romacs-agent--agy-keep-retired retired missing) retired)))

(defun romacs-agent--agy-match-subagents (subagents records &optional seen)
  "Match active SUBAGENTS entries to disk RECORDS as ((TOOL-ID . RECORD) ...).
SEEN lists retired conversation ids excluded from role-only fallback matching."
  (let ((claimed (make-hash-table :test #'equal))
        (matched nil)
        (unmatched nil))
    (dolist (entry subagents)
      (if-let* ((conv-id (nth 1 entry))
                (rec (cl-find conv-id records :key (lambda (r) (plist-get r :id)) :test #'equal)))
          (progn (puthash conv-id t claimed)
                 (push (cons (car entry) rec) matched))
        (unless (nth 1 entry) (push entry unmatched))))
    (let ((pool (cl-remove-if (lambda (r)
                                (let ((cid (plist-get r :id)))
                                  (or (gethash cid claimed) (member cid seen))))
                              records)))
      (dolist (entry unmatched)
        (let ((title (nth 2 entry)))
          (when (and (stringp title) (not (string-empty-p title))
                     (= 1 (cl-count title unmatched :key #'caddr :test #'equal)))
            (let ((hits (cl-remove-if-not (lambda (r) (equal (plist-get r :role) title)) pool)))
              (when (= (length hits) 1)
                (push (cons (car entry) (car hits)) matched)))))))
    (nreverse matched)))

;;; Changes

(defun romacs-agent--agy-end-subagents (state end-state &optional prompt-id existing-ids)
  "Task and state events ending active subagents in STATE with END-STATE.
When PROMPT-ID is non-nil, only entries launched in PROMPT-ID (or with no
recorded prompt id) are ended.  EXISTING-IDS are recorded into
`:seen-subagents' when no active entries remain."
  (when-let* ((subagents (plist-get state :subagents)))
    (let ((ending nil)
          (remaining nil))
      (dolist (entry subagents)
        (if (or (null prompt-id) (null (nth 3 entry)) (equal (nth 3 entry) prompt-id))
            (push entry ending)
          (push entry remaining)))
      (when ending
        (let* ((ending (nreverse ending))
               (remaining (nreverse remaining))
               (ended-ids (delq nil (mapcar #'cadr ending)))
               (seen (romacs-agent--agy-keep-seen
                      (plist-get state :seen-subagents)
                      (if remaining ended-ids (append existing-ids ended-ids))))
               (retired (if (eq end-state 'completed)
                            (romacs-agent--agy-keep-retired (plist-get state :retired-subagents) ending)
                          (plist-get state :retired-subagents))))
          (cons (list :type 'handshake
                      :state (list :subagents remaining :seen-subagents seen
                                   :retired-subagents retired :brain-stamp nil))
                (mapcar (lambda (entry)
                          (list :type 'task :id (car entry) :state end-state :subagent t))
                        ending)))))))

(defun romacs-agent--agy-subagent-kill (subagents ids &optional seen retired)
  "Task and state events stopping SUBAGENTS or dropping RETIRED matched by IDS."
  (when (vectorp ids)
    (let* ((targets (append ids nil))
           (stopped nil) (remaining nil)
           (next-retired (cl-remove-if (lambda (e)
                                         (or (member (car e) targets)
                                             (and (nth 1 e) (member (nth 1 e) targets))))
                                       retired)))
      (dolist (entry subagents)
        (if (or (member (car entry) targets) (and (nth 1 entry) (member (nth 1 entry) targets)))
            (push entry stopped)
          (push entry remaining)))
      (cond
       (stopped
        (let* ((stopped (nreverse stopped))
               (next-seen (romacs-agent--agy-keep-seen seen (delq nil (mapcar #'cadr stopped)))))
          (cons (list :type 'handshake
                      :state (list :subagents (nreverse remaining) :seen-subagents next-seen
                                   :retired-subagents next-retired :brain-stamp nil))
                (mapcar (lambda (entry) (list :type 'task :id (car entry) :state 'stopped :subagent t))
                        stopped))))
       ((not (equal next-retired retired))
        (list (list :type 'handshake :state (list :retired-subagents next-retired))))))))

(defun romacs-agent--agy-subagent-send-message (state input)
  "Task and state events after `send_message' with INPUT under STATE.
Updates an active subagent's activity, or revives a previously completed
subagent back into `:subagents'."
  (let* ((subagents (plist-get state :subagents))
         (retired (plist-get state :retired-subagents))
         (recipient (and (hash-table-p input) (romacs-agent--agy-non-blank (gethash "recipient" input))))
         (active (romacs-agent--agy-subagent-entry subagents recipient))
         (old (unless active (romacs-agent--agy-subagent-entry retired recipient))))
    (cond
     (active
      (list (list :type 'handshake :state '(:brain-stamp nil))
            (list :type 'task :id (car active) :state 'progress :subagent t :sent t :activity "Message sent")))
     (old
      (let* ((tid (car old)) (cid (nth 1 old)) (title (nth 2 old))
             (entry (list tid cid title (plist-get state :prompt)))
             (next (append subagents (list entry)))
             (seen (remove cid (plist-get state :seen-subagents))))
        (list (list :type 'handshake :state (list :subagents next :seen-subagents seen :brain-stamp nil))
              (list :type 'task :id tid :task tid :state 'started :subagent t :background t :title title)
              (list :type 'task :id tid :state 'progress :subagent t :sent t :activity "Message sent")))))))

(defun romacs-agent--agy-settle-subagents (state scan)
  "Return (EVENTS . NEXT-STATE) for brain SCAN against driver STATE."
  (let ((subagents (plist-get state :subagents)))
    (if (or (null scan) (null subagents))
        (cons nil state)
      (let* ((settled (plist-get scan :settled))
             (matched-ids (plist-get scan :matched-ids))
             (stamp (plist-get scan :brain-stamp))
             (done nil) (remaining nil) (changed nil))
        (dolist (entry subagents)
          (let ((cid (or (nth 1 entry) (cdr (assoc (car entry) matched-ids)))))
            (unless (equal cid (nth 1 entry)) (setq changed t))
            (if (assoc (car entry) settled)
                (push (list (car entry) cid (nth 2 entry) (nth 3 entry)) done)
              (push (list (car entry) cid (nth 2 entry) (nth 3 entry)) remaining))))
        (let* ((done (nreverse done))
               (remaining (nreverse remaining))
               (clear-bg (and (null remaining) (null (plist-get state :bg-tools)) (plist-get state :waiting-bg)))
               (seen (romacs-agent--agy-keep-seen
                      (plist-get state :seen-subagents) (delq nil (mapcar #'cadr done))))
               (done-completed (cl-remove-if-not (lambda (e) (eq (cdr (assoc (car e) settled)) 'completed)) done))
               (retired (if done-completed
                            (romacs-agent--agy-keep-retired (plist-get state :retired-subagents) done-completed)
                          (plist-get state :retired-subagents)))
               (patch (append (when (or done changed) (list :subagents remaining))
                              (when done (list :seen-subagents seen))
                              (when done-completed (list :retired-subagents retired))
                              (when clear-bg '(:waiting-bg nil))
                              (list :brain-stamp (and remaining stamp))))
               (next (copy-sequence state)))
          (cl-loop for (k v) on patch by #'cddr do (setq next (plist-put next k v)))
          (cons (cons (list :type 'handshake :state patch)
                      (mapcar (lambda (entry) (list :type 'task :id (car entry) :state (cdr (assoc (car entry) settled)) :subagent t))
                              done))
                next))))))

(provide 'romacs-agent-agy-subagents)
;;; romacs-agent-agy-subagents.el ends here
