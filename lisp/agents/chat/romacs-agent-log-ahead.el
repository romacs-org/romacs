;;; romacs-agent-log-ahead.el --- Prompts a chat shows before their records  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A prompt is in its chat as soon as it was accepted, ahead of its record
;; and of any its host sent before that.  It stays there until that record
;; is drawn: records that come before it are drawn with it lifted, and a
;; chat drawn afresh has it put back.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-agent-log-core)

(cl-defstruct (romacs-agent-log-ahead (:constructor romacs-agent-log-ahead--make) (:copier nil))
  "A prompt shown before its record: the draft ID it was sent as, its TEXT
and the TIME it was; START and END, markers around it, nil while it is
LIFTED, what was drawn then; SEQ, its record's, once its session heard it;
BELOW, the kind of the entry it was drawn below."
  id text time start end lifted seq below)

(defun romacs-agent-log-ahead-draw (id text draw)
  "Call DRAW, which draws TEXT, a prompt sent as draft ID, at the end, and
keep it as one whose record has not come."
  (let ((ahead (romacs-agent-log-ahead--make :id id :text (string-trim text) :time (float-time))))
    (romacs-agent-log-ahead--place ahead draw)
    (push ahead romacs-agent-log--drawn-ahead)))

(defun romacs-agent-log-ahead--place (ahead draw)
  "Have DRAW draw AHEAD at the end.  What the chat says above it is not over
by that: a reply goes on there, and a call's output goes under its call."
  (let ((start (copy-marker romacs-agent-log--end)) (stream romacs-agent-log--stream))
    (setf (romacs-agent-log-ahead-below ahead) romacs-agent-log--root-kind)
    (setq romacs-agent-log--stream nil)
    (unwind-protect (funcall draw) (setq romacs-agent-log--stream stream))
    ;; What is put where it begins comes before it.
    (set-marker-insertion-type start t)
    (setf (romacs-agent-log-ahead-start ahead) start
          (romacs-agent-log-ahead-end ahead) (copy-marker romacs-agent-log--end))))

(defun romacs-agent-log-ahead--of (event)
  "The prompt shown ahead that input EVENT is of, or nil: by its draft id,
or, a harness's log having none, by its text, said since it was sent."
  (if-let* ((id (plist-get event :queued)))
      (cl-find id romacs-agent-log--drawn-ahead :key #'romacs-agent-log-ahead-id :test #'equal)
    (let ((text (string-trim (or (plist-get event :text) ""))) (time (plist-get event :time)))
      (and (numberp time)
           (cl-find-if (lambda (ahead)
                         (and (equal text (romacs-agent-log-ahead-text ahead))
                              ;; Its harness had it before the chat drew it,
                              ;; and a log's time is read to the second.
                              (>= time (- (romacs-agent-log-ahead-time ahead) 2))))
                       romacs-agent-log--drawn-ahead :from-end t)))))

(defun romacs-agent-log-ahead-heard (event)
  "Note that EVENT, not drawn yet, may be the record of a prompt shown ahead."
  (when-let* (((eq (plist-get event :type) 'input)) (ahead (romacs-agent-log-ahead--of event)))
    (setf (romacs-agent-log-ahead-seq ahead) (plist-get event :seq))))

(defun romacs-agent-log-ahead-came (event)
  "Input EVENT is to be drawn: its prompt is shown ahead no more.  Return
its (START . END) when it is drawn already, or nil."
  (when-let* ((ahead (romacs-agent-log-ahead--of event)))
    (setq romacs-agent-log--drawn-ahead (delq ahead romacs-agent-log--drawn-ahead))
    (when-let* ((start (romacs-agent-log-ahead-start ahead)))
      (cons start (romacs-agent-log-ahead-end ahead)))))

(defun romacs-agent-log-ahead--detach (ahead)
  "Let go of the markers around AHEAD, no longer in the chat."
  (set-marker (romacs-agent-log-ahead-start ahead) nil)
  (set-marker (romacs-agent-log-ahead-end ahead) nil)
  (setf (romacs-agent-log-ahead-start ahead) nil (romacs-agent-log-ahead-end ahead) nil))

(defun romacs-agent-log-ahead-forget ()
  "The chat is cleared: forget the prompts shown in it, but those lifted,
which are to be put back."
  (dolist (ahead romacs-agent-log--drawn-ahead)
    (when (romacs-agent-log-ahead-start ahead)
      (romacs-agent-log-ahead--detach ahead)
      (setq romacs-agent-log--drawn-ahead (delq ahead romacs-agent-log--drawn-ahead)))))

(defun romacs-agent-log-ahead-lift ()
  "Take the prompts shown ahead off the chat, until `romacs-agent-log-ahead-put'."
  (dolist (ahead romacs-agent-log--drawn-ahead)
    (when-let* ((start (romacs-agent-log-ahead-start ahead)) (end (romacs-agent-log-ahead-end ahead)))
      (when (= end romacs-agent-log--end) (setq romacs-agent-log--root-kind (romacs-agent-log-ahead-below ahead)))
      (setf (romacs-agent-log-ahead-lifted ahead)
            (romacs-agent-log--writing (delete-and-extract-region start end))
            romacs-agent-log--prompts (cl-remove (romacs-agent-log-ahead-text ahead) romacs-agent-log--prompts
                                                 :test #'equal :count 1))
      (romacs-agent-log-ahead--detach ahead))))

(defun romacs-agent-log-ahead-put ()
  "Put the prompts lifted back at the end, in the order they were sent, but
those whose records are among what the chat has drawn, or before it."
  (setq romacs-agent-log--drawn-ahead
        (cl-delete-if (lambda (ahead)
                        (and (romacs-agent-log-ahead-lifted ahead) (romacs-agent-log-ahead-seq ahead)
                             (<= (romacs-agent-log-ahead-seq ahead) romacs-agent-log--seq)))
                      romacs-agent-log--drawn-ahead))
  (dolist (ahead (reverse romacs-agent-log--drawn-ahead))
    (when-let* ((lifted (romacs-agent-log-ahead-lifted ahead)))
      (let ((text (concat (if (romacs-agent-log--blank-p) "" "\n") (string-trim-left lifted "\n+"))))
        (put-text-property 0 1 'romacs-agent-log-entry 'prompt text)
        (romacs-agent-log-ahead--place ahead (lambda () (romacs-agent-log--put text)))
        (push (romacs-agent-log-ahead-text ahead) romacs-agent-log--prompts)
        (setf (romacs-agent-log-ahead-lifted ahead) nil)))))

(defmacro romacs-agent-log-ahead-over (&rest body)
  "Run BODY, which draws records, the prompts shown ahead kept below them."
  (declare (indent 0) (debug t))
  `(progn (romacs-agent-log-ahead-lift)
          (unwind-protect (progn ,@body) (romacs-agent-log-ahead-put))))

(provide 'romacs-agent-log-ahead)
;;; romacs-agent-log-ahead.el ends here
