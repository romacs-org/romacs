;;; romacs-agent-log-rest.el --- Draw a long live turn behind its chat  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A live turn can hold tens of thousands of records.  Its chat shows the
;; last of them at once (romacs-agent-log-fill.el), and this draws the
;; whole transcript meanwhile: in a page, a chat buffer nobody sees, from
;; one snapshot of its host's ring, a few milliseconds at a time, giving
;; way to input.  What the chat draws of its own while that goes on is
;; noted and drawn in the page last.  The page's text and state then take
;; the place of the chat's in one step, so nothing is drawn twice and the
;; chat is never empty.  A host too busy to send its ring is asked again.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-agent-log-core)
(require 'romacs-agent-log-faces)
(require 'romacs-agent-log-tables)
(require 'romacs-agent-log-source)

(declare-function romacs-agent--request-ring "romacs-agent-journal" (session query then))

(defconst romacs-agent-log-rest-seconds 0.01
  "The longest the page is drawn before the editor's other work, but for
the record under way.")

(defconst romacs-agent-log-rest-gap 0.005
  "The seconds left to the editor's other work between two such spells.")

(defconst romacs-agent-log-rest-wait 0.25
  "How often, in seconds, a page all drawn looks whether its chat can take
it (`romacs-agent-log-rest--held-p').")

(defconst romacs-agent-log-rest-retry 1.0
  "The seconds until a host that sent no snapshot is asked again.")

(defconst romacs-agent-log-rest-tries 3
  "How often a host is asked for a snapshot, but for while it replays its
records to this editor and answers nothing else.")

(cl-defstruct (romacs-agent-log-rest (:constructor romacs-agent-log-rest--make) (:copier nil))
  "A transcript being drawn behind its chat."
  (session nil :documentation "The chat's session.")
  (chat nil :documentation "The chat's buffer.")
  (anchor nil :documentation "What a position in the chat is kept by as
the page takes its place (`romacs-agent-log--save-windows').")
  (process nil :documentation "Reads the snapshot from the host.")
  (upto 0 :documentation "The seq the snapshot is to reach.")
  (tries 0 :documentation "How often the host sent no such snapshot.")
  (timer nil :documentation "Draws the next spell.")
  (page nil :documentation "The buffer drawn in, nil before the first spell.")
  (meta nil :documentation "The snapshot's meta.")
  (next nil :documentation "Gives the snapshot's next record; nil once all are drawn.")
  (replay nil :documentation "Draws a record in the page.")
  (since (list nil) :documentation "After its head, what the chat drew
since, the oldest first: events, and prompts drawn as sent,
\(ahead ID TEXT STEER).")
  (drawn nil :documentation "The last cell of `since' whose item the page
has, the head at first.")
  (last nil :documentation "The last cell of `since'."))

(defconst romacs-agent-log-rest--state
  '(romacs-agent-log--blocks romacs-agent-log--subagents romacs-agent-log--subagent-msgs
    romacs-agent-log--current romacs-agent-log--early romacs-agent-log--stream romacs-agent-log--root-kind
    romacs-agent-log--asks romacs-agent-log--ended-asks romacs-agent-log--attributed
    romacs-agent-log--prompts romacs-agent-log--drawn-ahead romacs-agent-log--offered
    romacs-agent-log--seq romacs-agent-log--selections romacs-agent-log--from
    romacs-agent-log--earlier-segments romacs-agent-log-turns--rollbacks
    romacs-agent-log-faces--current romacs-agent-log-faces--end romacs-agent-log-faces--whole
    romacs-agent-log-faces--failed)
  "What a chat knows of the transcript it drew: the page's becomes the
chat's with its text.  Its harness transcript's handle goes apart.")

;;; Start and end

(defun romacs-agent-log-rest-start (session anchor)
  "Draw SESSION's whole transcript behind the current chat, which it
replaces once drawn, positions kept by ANCHOR.  Return nil when no live
ring host has it."
  (let* ((before romacs-agent-log--filling)
         (since (if before (romacs-agent-log-rest-since before) (list nil)))
         (rest (romacs-agent-log-rest--make :session session :chat (current-buffer) :anchor anchor
                                            :since since :drawn since :last (last since))))
    (romacs-agent-log-rest-cancel)
    (when (romacs-agent-log-rest--ask rest)
      (add-hook 'kill-buffer-hook #'romacs-agent-log-rest-cancel nil t)
      (add-hook 'change-major-mode-hook #'romacs-agent-log-rest-cancel nil t)
      (setq romacs-agent-log--filling rest))))

(defun romacs-agent-log-rest--ask (rest)
  "Ask REST's host for its snapshot; nil when there is no such host."
  (setf (romacs-agent-log-rest-process rest)
        (romacs-agent--request-ring (romacs-agent-log-rest-session rest) nil
                                    (lambda (snap) (romacs-agent-log-rest--arrived rest snap)))))

(defun romacs-agent-log-rest-reach (rest last)
  "REST's chat missed records up to seq LAST: its snapshot is to hold them,
a new one if need be."
  (setf (romacs-agent-log-rest-upto rest) (max last (romacs-agent-log-rest-upto rest)))
  (when-let* ((meta (romacs-agent-log-rest-meta rest))
              ((< (gethash "seq" meta 0) last)))
    (with-current-buffer (romacs-agent-log-rest-chat rest)
      (if-let* ((again (romacs-agent-log-rest-start (romacs-agent-log-rest-session rest) (romacs-agent-log-rest-anchor rest))))
          (setf (romacs-agent-log-rest-upto again) last)
        (romacs-agent-log--begin-at 'filling)))))

(defun romacs-agent-log-rest--release (rest)
  "Let go of what REST holds: its host, its timer and its page."
  (when-let* ((process (romacs-agent-log-rest-process rest))) (delete-process process))
  (when-let* ((timer (romacs-agent-log-rest-timer rest))) (cancel-timer timer))
  (when (buffer-live-p (romacs-agent-log-rest-page rest)) (kill-buffer (romacs-agent-log-rest-page rest))))

(defun romacs-agent-log-rest-cancel ()
  "Draw no more behind the current chat."
  (when-let* ((rest romacs-agent-log--filling))
    (setq romacs-agent-log--filling nil)
    (romacs-agent-log-rest--release rest)))

(defun romacs-agent-log-rest--live-p (rest)
  "Whether REST's chat still waits for it."
  (let ((chat (romacs-agent-log-rest-chat rest)))
    (and (buffer-live-p chat) (eq rest (buffer-local-value 'romacs-agent-log--filling chat)))))

(defun romacs-agent-log-rest--fail (rest why)
  "REST ends for WHY; its chat keeps what it shows, which may lack records
anywhere, and `romacs-agent-log-earlier' draws them all again."
  (with-current-buffer (romacs-agent-log-rest-chat rest)
    (romacs-agent-log-rest-cancel)
    (romacs-agent-log--begin-at 'filling))
  (message "The rest of the chat was not drawn: %s" why))

;;; Drawing

(defun romacs-agent-log-rest--schedule (rest seconds)
  "Go on with REST in SECONDS."
  (setf (romacs-agent-log-rest-timer rest) (run-at-time seconds nil #'romacs-agent-log-rest--spell rest)))

(defun romacs-agent-log-rest--arrived (rest snap)
  "REST's snapshot SNAP is read, or nil when its host sent none: the editor
was too slow to read it, or the host replays its records."
  (when (romacs-agent-log-rest--live-p rest)
    (cond ((and snap (>= (gethash "seq" (plist-get snap :meta) 0) (romacs-agent-log-rest-upto rest)))
           (setf (romacs-agent-log-rest-meta rest) (plist-get snap :meta)
                 (romacs-agent-log-rest-next rest) (plist-get snap :next))
           (romacs-agent-log-rest--schedule rest 0))
          ((or (romacs-agent--replaying-p (romacs-agent-log-rest-session rest))
               (< (cl-incf (romacs-agent-log-rest-tries rest)) romacs-agent-log-rest-tries))
           (setf (romacs-agent-log-rest-timer rest)
                 (run-at-time romacs-agent-log-rest-retry nil #'romacs-agent-log-rest--again rest)))
          (t (romacs-agent-log-rest--fail rest "its host sent no records")))))

(defun romacs-agent-log-rest--again (rest)
  "Ask REST's host once more."
  (when (and (romacs-agent-log-rest--live-p rest) (not (romacs-agent-log-rest--ask rest)))
    (romacs-agent-log-rest--fail rest "its host is gone")))

(defun romacs-agent-log-rest--spell (rest)
  "Draw some of REST, and put it in its chat's place once all is drawn."
  (when (romacs-agent-log-rest--live-p rest)
    (condition-case err
        (let ((deadline (+ (float-time) romacs-agent-log-rest-seconds)) (more t))
          (while (and (setq more (romacs-agent-log-rest--draw rest))
                      (< (float-time) deadline) (not (input-pending-p))))
          (cond (more (romacs-agent-log-rest--schedule rest romacs-agent-log-rest-gap))
                ((romacs-agent-log-rest--held-p rest) (romacs-agent-log-rest--schedule rest romacs-agent-log-rest-wait))
                (t (romacs-agent-log-rest--hand-over rest))))
      (error (romacs-agent-log-rest--fail rest (error-message-string err))))))

(defun romacs-agent-log-rest--draw (rest)
  "Draw REST's next piece in its page: non-nil when there was one."
  (cond ((null (romacs-agent-log-rest-page rest)) (romacs-agent-log-rest--open rest) t)
        ((romacs-agent-log-rest-next rest)
         (with-current-buffer (romacs-agent-log-rest-page rest)
           (if-let* ((record (funcall (romacs-agent-log-rest-next rest))))
               (funcall (romacs-agent-log-rest-replay rest) record)
             (romacs-agent-log--ring-drawn (romacs-agent-log-rest-meta rest))
             (setf (romacs-agent-log-rest-next rest) nil)))
         t)
        ((and (cdr (romacs-agent-log-rest-drawn rest)) (not (romacs-agent-log-rest--behind-p rest)))
         (pop (romacs-agent-log-rest-drawn rest))
         (romacs-agent-log-rest--draw-since rest (car (romacs-agent-log-rest-drawn rest)))
         t)))

(defun romacs-agent-log-rest--open (rest)
  "Make REST's page and draw the end of its harness's logs in it."
  (let* ((chat (romacs-agent-log-rest-chat rest))
         (session (romacs-agent-log-rest-session rest))
         (page (generate-new-buffer " *agent chat page*"))
         (width (with-current-buffer chat (romacs-agent-log-tables--width)))
         (text-map (buffer-local-value 'romacs-agent-log--text-map chat)))
    (setf (romacs-agent-log-rest-page rest) page)
    (with-current-buffer page
      (romacs-agent-log--page-setup session width text-map)
      (setq romacs-agent-log--page-of chat)
      (romacs-agent-log--draw-logs session (romacs-agent-log-rest-meta rest))
      (setf (romacs-agent-log-rest-replay rest) (romacs-agent-log--ring-replayer session)))))

(defun romacs-agent-log-rest--draw-since (rest item)
  "Draw ITEM, which REST's chat drew meanwhile, in REST's page, unless its
snapshot held it."
  (let ((ahead (buffer-local-value 'romacs-agent-log--drawn-ahead (romacs-agent-log-rest-chat rest))))
    (with-current-buffer (romacs-agent-log-rest-page rest)
      (pcase item
        ;; Its record come since draws it.
        (`(ahead ,id ,text ,steer)
         (when (assoc id ahead) (romacs-agent-log--draw-ahead id text steer)))
        (_ (romacs-agent-log--draw-once (romacs-agent-log-rest-session rest) item))))))

;;; What the chat draws meanwhile

(defun romacs-agent-log-rest-replayed-p (session)
  "Whether the current chat, which shows none of SESSION's records yet, is
sent all of them: they are drawn behind it."
  (and romacs-agent-log--filling (zerop romacs-agent-log--seq) (romacs-agent--replaying-p session)))

(defun romacs-agent-log-rest-note (item)
  "Note ITEM, which the current chat drew: an event, or a prompt drawn as it
was sent."
  (when romacs-agent-log--filling
    (let ((cell (list item)))
      (setcdr (romacs-agent-log-rest-last romacs-agent-log--filling) cell)
      (setf (romacs-agent-log-rest-last romacs-agent-log--filling) cell))))

(defun romacs-agent-log-rest--behind-p (rest)
  "Whether what REST's page is to draw next is a prompt its chat drew as it
was sent, which may be in the snapshot, its record still to reach this
editor."
  (let ((session (romacs-agent-log-rest-session rest)))
    (and (eq (car-safe (cadr (romacs-agent-log-rest-drawn rest))) 'ahead)
         (process-live-p (romacs-agent-connection session))
         (< (romacs-agent-seq session) (or (gethash "seq" (romacs-agent-log-rest-meta rest)) 0)))))

(defun romacs-agent-log-rest--held-p (rest)
  "Whether REST's chat keeps its text for now: a record of it is on its way,
it is searched or narrowed, or some of it is selected."
  (or (romacs-agent-log-rest--behind-p rest)
      (with-current-buffer (romacs-agent-log-rest-chat rest)
        (or (bound-and-true-p isearch-mode) (buffer-narrowed-p)
            (and mark-active (eq (current-buffer) (window-buffer (selected-window))))))))

;;; The page takes the chat's place

(defun romacs-agent-log-rest--adopt (value buffer seen)
  "Make each marker in VALUE point into BUFFER, at the position it has.
SEEN holds what was looked in.  Return VALUE."
  (cond ((markerp value)
         (when (marker-position value) (set-marker value (marker-position value) buffer)))
        ((and (or (consp value) (hash-table-p value) (recordp value) (vectorp value)) (not (gethash value seen)))
         (puthash value t seen)
         (cond ((consp value)
                (let ((tail value))
                  (while (consp tail)
                    (romacs-agent-log-rest--adopt (pop tail) buffer seen))
                  (romacs-agent-log-rest--adopt tail buffer seen)))
               ((hash-table-p value)
                (maphash (lambda (key item)
                           (romacs-agent-log-rest--adopt key buffer seen)
                           (romacs-agent-log-rest--adopt item buffer seen))
                         value))
               (t (dotimes (i (length value)) (romacs-agent-log-rest--adopt (aref value i) buffer seen))))))
  value)

(defun romacs-agent-log-rest--take (page)
  "Put PAGE's transcript and what it knows of it in the current chat, which
is empty."
  (let ((seen (make-hash-table :test #'eq))
        (transcript (buffer-local-value 'romacs-agent-log--transcript page)))
    (romacs-agent-log--writing
      (save-excursion
        (goto-char (point-min))
        (insert-buffer-substring page 1 (buffer-local-value 'romacs-agent-log--end page))))
    (dolist (variable romacs-agent-log-rest--state)
      (set variable (romacs-agent-log-rest--adopt (buffer-local-value variable page) (current-buffer) seen)))
    (when transcript
      (with-current-buffer page (setq romacs-agent-log--transcript nil))
      (romacs-agent-log--keep-transcript (car transcript) (cdr transcript)))
    (when (buffer-local-value 'romacs-agent-log--thinking-applied page)
      (romacs-agent-log--ensure-thinking-display))))

(defun romacs-agent-log-rest--hand-over (rest)
  "Put REST's page in its chat's place: the draft, each window's place and
the mark kept."
  (let ((page (romacs-agent-log-rest-page rest)) (inhibit-quit t))
    (romacs-agent-log-faces--batch page)
    (with-current-buffer (romacs-agent-log-rest-chat rest)
      (let ((saved (romacs-agent-log--save-windows (romacs-agent-log-rest-anchor rest)))
            (width (buffer-local-value 'romacs-agent-log-tables--target page)))
        (setq romacs-agent-log--filling nil)
        (romacs-agent-log--clear)
        (romacs-agent-log-rest--take page)
        (romacs-agent-log--refilled (romacs-agent-log-rest-session rest) saved)
        (unless (= width (romacs-agent-log-tables--width))
          (setq romacs-agent-log-tables--target nil)
          (romacs-agent-log-tables-refit))))
    (romacs-agent-log-rest--release rest)))

(provide 'romacs-agent-log-rest)
;;; romacs-agent-log-rest.el ends here
