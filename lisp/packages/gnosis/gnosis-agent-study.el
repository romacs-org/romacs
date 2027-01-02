;;; gnosis-agent-study.el --- Study, schedule, weak-node and leech agent APIs -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Domain APIs behind `gnosis_study' (weak nodes, leeches, schedule,
;; session discovery) and rework-request closure on draft proposal.
;; Keeps all private `gnosis*--*' and direct SQL queries inside
;; `lisp/packages/gnosis/' while preserving API v1 plist shapes.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'romacs-link)

(defvar gnosis-review--running)
(autoload 'gnosis-card-collection "gnosis-card")
(declare-function gnosis--ensure-db "gnosis-db" ())
(declare-function gnosis--today-int "gnosis-db" ())
(declare-function gnosis-select "gnosis-db" (value table &optional restrictions flatten))
(declare-function gnosis-weak-nodes "gnosis-weak" (&optional node-ids threshold today))
(declare-function gnosis-leeches "gnosis-leech" (&key ids include-suspended all db))
(declare-function gnosis-leech--close-requests "gnosis-leech" (id state &optional revision draft-key))
(declare-function gnosis-study--topic-linked-ids "gnosis-study" (nodes))
(declare-function gnosis-review-count-due "gnosis-review" (&optional scope tags))
(declare-function gnosis-review-count-overdue "gnosis-review" ())
(declare-function gnosis-exam-status "gnosis-exam" (&optional db today))
(declare-function gnosis-scheduler-active-retention "gnosis-scheduler" (&optional db))
(declare-function gnosis-scheduler-fit-parameters "gnosis-scheduler" (&optional db))
(declare-function gnosis-agent-sessions "gnosis-agent" (&key connection limit cursor kind))
(declare-function gnosis-agent-romacs--current-node "gnosis-agent-romacs" ())
(declare-function gnosis-org-get-id "gnosis-org" ())
(declare-function gnosis-org-get-data--topic "gnosis-org" (&optional parsed-data))
(declare-function gnosis-agent-content-encounter "gnosis-agent-content" ())
(declare-function gnosis-model-explore-viewers "gnosis-model-explore" ())
(declare-function gnosis-model-explore-observe "gnosis-model-explore" (id))

(defconst gnosis-agent-study--schedule-weak 5
  "Default weakest-node count returned by `gnosis-agent-study-schedule'.")

(defun gnosis-agent-study--linked (item key)
  "Return ITEM with a `card:' citation link for its thema ID at KEY."
  (if-let* ((id (plist-get item key)))
      (append item (list :link (format "card:%s" id)))
    item))

