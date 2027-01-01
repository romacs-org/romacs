;;; vc-log-lanes.el --- Route a log one commit at a time  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Purity: core

;;; Code:

(require 'cl-lib)

(defconst vc-log-lanes-limit 64
  "Maximum number of outstanding parents.  Further ancestry gets a gap.")

(defun vc-log-lanes--route (state id parents)
  "Route ID to PARENTS, keeping each live lane at its original index.
Return (NEXT NODE LEFT RIGHT GAP).  STATE and NEXT are vectors of
expected ids, nil for a free lane.  LEFT and RIGHT bound the fan."
  (let* ((next (copy-sequence state))
         (node (or (cl-position id state :test #'equal) (cl-position nil state)
                   (length state)))
         (left node) (right node) gap)
    (if (< node (length next))
        (aset next node nil)
      (if (< node vc-log-lanes-limit)
          (setq next (vconcat next [nil]))
        (setq gap t)))
    (dolist (parent parents)
      (let ((lane (or (cl-position parent next :test #'equal)
                      (and (< node (length next)) (not (aref next node)) node)
                      (cl-position nil next) (length next))))
        (cond ((= lane vc-log-lanes-limit) (setq gap t))
              (t (setq left (min left lane) right (max right lane))
                 (if (= lane (length next))
                     (setq next (vconcat next (vector parent)))
                   (aset next lane parent))))))
    (let ((end (length next)))
      (while (and (> end 0) (not (aref next (1- end)))) (setq end (1- end)))
      (list (if (= end (length next)) next (substring next 0 end)) node left right gap))))

(defun vc-log-lanes-step (state id parents &optional filtered)
  "Consume ID and PARENTS in topological order, returning (NEXT . ROW).
Start with STATE [].  ROW holds a mask per lane, up 1, down 2, left 4,
right 8, commit 16, merge 32, omitted ancestry 64, crossing 128.
In a FILTERED log the next visible commit need not be a parent,
so leave a gap."
  (let ((mark (if (cdr parents) 32 16)))
    (cond
     (filtered (cons [] (vector (+ mark (if parents 64 0)))))
     ((and (= 1 (length state)) (equal (aref state 0) id) parents (not (cdr parents)))
      (cons (vector (car parents)) [19]))
     (t
      (pcase-let* ((`(,next ,node ,left ,right ,gap) (vc-log-lanes--route state id parents))
                   (row (make-vector (max (1+ node) (length next)) 0)))
        (dotimes (i (length row))
          (let ((above (and (< i (length state)) (aref state i)))
                (below (and (< i (length next)) (aref next i))))
            (aset row i
                  (if (and (< left i right) (/= i node) above (not (member above parents)))
                      (+ 128 4 8)
                    (+ (if above 1 0) (if below 2 0)
                       (if (< left i (1+ right)) 4 0)
                       (if (< (1- left) i right) 8 0)
                       (if (= i node) (+ mark (if gap 64 0)) 0))))))
        (cons next row))))))

(defun vc-log-lanes-cap (graph caps index)
  "Remove rails after their final child in CAPS on GRAPH at INDEX."
  (let (result)
    (pcase-dolist (`(,lane . ,last) caps)
      (when (and (> index last) (< lane (length graph)))
        (unless result (setq result (copy-sequence graph)))
        (aset result lane (if (= (aref graph lane) 140) 12 0))))
    (or result graph)))

(defun vc-log-lanes--rank (rows width chosen first)
  "Choose stable lane slots for ROWS displayed together in WIDTH cells.
Keep CHOSEN, FIRST and the trunk, then favour lanes with the most
visible commits.  Reserve the last column for overflow if needed."
  (let ((scores (make-vector (1+ vc-log-lanes-limit) 0)) live)
    (dolist (row rows)
      (dotimes (i (length row))
        (let ((mask (aref row i)))
          (unless (memq mask '(0 12))
            (when (zerop (aref scores i))
              (push i live)
              (aset scores i 1))
            (unless (zerop (logand mask 48)) (cl-incf (aref scores i)))))))
    (when (> (length live) width)
      (cl-loop for i in (list 0 first chosen) for priority from 2
               when i do (aset scores i (+ (length rows) priority)))
      (setq live (seq-take (sort (reverse live)
                                 (lambda (a b) (> (aref scores a) (aref scores b))))
                           (1- width))))
    (sort (copy-sequence live) #'<)))

(defun vc-log-lanes-columns (rows width chosen first &optional previous)
  "Retain PREVIOUS for the same ROWS if CHOSEN and FIRST still fit in WIDTH."
  (if (and previous (or (null chosen) (memq chosen previous)) (or (null first) (memq first previous)))
      previous
    (vc-log-lanes--rank rows width chosen first)))

(defun vc-log-lanes-project (row columns)
  "Route ROW through COLUMNS, gathering hidden endpoints at the right.
Never join a rail just because a projected edge now passes across it."
  (let* ((end (length columns)) (cells (make-vector (1+ end) 0))
         (left end) (right 0) overflow (slot 0) (rest columns))
    (dotimes (i (length row))
      (let* ((mask (aref row i)) (visible (eq i (car rest)))
             (at (if visible slot end))
             (node (logand mask 112))
             (joint (and (/= 0 (logand mask 12)) (/= 0 (logand mask 2)))))
        (when (or (> node 0) joint)
          (setq left (min left at) right (max right at)))
        (cond
         (visible
          (aset cells at (if (or joint (> node 0)) (+ node (logand mask 3))
                           (if (memq mask '(3 140)) 140 0)))
          (pop rest)
          (cl-incf slot))
         ((not (memq mask '(0 12)))
          (setq overflow t)
          (when (> node 0) (aset cells end node))))))
    (dotimes (i (1+ end))
      (let ((mask (aref cells i))
            (arms (+ (if (< left i (1+ right)) 4 0) (if (< (1- left) i right) 8 0))))
        (aset cells i (cond ((= mask 140) (if (= arms 12) 140 3))
                            ((and (= i end) (= mask 0)) 64)
                            (t (+ mask arms))))))
    (if overflow cells (substring cells 0 end))))

(provide 'vc-log-lanes)
;;; vc-log-lanes.el ends here
