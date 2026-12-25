;;; org-romacs-engine-map.el --- Map headlines with the native engine -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; `org-element-cache-map' over headlines, from the native heading index, for the
;; read-only callers that bind `org-romacs-engine--read-only-cache-map'.

;;; Code:

(require 'org-romacs-engine)

(defvar org-romacs-engine--read-only-cache-map)
(defvar org-element--cache-map-statistics)
(defvar org-element-cache-map-continue-from)

(declare-function romacs-org--headlines "org.rs" (&optional beg end filter-str max-count mode config))
(declare-function romacs-org--next-planning "org.rs" (pos scheduled first last))
(declare-function romacs-org--heading-nav "org.rs" (op pos))
(declare-function org-element-cache-map "org-element" (func &rest args))
(declare-function org-element-begin "org-element" (node))

(defun org-romacs-engine--map-start-pos (from-pos orig-restrict)
  "Compute starting buffer position for native headline cache-map."
  (cond
   ((null from-pos) (point-min))
   (orig-restrict
    (let ((h (romacs-org--heading-nav 'at-or-before from-pos)))
      (if (and h (>= (car h) (point-min))) (car h) from-pos)))
   (t
    (let ((h (romacs-org--heading-nav 'at-or-before from-pos)))
      (if (and h (<= (car h) from-pos) (<= from-pos (nth 3 h)))
          (car h)
        from-pos)))))

(defun org-romacs-engine--next-planning-heading (cur to-pos re window)
  "Find a headline matching RE in [CUR, TO-POS) within planning WINDOW."
  (let (section found)
    (while (and (not found) (< cur to-pos)
                (setq section (romacs-org--next-planning
                               cur (aref window 0) (aref window 1) (aref window 2))))
      (when (and (>= (car section) cur) (< (car section) to-pos))
        (goto-char (car section))
        (when (re-search-forward re (min to-pos (cdr section)) t)
          (setq found (romacs-org--heading-nav 'at-or-before (match-beginning 0)))))
      (setq cur (cdr section)))
    found))

(defun org-romacs-engine--map-re-loop (func next-re fail-re start to-pos limit-count cfg window)
  "Run native headline cache-map with NEXT-RE / FAIL-RE without building Elisp AVL."
  (let ((cur start) (last-match t) (count 0) (next-mk (make-marker)) result done fallback ran)
    (unwind-protect
        (while (and (not done) (< cur (min (point-max) (marker-position to-pos))))
          (let* ((to-val (min (point-max) (marker-position to-pos)))
                 (re (if last-match next-re fail-re))
                 (h (if window
                        (org-romacs-engine--next-planning-heading cur to-val re window)
                      (org-romacs-engine--next-re-heading cur to-val re))))
            (if (null h)
                (setq done t)
              (let* ((hbeg (car h))
                     (nodes (romacs-org--headlines hbeg (1+ hbeg) nil 1 'nodes cfg)))
                (if (eq nodes 'fallback)
                    (setq fallback t done t)
                  (let ((org-element-cache-map-continue-from nil) res)
                    (goto-char hbeg)
                    (set-marker next-mk (min (point-max) (1+ (line-end-position))))
                    (setq ran t res (save-match-data (funcall func (car nodes))))
                    (setq last-match (not (null res)))
                    (when res
                      (push res result)
                      (setq count (1+ count))
                      (when (and limit-count (>= count limit-count)) (setq done t)))
                    (setq cur (org-romacs-engine--map-advance hbeg (marker-position next-mk)))))))))
      (set-marker next-mk nil))
    (org-romacs-engine--map-finish fallback ran result func cur to-pos next-re fail-re limit-count count)))

(defun org-romacs-engine--map-finish (fallback ran result func cur to-pos next-re fail-re limit-count count)
  "Finalize native cache-map result, delegating to Elisp on FALLBACK."
  (cond
   ((not fallback) (cons :done (nreverse result)))
   ((not ran) nil)
   (t
    (let ((org-romacs-engine--read-only-cache-map nil)
          (rem (and limit-count (- limit-count count))))
      (cons :done (nconc (nreverse result)
                         (org-element-cache-map func :granularity 'headline
                                                :next-re next-re :fail-re fail-re
                                                :from-pos cur :to-pos to-pos
                                                :limit-count rem :narrow t)))))))

(defun org-romacs-engine--next-re-heading (cur to-pos re)
  "Find next heading at or after CUR before TO-POS matching optional RE."
  (if (null re)
      (let ((h (romacs-org--heading-nav 'at-or-before cur)))
        (if (and h (= (car h) cur))
            h
          (let ((nxt (romacs-org--heading-nav 'next cur)))
            (and nxt (< nxt to-pos) (romacs-org--heading-nav 'at-or-before nxt)))))
    (goto-char cur)
    (let (found)
      (while (and (not found) (< (point) to-pos) (re-search-forward re to-pos t))
        (let ((h (romacs-org--heading-nav 'at-or-before (match-beginning 0))))
          (cond
           ((and h (>= (car h) cur) (< (car h) to-pos))
            (setq found h))
           (h
            (let ((nxt (romacs-org--heading-nav 'next (car h))))
              (goto-char (if (and nxt (< nxt to-pos)) nxt to-pos)))))))
      found)))

(defconst org-romacs-engine--map-max-batch 64
  "Maximum headline AST nodes materialized per native map batch.")

(defun org-romacs-engine--map-advance (hbeg next-pos)
  "Compute next search position after mapping headline at HBEG with NEXT-POS."
  (cond
   (org-element-cache-map-continue-from
    (max (point-min) org-element-cache-map-continue-from))
   ((> (point) next-pos) (point))
   (t (max next-pos (1+ hbeg)))))

(defun org-romacs-engine--map-next-batch-size (batch-size skipped)
  "Return next bounded batch size from BATCH-SIZE and SKIPPED."
  (if skipped
      1
    (min (* batch-size 2) org-romacs-engine--map-max-batch)))

(defun org-romacs-engine--map-visit-node (func el hbeg-mk next-mk)
  "Visit headline EL with FUNC, returning `(RES NEXT-POS MUTATED CONTINUE)'."
  (let ((hbeg (org-element-begin el))
        (tic (buffer-chars-modified-tick))
        (org-element-cache-map-continue-from nil)
        res next-pos)
    (goto-char hbeg)
    (set-marker hbeg-mk hbeg)
    (set-marker next-mk (min (point-max) (1+ (line-end-position))))
    (setq res (save-match-data (funcall func el))
          next-pos (marker-position next-mk))
    (list res next-pos
          (not (eq tic (buffer-chars-modified-tick)))
          org-element-cache-map-continue-from)))

(defun org-romacs-engine--map-run-batch (func nodes limit-count count result hbeg-mk next-mk)
  "Run FUNC across NODES up to LIMIT-COUNT, returning batch outcome plist."
  (let ((fetched 0) last-beg last-next skip-to restarted skipped done ran cur)
    (while (and nodes (not done) (not restarted))
      (let* ((el (pop nodes))
             (hbeg (org-element-begin el)))
        (setq fetched (1+ fetched) last-beg hbeg)
        (if (and skip-to (< hbeg skip-to))
            (setq skipped t)
          (pcase-let ((`(,res ,next-pos ,mutated ,continue-from)
                       (org-romacs-engine--map-visit-node func el hbeg-mk next-mk)))
            (setq skip-to nil ran t last-next next-pos)
            (when res
              (push res result)
              (setq count (1+ count))
              (when (and limit-count (>= count limit-count)) (setq done t)))
            (unless done
              (let ((org-element-cache-map-continue-from continue-from))
                (cond
                 (mutated
                  (setq cur (org-romacs-engine--map-advance (marker-position hbeg-mk) next-pos)
                        restarted t))
                 (continue-from (setq skip-to continue-from))
                 ((> (point) next-pos) (setq skip-to (point))))))))))
    (let ((after (max (1+ (or last-beg 0)) (or last-next 0))))
      (when (and (not restarted) skip-to (> skip-to after))
        (setq skipped t))
      (unless (or restarted done (null last-beg))
        (setq cur (max after (or skip-to 0)))))
    (list :cur cur :count count :result result :fetched fetched
          :restarted restarted :skipped skipped :done done :ran ran)))

(defun org-romacs-engine--map-batch-loop (func start to-pos filter-re limit-count cfg)
  "Run bounded batched Rust headline cache-map from START to TO-POS marker."
  (let ((cur start) (batch-size 1) (count 0)
        (hbeg-mk (make-marker)) (next-mk (make-marker))
        result done fallback ran)
    (unwind-protect
        (while (and (not done) (< cur (min (point-max) (marker-position to-pos))))
          (let* ((to-val (min (point-max) (marker-position to-pos)))
                 (nodes (romacs-org--headlines cur to-val filter-re batch-size 'nodes cfg)))
            (cond
             ((eq nodes 'fallback) (setq fallback t done t))
             ((null nodes) (setq done t))
             (t
              (let ((step (org-romacs-engine--map-run-batch
                           func nodes limit-count count result hbeg-mk next-mk)))
                (setq count (plist-get step :count)
                      result (plist-get step :result)
                      ran (or ran (plist-get step :ran))
                      done (plist-get step :done))
                (cond
                 (done nil)
                 ((plist-get step :restarted)
                  (setq cur (plist-get step :cur)
                        batch-size 1))
                 ((< (plist-get step :fetched) batch-size)
                  (setq done t))
                 (t
                  (setq cur (plist-get step :cur)
                        batch-size (org-romacs-engine--map-next-batch-size
                                    batch-size (plist-get step :skipped))))))))))
      (set-marker hbeg-mk nil)
      (set-marker next-mk nil))
    (org-romacs-engine--map-finish fallback ran result func cur to-pos filter-re filter-re limit-count count)))

;;;###autoload
(defun org-romacs-engine--cache-map
    (func granularity restrict-elements next-re fail-re from-pos to-pos after-element limit-count narrow)
  "Native Rust fast path for headline `org-element-cache-map'.
Returns `(:done . RESULT)' when handled, or nil to fall back to Elisp."
  (when (and org-romacs-engine--read-only-cache-map
             (org-romacs-engine--active-p)
             (not (bound-and-true-p org-element--cache-map-statistics))
             (not after-element)
             (memq granularity '(headline headline+inlinetask))
             (or (null restrict-elements)
                 (equal restrict-elements '(headline))
                 (equal restrict-elements '(headline inlinetask))))
    (let ((window (and (vectorp org-romacs-engine--read-only-cache-map)
                       org-romacs-engine--read-only-cache-map))
          (org-romacs-engine--read-only-cache-map nil))
      (save-excursion
        (save-restriction
          (unless narrow (widen))
          (let* ((start (org-romacs-engine--map-start-pos from-pos restrict-elements))
                 (cfg (org-romacs-engine--config))
                 (hl-re-p (and (stringp next-re) (string-prefix-p "^\\*" next-re))))
            (cond
             ((and (null next-re) (null fail-re))
              (org-romacs-engine--map-batch-loop func start to-pos nil limit-count cfg))
             ((and hl-re-p (equal next-re fail-re))
              (org-romacs-engine--map-batch-loop func start to-pos next-re limit-count cfg))
             (t
              (org-romacs-engine--map-re-loop func next-re fail-re start to-pos limit-count cfg window)))))))))

(provide 'org-romacs-engine-map)
;;; org-romacs-engine-map.el ends here
