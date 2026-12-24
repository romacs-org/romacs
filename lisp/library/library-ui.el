;;; library-ui.el --- The Romacs Library screen  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; `*Library*' screen over `romacs-list-rows', `library-ui-home',
;; `romacs-ui-card', `romacs-key-hint', and `romacs-complete'.
;; Home lives in `library-ui-home.el'.  Results stay plain single-line rows
;; over `library-rows' with a full-row selection box that keeps tag chips
;; shaped on top, right-aligned dim place before year, exact/bounded count at
;; the right end of the search line, and a quiet preview card with Gnosis links.

;;; Code:

(require 'cl-lib)
(require 'library)
(require 'library-manuals)
(require 'library-ui-home)
(require 'keymap-popup)
(require 'romacs-key-hint)
(require 'romacs-layer)
(require 'romacs-list-rows)
(require 'romacs-mode-menu)
(require 'romacs-ui-card)

(declare-function romacs-manuals "romacs-manuals" ())
(declare-function info "info" (&optional file-or-node buffer))
(declare-function hl-line-mode "hl-line" (&optional arg))
(defvar romacs-complete-preselect)
(defvar romacs-complete-count-format)

;;;; Customization & state

;;;###autoload
(defcustom library-info-command 'library-ui
  "What `library-info-dispatch' (`C-h i') opens."
  :type '(choice (const :tag "Romacs Library" library-ui)
                 (const :tag "Romacs Manuals" romacs-manuals)
                 (const :tag "Classic GNU Info" info))
  :group 'library-ui)

(defcustom library-ui-inline-preview-max 12
  "Maximum result count for showing the preview card inline below results."
  :type 'natnum
  :group 'library-ui)

(defcustom library-ui-preview t
  "When non-nil, show a preview card for the selected result item."
  :type 'boolean
  :group 'library-ui)

(defvar library-backlinks-functions nil
  "Hook called with item ID; returns `(:nodes :themata :titles)' or nil.")

(defvar-local library-ui--query "" "Active query text; empty shows Home.")
(defvar-local library-ui--prompting nil "Non-nil while `library-ui-filter' prompt is open.")
(defvar-local library-ui--parsed nil "Last parsed query plist.")
(defvar-local library-ui--total 0 "Total item count across the library.")
(defvar-local library-ui--counts nil "Unfiltered `(:types :tags :sources)'.")
(defvar-local library-ui--result-meta nil "Cons `(COUNT . MORE)' for Results.")
(defvar-local library-ui--loaded nil "Cons `(ROWS . DONE-P)' yielded by `library-rows'.")
(defvar-local library-ui--count-timer nil "Idle timer for bounded result count.")
(defvar-local library-ui--count-gen 0 "Generation guard for idle count.")
(defvar-local library-ui--sel-ovs nil "Selection overlays on the active Results row.")
(defvar-local library-ui--inline-preview nil "Cons `(MARKER . PATH)' or nil.")
(defvar-local library-ui--preview-popup nil "Cons `(OPEN-P . BUFFER)'.")

;;;; Result rows & preview card

(defun library-ui--highlight-matches (title words &optional regexp)
  "Return TITLE with query WORDS (or precompiled REGEXP) marked."
  (let* ((out (copy-sequence (or title "")))
         (ws (unless regexp (cl-remove-if-not (lambda (w) (and (stringp w) (length> w 0))) words)))
         (pat (or regexp (and ws (regexp-opt (mapcar #'downcase ws))))))
    (when (and pat (length> out 0))
      (let* ((folded (library-query-fold out))
             (hay (if (= (length folded) (length out)) folded (downcase out)))
             (pos 0))
        (while (string-match pat hay pos)
          (add-face-text-property (match-beginning 0) (match-end 0) 'library-ui-match nil out)
          (setq pos (match-end 0)))))
    out))

(defun library-ui--row-ctx (words width)
  "Precompute per-page formatting context for result rows of WIDTH."
  (let* ((tag-room (when (>= width 66) (max 12 (min 34 (/ width 3)))))
         (ycol (cond (tag-room (- width tag-room 8)) ((>= width 44) (- width 8)) (t (- width 3))))
         (show-place (>= width 60))
         (ws (cl-remove-if-not (lambda (w) (and (stringp w) (length> w 0))) words))
         (sp (lambda (col) (propertize " " 'display `(space :align-to ,col)))))
    (list :re (and ws (regexp-opt (mapcar #'downcase ws))) :width width
          :tag-room tag-room :title-room (max 10 (- (if show-place (- ycol 14) ycol) 7))
          :show-place show-place :year-col ycol
          :year-sp (when (>= width 44) (funcall sp ycol))
          :tag-sp (when tag-room (funcall sp (+ ycol 7)))
          :icons (make-hash-table :test #'eq) :tags (make-hash-table :test #'equal))))

(defun library-ui--row-tags (tags ctx)
  "Format borderless soft-fill tag chips for TAGS within CTX."
  (when-let* ((room (and tags (plist-get ctx :tag-room))) (cache (plist-get ctx :tags)))
    (romacs-ui-fit-chips
     (mapcar (lambda (tg)
               (or (gethash tg cache)
                   (puthash tg (concat (propertize
                                        (romacs-ui-tag tg :face 'library-ui-tag-surface :edge nil)
                                        'library-ui-tag t)
                                       " ")
                            cache)))
             tags)
     room)))

(defun library-ui--result-row (item words width &optional ctx)
  "Format a single plain result line for ITEM matching WORDS in WIDTH."
  (let* ((ctx (or ctx (library-ui--row-ctx words width)))
         (type (plist-get item :type))
         (icon (or (gethash type (plist-get ctx :icons))
                   (puthash type (let ((s (library-ui--icon type 'romacs-ui-accent)))
                                   (if (string-empty-p s) " " s))
                            (plist-get ctx :icons))))
         (title (library-ui--highlight-matches
                 (or (plist-get item :title) (plist-get item :path) "") words (plist-get ctx :re)))
         (place (and (plist-get ctx :show-place) (not (plist-get item :done))
                     (library-place-text item)))
         (year (plist-get item :year))
         (chips (library-ui--row-tags (plist-get item :tags) ctx)))
    (concat "   " icon "  " (romacs-truncate title (plist-get ctx :title-room))
            (when place
              (let* ((pstr (romacs-truncate place 11))
                     (pcol (- (plist-get ctx :year-col) 3 (string-width pstr))))
                (concat (propertize " " 'display `(space :align-to ,pcol))
                        (propertize pstr 'face 'library-ui-muted))))
            (when (and (integerp year) (plist-get ctx :year-sp))
              (concat (plist-get ctx :year-sp)
                      (propertize (number-to-string year) 'face 'library-ui-muted)))
            (when (and chips (length> chips 0)) (concat (plist-get ctx :tag-sp) chips)))))

(defun library-ui--preview-place (item)
  "Detailed reading place for ITEM, including total when known."
  (let-alist (plist-get item :place)
    (cond
     ((and (integerp .page) (integerp .pages) (> .pages 0))
      (format "Left at p. %d of %d" .page .pages))
     ((and (integerp .part) (integerp .parts-count) (> .parts-count 0))
      (let ((base (library-place-text item)))
        (format "Left at part %d of %d%s" (1+ .part) .parts-count
                (if base (concat " · " base) ""))))
     ((when-let* ((p (library-place-text item))) (concat "Left at " p))))))

(defun library-ui--backlinks-line (item width)
  "Build neutral Gnosis backlinks line for ITEM (one glyph per kind), or nil."
  (when-let* ((id (plist-get item :id))
              (data (run-hook-with-args-until-success 'library-backlinks-functions id)))
    (let* ((pill (lambda (role xs sg pl)
                   (when xs
                     (let ((ic (library-ui--icon role 'library-ui-muted)) (n (length xs)))
                       (romacs-ui-tag (string-trim (format "%s %d %s" ic n (if (= n 1) sg pl)))
                                      :face 'library-ui-tag-surface)))))
           (np (funcall pill 'scratch (plist-get data :nodes) "note" "notes"))
           (cp (funcall pill 'study (plist-get data :themata) "card" "cards"))
           (names (and (plist-get data :titles) (string-join (plist-get data :titles) ", ")))
           (room (max 8 (- width 14 (if np (string-width np) 0) (if cp (string-width cp) 0)))))
      (when (or np cp)
        (string-join (delq nil (list np (and names (length> names 0) (romacs-truncate names room))
                                     cp))
                     "  ")))))

(defun library-ui--preview-card (item width)
  "Build a quiet `romacs-ui-card' with left accent rail previewing ITEM."
  (let* ((type (plist-get item :type))
         (icon (if (eq library-icons 'emoji) (library-ui--icon type) (library-type-get type :icon)))
         (label (and type (library-type-get type :label)))
         (src (plist-get item :source))
         (dup (and label (list (downcase label) (downcase (library-type-get type :plural)))))
         (meta (string-join (delq nil (list (when (integerp (plist-get item :year))
                                              (number-to-string (plist-get item :year)))
                                            label (and src (not (member (downcase src) dup)) src)
                                            (when (plist-get item :tags)
                                              (string-join (plist-get item :tags) ", "))))
                            " · "))
         (prog (library-progress item))
         (bw (max 10 (- width 8)))
         (body (delq nil (list (plist-get item :cover)
                               (and (length> meta 0) (propertize meta 'face 'library-ui-muted))
                               (if (plist-get item :done)
                                   (propertize "Finished" 'face 'romacs-ui-success)
                                 (library-ui--preview-place item))
                               (and (numberp prog) (romacs-ui-progress prog bw))
                               (library-ui--backlinks-line item width)
                               (romacs-ui-rule :width bw))))
         (footer (romacs-key-hints '((library-ui-cite . "cite") (library-ui-done . "done")
                                     (library-ui-tag . "tag"))
                                   'romacs-ui-card-note (max 20 bw))))
    (romacs-ui-card (if body (string-join body "\n") " ")
                    :head (romacs-ui-card-head
                           (or (plist-get item :title) (plist-get item :path) "")
                           :look 'accent :icon icon)
                    :footer footer :look 'accent :quiet t :inset 2 :id 'library-preview)))

;;;; Exact & bounded result count

(defun library-ui--fast-count (parsed)
  "Return O(1) stored count for an unfiltered query or lone positive field."
  (pcase (plist-get parsed :terms)
    ('nil library-ui--total)
    (`(,term)
     (let ((vals (plist-get term :values)))
       (when (and (not (plist-get term :not)) (= (length vals) 1))
         (pcase (plist-get term :field)
           ("type" (or (cdr (assq (car vals) (plist-get library-ui--counts :types))) 0))
           ("tag" (when (stringp (car vals))
                    (or (cdr (assoc (car vals) (plist-get library-ui--counts :tags))) 0)))
           ("in" (or (cdr (assoc (car vals) (plist-get library-ui--counts :sources))) 0))))))))

(defun library-ui--cancel-count ()
  "Cancel any pending idle count timer."
  (cl-incf library-ui--count-gen)
  (when (timerp library-ui--count-timer) (cancel-timer library-ui--count-timer))
  (setq library-ui--count-timer nil))

(defun library-ui--patch-search-line (count &optional capped)
  "Update the Results search line in-place to display COUNT."
  (save-excursion
    (when-let* ((pos (text-property-any (point-min) (point-max) 'romacs-list-id 'chrome-search)))
      (goto-char pos)
      (let* ((bol (pos-bol)) (row (get-text-property bol 'romacs-list-row))
             (right (library-ui--search-right library-ui--query library-ui--parsed
                                              count capped library-ui--prompting))
             (line (library-ui--search-line library-ui--query library-ui--parsed
                                            (library-ui--body-width) right library-ui--prompting))
             (inhibit-read-only t))
        (with-silent-modifications
          (delete-region bol (pos-eol))
          (insert (propertize line 'romacs-list-id 'chrome-search 'romacs-list-row row)))))))

(defun library-ui--run-idle-count (buf gen parsed)
  "Run bounded count for PARSED in BUF if GEN is still current."
  (when (and (buffer-live-p buf) (not (input-pending-p)))
    (with-current-buffer buf
      (when (and (= gen library-ui--count-gen) (length> library-ui--query 0))
        (setq library-ui--count-timer nil)
        (let* ((exact (and (cdr library-ui--loaded) (car library-ui--loaded)))
               (n (or exact (library-count parsed library-ui-filter-limit))))
          (when (and (integerp n) (not (input-pending-p)))
            (setq library-ui--result-meta (cons n (cdr library-ui--result-meta)))
            (library-ui--patch-search-line n (null exact))))))))

;;;; Results view over `romacs-list-rows' & `library-rows'

(defun library-ui--prefix-rows (query parsed width count &optional prompting)
  "Prefix chrome rows for Results view (always 3 rows so results never shift)."
  (let ((right (library-ui--search-right query parsed count nil prompting)))
    (list (vector 'chrome-top "")
          (vector 'chrome-search (library-ui--search-line query parsed width right prompting))
          (vector 'chrome-gap1 ""))))

(defun library-ui--first-page (wrapped page st)
  "Build the initial Results page for WRAPPED rows from PAGE and state ST."
  (pcase-let (((map :more :stamp :last) page)
              ((map :query :parsed :ctx :fast :buf :prompting) st))
    (if (and (null wrapped) more last)
        (list :rows nil :first '(header . 0) :last (cons 'sql last) :less nil :more t :stamp stamp)
      (let* ((known (or (and (not more) (length wrapped)) fast))
             (msg "   No matching items. Press / to edit or DEL for Home.")
             (empty (list (vector 'chrome-empty (propertize msg 'face 'library-ui-muted))))
             (all (append (library-ui--prefix-rows query parsed (plist-get ctx :width)
                                                   known prompting)
                          (or wrapped empty))))
        (when (buffer-live-p buf)
          (with-current-buffer buf
            (setq library-ui--loaded (cons (length wrapped) (not more))
                  library-ui--result-meta (cons known more))
            (when (and more (null known))
              (library-ui--cancel-count)
              (setq library-ui--count-timer
                    (run-with-idle-timer 0.15 nil #'library-ui--run-idle-count
                                         buf library-ui--count-gen parsed)))))
        (list :rows all :first '(header . 0)
              :last (if wrapped (cons 'sql last) `(header . ,(1- (length all))))
              :less nil :more more :stamp stamp)))))

(defun library-ui--ask-slice (inner st view anchor n land)
  "Ask INNER for ANCHOR using render state ST, keeping the search line at top."
  (pcase-let* ((page (romacs-rows-ask inner view anchor (if (eq anchor 'first) (min n 60) n) land))
               ((map :query :parsed :ctx :fast :buf :prompting) st)
               (w (plist-get ctx :width)) (words (plist-get parsed :words))
               (wrapped (mapcar (lambda (r)
                                  (let ((it (library-row-item r)))
                                    (vector (or (plist-get it :path) (car r))
                                            (library-ui--result-row it words w ctx) it r)))
                                (and (romacs-rows-page-p page) (plist-get page :rows)))))
    (if (or (eq anchor 'first) (and (eq (car-safe anchor) 'after) (null (cadr anchor))))
        (library-ui--first-page wrapped page st)
      (pcase-let* (((map :more :less :first :last :stamp) page)
                   (hdr (and (not less) (or (eq anchor 'last) (eq (car-safe anchor) 'before))
                             (library-ui--prefix-rows
                              query parsed w (or fast (and (not more) (length wrapped)))
                              prompting))))
        (when (and (eq (car-safe anchor) 'after) (buffer-live-p buf))
          (with-current-buffer buf
            (when library-ui--loaded
              (setcar library-ui--loaded (+ (car library-ui--loaded) (length wrapped)))
              (unless more (setcdr library-ui--loaded t)))))
        (list :rows (if hdr (append hdr wrapped) wrapped)
              :first (if hdr '(header . 0) (cons 'sql first)) :last (cons 'sql last)
              :less (unless hdr less) :more more :stamp stamp)))))

(defun library-ui--render-results (&optional keep)
  "Render Results view for `library-ui--query' via `romacs-list-rows'."
  (library-ui--cancel-count)
  (library-ui-home-reset)
  (library-ui--clear-result-sel)
  (let* ((parsed (library-query library-ui--query))
         (inner (library-rows parsed))
         (ikey (romacs-rows-source-key inner))
         (st (list :query library-ui--query :parsed parsed :buf (current-buffer)
                   :fast (library-ui--fast-count parsed) :prompting library-ui--prompting
                   :ctx (library-ui--row-ctx (plist-get parsed :words) (library-ui--body-width))))
         (src (romacs-rows-source
               (lambda (view anchor n land)
                 (if-let* ((ia (pcase anchor
                                 ((or 'first `(at ,(pred symbolp) . ,_)) 'first)
                                 (`(,(and d (or 'after 'before 'at)) ,id sql . ,k) `(,d ,id . ,k))
                                 ('last 'last))))
                     (library-ui--ask-slice inner st view ia n land)
                   '(:rows nil :first (header . 0) :last (header . 0) :less nil :more nil)))
               :filters t
               :key (lambda (row first idx)
                      (if (and (stringp (aref row 0)) (> (length row) 3))
                          (cons 'sql (and ikey (funcall ikey (aref row 3) first idx)))
                        (cons 'header idx)))
               :current (lambda (stamp read) (romacs-rows-current-p inner stamp read)))))
    (setq library-ui--parsed parsed
          romacs-list-rows-columns '(("Row" 1 nil))
          romacs-list-rows-limit library-ui-filter-limit)
    (library-ui--drop-inline-preview)
    (romacs-list-rows-show src nil keep)
    (library-ui--sync-selection)))

;;;; Selection & preview sync

(defconst library-ui--row-sel-box
  (romacs-ui-row-box 'library-row 'library-ui-row-selected :edge nil :radius 0 :bleed '(0 . 0))
  "Full-row calm selection box for the active Results row.")

(defun library-ui--clear-result-sel ()
  "Delete active Results row and nested tag selection overlays."
  (mapc #'delete-overlay library-ui--sel-ovs)
  (setq library-ui--sel-ovs nil))

(defun library-ui--highlight-result-row ()
  "Draw calm full-row selection box while keeping tag chips shaped on top."
  (when (bound-and-true-p hl-line-mode) (hl-line-mode -1))
  (library-ui--clear-result-sel)
  (when (library-ui--current-item)
    (let* ((bol (pos-bol)) (eol (pos-eol))
           (row-ov (make-overlay bol eol))
           (ovs (list row-ov))
           (at bol) (idx 0))
      (overlay-put row-ov 'priority -40)
      (overlay-put row-ov 'romacs-block library-ui--row-sel-box)
      (while (setq at (text-property-any at eol 'library-ui-tag t))
        (let* ((end (next-single-property-change at 'library-ui-tag nil eol))
               (ov (make-overlay at end))
               (tag-box (romacs-ui-row-box (list 'library-sel-tag idx) 'library-ui-tag-selected
                                           :edge nil :extent 'inline :radius 9 :bleed '(0 . -3))))
          (overlay-put ov 'priority -30)
          (overlay-put ov 'romacs-block (list library-ui--row-sel-box tag-box))
          (push ov ovs)
          (setq at end idx (1+ idx))))
      (setq library-ui--sel-ovs ovs))))

(defun library-ui--drop-inline-preview ()
  "Remove inline preview card text from the buffer, if present."
  (when-let* ((m (car library-ui--inline-preview)) (pos (and (markerp m) (marker-position m))))
    (when (<= pos (point-max))
      (let ((inhibit-read-only t)) (with-silent-modifications (delete-region pos (point-max)))))
    (set-marker m nil))
  (setq library-ui--inline-preview nil))

(defun library-ui--current-item ()
  "Return the Library item plist at point, or nil."
  (if (string-empty-p library-ui--query)
      (when-let* ((stop (library-ui-home-stop-at)) ((eq (plist-get stop :kind) 'card)))
        (plist-get stop :item))
    (when-let* ((row (romacs-list-row)) (cells (plist-get row :cells))
                ((and (vectorp cells) (stringp (aref cells 0)))))
      (or (and (> (length cells) 2) (aref cells 2)) (library-item (aref cells 0))))))

(defun library-ui--inline-preview-p ()
  "Whether Results view shows the preview card inline below results."
  (and library-ui-preview (length> library-ui--query 0) library-ui--result-meta
       (not (cdr library-ui--result-meta))
       (<= 1 (or (car library-ui--result-meta) 0) library-ui-inline-preview-max)))

(defun library-ui--sync-preview (item)
  "Sync inline and floating preview cards for ITEM."
  (let ((path (plist-get item :path)))
    (cond
     ((not (and item (library-ui--inline-preview-p))) (library-ui--drop-inline-preview))
     ((not (and (equal path (cdr library-ui--inline-preview))
                (markerp (car library-ui--inline-preview))
                (marker-position (car library-ui--inline-preview))))
      (library-ui--drop-inline-preview)
      (save-excursion
        (goto-char (point-max))
        (let ((inhibit-read-only t) (start (point))
              (card (library-ui--preview-card item (library-ui--body-width))))
          (with-silent-modifications (insert "\n\n" (propertize card 'library-ui-preview t) "\n"))
          (setq library-ui--inline-preview (cons (copy-marker start) path)))))))
  (let ((buf (cdr library-ui--preview-popup)))
    (if (not (and (car library-ui--preview-popup) item (display-graphic-p) (not noninteractive)))
        (when (buffer-live-p buf) (romacs-layer-hide buf))
      (let* ((win (or (get-buffer-window (current-buffer) t) (selected-window)))
             (w (max 36 (min 84 (- (window-body-width win) 4))))
             (buf (if (buffer-live-p buf) buf
                    (setcdr library-ui--preview-popup (get-buffer-create " *library-preview*")))))
        (with-current-buffer buf
          (let ((inhibit-read-only t))
            (erase-buffer)
            (setq-local cursor-type nil truncate-lines t)
            (insert "\n" (library-ui--preview-card item w) "\n")))
        (romacs-layer-show buf `(window-bottom ,win) :kind 'card :columns w)))))

(defun library-ui--sync-selection (&rest _)
  "Sync selection highlight and preview card for Home or Results."
  (when (derived-mode-p 'library-ui-mode)
    (when (bound-and-true-p hl-line-mode) (hl-line-mode -1))
    (if (string-empty-p library-ui--query)
        (progn (library-ui--clear-result-sel) (library-ui-home-sync-selection))
      (library-ui-home-clear-selection)
      (library-ui--highlight-result-row))
    (library-ui--sync-preview (library-ui--current-item))))

;;;; Completion table

(defun library-ui--complete-rows (cands meta)
  "Format completion CANDS using META `(COUNT . ICON)' with right-aligned counts."
  (let* ((max-name (apply #'max 0 (mapcar #'string-width cands)))
         (cnts (mapcar (lambda (c) (if-let* ((n (car (gethash c meta))) ((integerp n)))
                                       (library-ui--count n) ""))
                       cands))
         (max-cnt (apply #'max 0 (mapcar #'string-width cnts))))
    (cl-mapcar
     (lambda (cand cnt-s)
       (let* ((glyph (library-ui--icon (cdr (gethash cand meta)) 'romacs-ui-accent))
              (pad (+ 3 (- max-name (string-width cand)) (- max-cnt (string-width cnt-s)))))
         (list cand (if (string-empty-p glyph) "  " (concat glyph " "))
               (if (string-empty-p cnt-s) ""
                 (concat (make-string pad ?\s) (propertize cnt-s 'face 'library-ui-muted))))))
     cands cnts)))

(defun library-ui--complete-table ()
  "Return a completion table backed by `library-query-complete'."
  (let ((meta (make-hash-table :test #'equal)))
    (lambda (string pred action)
      (pcase-let* ((`(,beg ,end ,cands) (library-query-complete string (length string)))
                   (beg (or beg (length string))) (end (or end (length string)))
                   (values (mapcar #'car cands)))
        (pcase action
          ('metadata
           `(metadata (category . library-query) (display-sort-function . identity)
                      (affixation-function . ,(lambda (cs) (library-ui--complete-rows cs meta)))))
          (`(boundaries . ,suffix)
           `(boundaries ,beg . ,(or (string-match-p "[[:space:]]" suffix) (length suffix))))
          (_
           (clrhash meta)
           (dolist (e cands) (puthash (car e) (cons (cadr e) (caddr e)) meta))
           (let ((tok (substring string beg (min end (length string)))))
             (pcase action
               ('nil (if (member tok values) t tok))
               ('t (if pred (seq-filter pred values) values))
               ('lambda (and (member tok values) t))))))))))

(defun library-ui--complete-style-try (string _table _pred point)
  "Keep STRING as typed with point at POINT."
  (cons string point))

(defun library-ui--complete-style-all (string table pred point)
  "Return every candidate TABLE computes for STRING's token at POINT."
  (when-let* ((before (substring string 0 point)) (all (all-completions before table pred)))
    (nconc all (car (completion-boundaries before table pred "")))))

(add-to-list 'completion-styles-alist
             '(library-ui--complete-style library-ui--complete-style-try
                                          library-ui--complete-style-all "Library query tokens."))
(add-to-list 'completion-category-defaults '(library-query (styles library-ui--complete-style)))

;;;; Navigation, filtering & commands

(defun library-ui--stop-p (row)
  "Whether row motion stops on Results ROW."
  (stringp (cond ((vectorp row) (aref row 0)) ((listp row) (plist-get row :id)))))

(defun library-ui--load-counts ()
  "Refresh cached unfiltered counts (constant cost in core)."
  (let ((types (library-count-by 'type)))
    (setq library-ui--counts (list :types types :tags (library-count-by 'tag)
                                   :sources (library-count-by 'source))
          library-ui--total (cl-loop for (_ . cnt) in types sum cnt))))

(defun library-ui--teardown ()
  "Clean up timers, overlays, and floating preview card."
  (library-ui--cancel-count)
  (library-ui-home-reset)
  (library-ui--clear-result-sel)
  (library-ui--drop-inline-preview)
  (when-let* ((buf (cdr library-ui--preview-popup)) ((buffer-live-p buf)))
    (romacs-layer-hide buf)
    (kill-buffer buf)))

(defun library-ui--set-query (query &optional keep)
  "Switch `*Library*' to QUERY (empty string for Home)."
  (setq library-ui--query (string-trim (or query "")))
  (if (string-empty-p library-ui--query)
      (let* ((wins (romacs-list-windows (current-buffer)))
             (height (if wins (apply #'max (mapcar #'window-body-height wins)) 36)))
        (library-ui--teardown)
        (setq library-ui--preview-popup nil library-ui--result-meta nil
              library-ui--loaded nil library-ui--parsed nil
              romacs-list-drawn-width (romacs-list-columns (current-buffer)))
        (romacs-list-rows-show (romacs-rows-sequence []))
        (library-ui-home-render library-ui--counts library-ui--total
                                (library-ui--body-width) height
                                (romacs-key-hints '((library-ui-filter . "filter"))
                                                  'library-ui-muted)
                                keep))
    (library-ui--render-results keep))
  (force-mode-line-update))

(defun library-ui-filter ()
  "Filter the Library live with completion for `type:', `tag:', `is:', `in:'."
  (interactive nil library-ui-mode)
  (let* ((buf (current-buffer)) (before library-ui--query) (shown before) (done nil)
         (apply-live (lambda (text)
                       (when (buffer-live-p buf)
                         (with-current-buffer buf
                           (let ((trimmed (string-trim text)))
                             (unless (equal trimmed shown)
                               (setq shown trimmed)
                               (library-ui--set-query trimmed))))))))
    (setq library-ui--prompting t)
    (unwind-protect
        (let ((res (minibuffer-with-setup-hook
                       (lambda ()
                         (setq-local romacs-complete-preselect 'prompt)
                         (add-hook 'post-command-hook
                                   (lambda ()
                                     (with-demoted-errors "Library filter: %S"
                                       (funcall apply-live (minibuffer-contents-no-properties))))
                                   nil t))
                     (let ((romacs-complete-count-format nil))
                       (completing-read "Library: " (library-ui--complete-table)
                                        nil nil before 'library-ui-query-history)))))
          (setq library-ui--prompting nil done t)
          (if (equal (string-trim res) shown)
              (when (and (length> library-ui--query 0) (plist-get library-ui--parsed :unknown))
                (library-ui--patch-search-line (car library-ui--result-meta)))
            (funcall apply-live res)))
      (when (buffer-live-p buf) (with-current-buffer buf (setq library-ui--prompting nil)))
      (unless done (funcall apply-live before)))))

(defun library-ui-home ()
  "Return to the Library Home view."
  (interactive nil library-ui-mode)
  (library-ui--load-counts)
  (library-ui--set-query ""))

(defun library-ui-down (&optional n)
  "Move down N rows."
  (interactive "p" library-ui-mode)
  (if (string-empty-p library-ui--query) (library-ui-home-move (or n 1) 0)
    (romacs-list-next (or n 1))))

(defun library-ui-up (&optional n)
  "Move up N rows."
  (interactive "p" library-ui-mode)
  (if (string-empty-p library-ui--query) (library-ui-home-move (- (or n 1)) 0)
    (romacs-list-previous (or n 1))))

(defun library-ui-right (&optional n)
  "Move right N cells, chips, or cards on Home."
  (interactive "p" library-ui-mode)
  (when (string-empty-p library-ui--query) (library-ui-home-move 0 (or n 1))))

(defun library-ui-left (&optional n)
  "Move left N cells, chips, or cards on Home."
  (interactive "p" library-ui-mode)
  (when (string-empty-p library-ui--query) (library-ui-home-move 0 (- (or n 1)))))

(defun library-ui-step (&optional dir)
  "Step sequentially by DIR (1 or -1) through stops."
  (interactive nil library-ui-mode)
  (let ((dir (or dir 1)))
    (if (string-empty-p library-ui--query) (library-ui-home-step dir)
      (if (> dir 0) (romacs-list-next 1) (romacs-list-previous 1)))))

(defun library-ui-previous-stop ()
  "Step to the previous stop."
  (interactive nil library-ui-mode)
  (library-ui-step -1))

(defun library-ui-open (&optional event)
  "Act on the chip, card, subject, manual, source, or result row at point."
  (interactive (list last-nonmenu-event) library-ui-mode)
  (when (mouse-event-p event) (posn-set-point (event-end event)))
  (let ((stop (or (get-text-property (point) 'library-ui-stop)
                  (and (string-empty-p library-ui--query) (library-ui-home-stop-at)))))
    (pcase (plist-get stop :kind)
      ('filter (library-ui-filter))
      ((or 'chip 'subject 'source) (library-ui--set-query (plist-get stop :query)))
      ('manual (library-manuals-open-romacs (plist-get stop :section)))
      ('card (let ((it (plist-get stop :item)))
               (library-open (or (plist-get it :id) (plist-get it :path)))))
      (_ (if-let* ((it (library-ui--current-item)))
             (library-open (or (plist-get it :id) (plist-get it :path)))
           (user-error "Nothing to open here"))))))

(defun library-ui--need-id ()
  "Return the selected item's persistent ID or signal `user-error'."
  (let ((it (or (library-ui--current-item) (user-error "No library item selected"))))
    (or (plist-get it :id) (library-id (plist-get it :path)))))

(defun library-ui-toggle-preview ()
  "Toggle the preview card for the selected item."
  (interactive nil library-ui-mode)
  (if (library-ui--inline-preview-p)
      (progn (setq library-ui-preview (not library-ui-preview)) (library-ui--sync-selection))
    (setq library-ui--preview-popup
          (cons (not (car library-ui--preview-popup)) (cdr library-ui--preview-popup)))
    (library-ui--sync-preview (library-ui--current-item)))
  (force-mode-line-update))

(defun library-ui-cite ()
  "Copy a `library:' Org link for the item at point."
  (interactive nil library-ui-mode)
  (let ((link (library-link (library-ui--need-id))))
    (kill-new link)
    (message "Copied %s" link)))

(defun library-ui-done (&optional undo)
  "Mark the selected item done, or with UNDO mark it active."
  (interactive "P" library-ui-mode)
  (library-done (library-ui--need-id) undo)
  (library-ui--redraw t))

(defun library-ui-tag (add remove)
  "Add tags ADD and remove tags REMOVE on the selected item."
  (interactive
   (progn (library-ui--need-id)
          (list (split-string (read-string "Add tags (space-separated): ") nil t)
                (split-string (read-string "Remove tags (space-separated): ") nil t)))
   library-ui-mode)
  (library-tag (library-ui--need-id) add remove)
  (library-ui--redraw t))

(defun library-ui-add (path title &optional type)
  "Add PATH (file, folder, or URL) with TITLE and optional TYPE."
  (interactive
   (list (read-string "File, folder, or URL: ") (read-string "Title: ")
         (let ((c (completing-read "Type (optional): "
                                   (mapcar (lambda (e) (symbol-name (car e))) library-types))))
           (unless (string-empty-p c) (intern c))))
   library-ui-mode)
  (let ((norm (if (string-match-p "\\`[[:alpha:]][[:alnum:]+.-]*:" path) path
                (expand-file-name path))))
    (apply #'library-add norm title (and type (list :type type)))
    (library-ui--redraw t)))

(defun library-ui-refresh ()
  "Refresh all configured Library sources in background workers."
  (interactive nil library-ui-mode)
  (library-refresh)
  (message "Refreshing library sources..."))

(defun library-ui--redraw (&optional _changed)
  "Redraw `*Library*' for the current width and data."
  (library-ui--load-counts)
  (library-ui--set-query library-ui--query t))

(defun library-ui--on-refresh ()
  "Refresh `*Library*' when a background scan finishes."
  (when-let* ((buf (get-buffer "*Library*")))
    (with-current-buffer buf
      (when (derived-mode-p 'library-ui-mode) (library-ui--redraw t)))))

(defun library-ui--header ()
  "Header line with item count and focused screen key hints."
  (let* ((lead (concat " " (propertize (format "%s items" (library-ui--count library-ui--total))
                                       'face 'bold)
                       "   "))
         (hints (cond
                 ((= library-ui--total 0)
                  '((library-ui-add . "add") (library-ui-refresh . "refresh")
                    (quit-window . "quit")))
                 ((string-empty-p library-ui--query)
                  '((library-ui-open . "open") (library-ui-filter . "filter")
                    (library-ui-refresh . "refresh") (quit-window . "quit")))
                 (t
                  '((library-ui-open . "open") (library-ui-filter . "filter")
                    (library-ui-home . "home") (library-ui-toggle-preview . "preview")
                    (quit-window . "quit"))))))
    (romacs-key-hints-after lead hints 'library-ui-muted)))

;;;; Mode & entry points

(defvar-keymap library-ui-mode-map
  :doc "Keymap for `library-ui-mode'."
  :parent romacs-list-rows-mode-map
  "n" #'library-ui-down
  "p" #'library-ui-up
  "<remap> <next-line>" #'library-ui-down
  "<remap> <previous-line>" #'library-ui-up
  "<remap> <forward-char>" #'library-ui-right
  "<remap> <backward-char>" #'library-ui-left
  "RET" #'library-ui-open
  "<mouse-2>" #'library-ui-open
  "<follow-link>" 'mouse-face
  "/" #'library-ui-filter
  "^" #'library-ui-home
  "DEL" #'library-ui-home
  "TAB" #'library-ui-step
  "<backtab>" #'library-ui-previous-stop
  "v" #'library-ui-toggle-preview
  "c" #'library-ui-cite
  "d" #'library-ui-done
  "t" #'library-ui-tag
  "a" #'library-ui-add
  "g" #'library-ui-refresh
  "?" #'romacs-mode-menu)

(keymap-popup-annotate library-ui-mode-map
  :description "Library"
  :exit-key "C-g"
  :group "Find & Browse"
  library-ui-filter "Filter & search"
  library-ui-open "Open item"
  library-ui-home "Home view"
  library-ui-toggle-preview "Toggle preview"
  :group "Organize"
  library-ui-cite "Copy link"
  library-ui-done "Mark done"
  library-ui-tag "Edit tags"
  library-ui-add "Add item"
  :group "Session"
  library-ui-refresh "Refresh sources"
  quit-window "Quit")

(keymap-set library-ui-home-mouse-map "<mouse-1>" #'library-ui-open)
(keymap-set library-ui-home-mouse-map "<mouse-2>" #'library-ui-open)

(romacs-mode-menu-register 'library-ui-mode 'library-ui-mode-map)

(define-derived-mode library-ui-mode romacs-list-rows-mode "Library"
  "Browse, filter, and resume everything in the Romacs Library.
\\{library-ui-mode-map}"
  :interactive nil
  (setq-local romacs-list-redraw-function #'library-ui--redraw
              romacs-list-shown-function #'library-ui--redraw
              romacs-list-filter-lighter-function #'ignore
              romacs-list-rows-filter-command #'library-ui-filter
              romacs-list-stop-function #'library-ui--stop-p
              romacs-list-empty-function
              (lambda () (propertize "  No matching items." 'face 'library-ui-muted))
              header-line-format '((:eval (library-ui--header))))
  (dolist (pair '((romacs-list-highlight-hook . library-ui--sync-selection)
                  (post-command-hook . library-ui--sync-selection)
                  (kill-buffer-hook . library-ui--teardown)
                  (change-major-mode-hook . library-ui--teardown)
                  (text-scale-mode-hook . library-ui--redraw)))
    (add-hook (car pair) (cdr pair) nil t))
  (add-hook 'library-refresh-hook #'library-ui--on-refresh))

;;;###autoload
(defun library-ui (&optional query)
  "Open the Romacs Library screen, optionally filtered by QUERY."
  (interactive)
  (pop-to-buffer-same-window (get-buffer-create "*Library*"))
  (unless (derived-mode-p 'library-ui-mode) (library-ui-mode))
  (library-ui--load-counts)
  (library-ui--set-query (or query "")))

;;;###autoload
(defun library-info-dispatch ()
  "Open the Library, Manuals, or GNU Info per `library-info-command'."
  (interactive)
  (call-interactively library-info-command))

(provide 'library-ui)
;;; library-ui.el ends here