(defun gnosis-agent-study--filter-weak-by-tag (nodes tag)
  "Filter weak NODES to items carrying TAG, recomputing counts and scores."
  (let ((allowed (make-hash-table :test #'eql)) out)
    (dolist (id (gnosis-select 'thema-id 'thema-tag `(= tag ,tag) t))
      (puthash id t allowed))
    (dolist (node nodes)
      (when-let* ((items (seq-filter (lambda (it) (gethash (plist-get it :thema) allowed))
                                     (plist-get node :items))))
        (push (list :node (plist-get node :node) :title (plist-get node :title)
                    :themata (plist-get node :themata) :unscored (plist-get node :unscored)
                    :weak (length items) :score (plist-get (car items) :score) :items items)
              out)))
    (sort out (lambda (a b) (> (plist-get a :score) (plist-get b :score))))))

(defun gnosis-agent-study--weak-json (nodes limit)
  "Return weak NODES, the first LIMIT when non-nil, as a JSON-safe vector."
  (vconcat
   (mapcar (lambda (n)
             (let ((row (copy-sequence n)))
               (plist-put row :node (romacs-link-node-key (plist-get n :node)))
               (plist-put row :items
                          (vconcat (mapcar (lambda (item) (gnosis-agent-study--linked item :thema))
                                           (plist-get n :items))))))
           (if limit (seq-take nodes limit) nodes))))

(defun gnosis-agent-study--fit-json (fit)
  "Return `gnosis-scheduler-fit-parameters' result FIT as JSON-safe data."
  (list :parameters (plist-get fit :parameters) :items (plist-get fit :items)
        :fitted (symbol-name (plist-get fit :fitted))))

(defun gnosis-agent-study--leech-item (item)
  "Convert one `gnosis-leeches' ITEM plist to JSON-safe API v1 data."
  (let ((out (copy-sequence item)) (req (plist-get item :request)))
    (dolist (k '(:hypothesis :answer :aliases :tags :rejected))
      (setq out (plist-put out k (vconcat (plist-get item k)))))
    (setq out (plist-put out :suspended (if (plist-get item :suspended) t :false))
          out (plist-put out :reasons (vconcat (mapcar #'symbol-name (plist-get item :reasons))))
          out (plist-put out :recent-wrong
                         (vconcat (mapcar (lambda (w)
                                            (plist-put (copy-sequence w) :source
                                                       (symbol-name (plist-get w :source))))
                                          (plist-get item :recent-wrong))))
          out (plist-put out :request
                         (and req (plist-put (copy-sequence req) :state
                                             (symbol-name (plist-get req :state))))))
    (gnosis-agent-study--linked out :id)))

(cl-defun gnosis-agent-study-weak (&key topics tag threshold limit)
  "Return API v1 weak-node summary filtered by TOPICS, TAG, THRESHOLD and LIMIT."
  (require 'gnosis-weak)
  (let* ((nodes (gnosis-weak-nodes topics threshold))
         (filtered (if tag (gnosis-agent-study--filter-weak-by-tag nodes tag) nodes)))
    (list :api-version 1 :total (length filtered)
          :nodes (gnosis-agent-study--weak-json filtered limit))))

(cl-defun gnosis-agent-study-schedule (&key limit fit)
  "Return read-only learner schedule with LIMIT weakest nodes and optional FIT.
Refuses a missing collection rather than creating one.  Computes the FSRS
parameter fit only when FIT is non-nil."
  (let ((limit (or limit gnosis-agent-study--schedule-weak)))
    (unless (and (integerp limit) (> limit 0))
      (user-error "limit must be a positive integer"))
    (require 'gnosis-review)
    (require 'gnosis-weak)
    (let* ((db (gnosis-card-collection))
           (weak (gnosis-weak-nodes)))
      (list :api-version 1 :today (gnosis--today-int)
            :due (gnosis-review-count-due) :overdue (gnosis-review-count-overdue)
            :retention (gnosis-scheduler-active-retention db)
            :exams (vconcat (gnosis-exam-status db))
            :weak-total (length weak)
            :weak (gnosis-agent-study--weak-json weak limit)
            :fit (and fit (gnosis-agent-study--fit-json
                           (gnosis-scheduler-fit-parameters db)))))))

(cl-defun gnosis-agent-study-leeches (&key ids tag topic include-suspended limit)
  "Return API v1 leech summary filtered by IDS, TAG, TOPIC and LIMIT.
When INCLUDE-SUSPENDED is non-nil, include suspended leeches."
  (require 'gnosis-leech)
  (require 'gnosis-study)
  (let ((items (gnosis-leeches :ids ids :include-suspended (and include-suspended t))))
    (when tag
      (setq items (seq-filter (lambda (it) (member tag (plist-get it :tags))) items)))
    (when topic
      (let ((linked (make-hash-table :test #'eql)))
        (dolist (src (gnosis-study--topic-linked-ids (list topic)))
          (puthash (if (stringp src) (string-to-number src) src) t linked))
        (setq items (seq-filter (lambda (it) (gethash (plist-get it :id) linked)) items))))
    (list :api-version 1 :total (length items)
          :items (vconcat (mapcar #'gnosis-agent-study--leech-item
                                  (if limit (seq-take items limit) items))))))

(cl-defun gnosis-agent-study-sessions (&key limit cursor kind)
  "Return one API v1 page of retained study sessions from the active database.
LIMIT defaults to 10; CURSOR and KIND are forwarded to `gnosis-agent-sessions'."
  (require 'gnosis-agent)
  (require 'gnosis-db)
  (gnosis-agent-sessions :connection (gnosis--ensure-db)
                         :limit (or limit 10) :cursor cursor :kind kind))

(defun gnosis-agent-study-close-rework-requests (drafts results)
  "Close pending leech requests for rework targets/revisions in DRAFTS and RESULTS."
  (let ((seen (make-hash-table :test #'equal)) items)
    (cl-mapc (lambda (draft result)
               (let ((target (plist-get draft :target))
                     (rev (plist-get draft :target-revision))
                     (key (plist-get result :key)))
                 (when (and (integerp target) (stringp rev) (not (string-empty-p rev)) (stringp key)
                            (member (plist-get draft :kind)
                                    '("rework-replace" "rework-split" "rework-annotate"))
                            (memq (plist-get result :status) '(added duplicate)))
                   (let ((entry (list target rev key)))
                     (unless (gethash entry seen)
                       (puthash entry t seen)
                       (push entry items))))))
             drafts results)
    (when (and items (require 'gnosis-leech nil t))
      (dolist (item (nreverse items))
        (gnosis-leech--close-requests (nth 0 item) 'proposed (nth 1 item) (nth 2 item))))))

;;; Live context snapshot (lazy: never loads unloaded Gnosis subsystems)

(defun gnosis-agent-study--context-node ()
  "Return active Org node plist at point without loading unloaded subsystems."
  (when-let* ((buf (window-buffer (selected-window))))
    (with-current-buffer buf
      (when (and (derived-mode-p 'org-mode) buffer-file-name)
        (cond
         ((and (featurep 'gnosis-agent-romacs) (fboundp 'gnosis-agent-romacs--current-node))
          (gnosis-agent-romacs--current-node))
         ((and (featurep 'gnosis-org) (fboundp 'gnosis-org-get-id))
          (when-let* ((id (gnosis-org-get-id)))
            (list :id id
                  :title (or (ignore-errors (car (gnosis-org-get-data--topic)))
                             (file-name-base buffer-file-name))
                  :file (expand-file-name buffer-file-name)))))))))

(defun gnosis-agent-study--context-models ()
  "Return summary vector of open 3D viewers when `gnosis-model-explore' is loaded."
  (when (and (featurep 'gnosis-model-explore) (fboundp 'gnosis-model-explore-viewers))
    (when-let* ((ids (gnosis-model-explore-viewers)))
      (vconcat
       (delq nil (mapcar (lambda (id)
                           (when-let* ((obs (ignore-errors (gnosis-model-explore-observe id))))
                             (list :viewer id :resource (plist-get obs :resource)
                                   :live (if (plist-get obs :live) t :false)
                                   :ready (if (plist-get obs :ready) t :false)
                                   :picks (or (plist-get obs :picks) 0))))
                         ids))))))

(defun gnosis-agent-study-context ()
  "Return live Gnosis context snapshot (`:node', `:encounter', `:models')."
  (let ((node (gnosis-agent-study--context-node))
        (encounter (when (bound-and-true-p gnosis-review--running)
                     (when (or (fboundp 'gnosis-agent-content-encounter)
                               (and (featurep 'gnosis-review)
                                    (require 'gnosis-agent-content nil t)))
                       (gnosis-agent-content-encounter))))
        (models (gnosis-agent-study--context-models)))
    (append (and node (list :node node))
            (and encounter (list :encounter encounter))
            (and models (list :models models)))))

(provide 'gnosis-agent-study)
;;; gnosis-agent-study.el ends here
