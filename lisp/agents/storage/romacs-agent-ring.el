;;; romacs-agent-ring.el --- Pages of a live host's ring  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A ring host keeps every record of a turn until its harness has logged
;; it: a long turn's are many megabytes.  A chat, and the service for a
;; remote one, read them a page at a time, the last first.  The host can
;; let go of a turn between two queries of a page, which is asked again
;; then.

;;; Code:

(declare-function romacs-agent--value "romacs-agent-record" (value))

(defun romacs-agent-ring--held (meta)
  "The seq from which on a ring of META holds every record, or nil when it
holds none.  A request to the user is held until it is answered, long
after its turn, so `firstSeq' can be older."
  (let ((seq (gethash (cond ((not (eq (gethash "heldSeq" meta 'unsaid) 'unsaid)) "heldSeq")
                            ;; A host started before it was said.
                            ((equal (gethash "state" meta) "ask") "turnSeq")
                            (t "firstSeq"))
                      meta)))
    (and (integerp seq) seq)))

(defun romacs-agent-ring-holds-p (meta seq)
  "Whether a ring of META holds every record from SEQ on."
  (let ((held (romacs-agent-ring--held meta))) (and held (<= held seq))))

(defun romacs-agent-ring--page (ask meta upto count then)
  "`romacs-agent-ring-page', of a ring META describes."
  (let ((after (- (or upto (gethash "seq" meta 0)) (max 1 count))))
    (if (not (romacs-agent-ring-holds-p meta after))
        (funcall ask (and upto (list :upto upto)) then)
      (funcall ask (list :after after :upto (or upto most-positive-fixnum) :page t)
               (lambda (snap)
                 (let* ((meta (plist-get snap :meta))
                        ;; None from a host started before pages.
                        (from (and snap (romacs-agent--value (gethash "after" meta)))))
                   (cond ((null snap) (funcall then nil))
                         ((romacs-agent-ring-holds-p meta (1+ after))
                          (funcall then (append (list :after (or from after) :entry (and from (< from after))) snap)))
                         (t (romacs-agent-ring--page ask meta upto count then)))))))))

(defun romacs-agent-ring-page (ask upto count then)
  "Read the last COUNT records a ring holds up to seq UPTO, nil for its end.
ASK is called with a query (`romacs-agent--ring-request') and a function
to call with its snapshot, or with nil when the host gave none.  THEN is
called with the page's, its :after the seq the page follows, or nil when
it is all the ring holds before UPTO; or with nil for no answer.  One
that would begin within a message streamed begins with it, and :entry is
non-nil then.  Those before :after that a page needs to be decoded come
with it.  Return what ASK did."
  (funcall ask '(:meta-only t)
           (lambda (snap)
             (if snap (romacs-agent-ring--page ask (plist-get snap :meta) upto count then)
               (funcall then nil)))))

(provide 'romacs-agent-ring)
;;; romacs-agent-ring.el ends here
