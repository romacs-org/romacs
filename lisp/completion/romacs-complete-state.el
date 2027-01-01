;;; romacs-complete-state.el --- Minibuffer candidates and selection  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Portions Copyright (C) 2021-2026 Free Software Foundation, Inc.,
;; from vertico.el by Daniel Mendler, kept as the GPL requires.

;; Maintainer: Thanos Apollo <public@thanosapollo.org>
;; Keywords: convenience, files, matching, completion

;; Romacs: derived from vertico.el by Daniel Mendler
;; (https://github.com/minad/vertico), vertico commit c60d802 ("README:
;; Remove old section about Tramp"), version 2.15.

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; A completion pass reads a table, ranks and groups the matches, then
;; chooses which candidate or prompt to keep selected.  The reader installs
;; the resulting state only when the entire pass finishes.

;;; Code:

(eval-when-compile
  (require 'cl-lib)
  (require 'subr-x))

(defgroup romacs-complete nil
  "Vertical minibuffer completion in a layer over the frame."
  :group 'minibuffer
  :prefix "romacs-complete-")

(defconst romacs-complete--default-count-format '("%s" . "%s/%s"))

(defcustom romacs-complete-count-format romacs-complete--default-count-format
  "Formats for the count at the right of the prompt, or nil to hide it.
The inner format takes the selection and total.  The outer format takes
that result, or just zero when there are no matches.  With the default
format the input itself shows only the total.  Custom formats get
\"*\" for that selection."
  :type '(choice (const :tag "No candidate count" nil) (cons string string)))

(defcustom romacs-complete-group-format "%s"
  "Format string used for the group title."
  :type '(choice (const :tag "No group titles" nil) string))

;; Romacs: 12 compact rows by default (vertico: 10).
(defcustom romacs-complete-count 12
  "Maximal number of candidates to show."
  :type 'natnum)

(defcustom romacs-complete-preselect 'directory
  "Configure if the prompt or first candidate is preselected.
- prompt: Always select the prompt.
- first: Select the first candidate, allow prompt selection.
- no-prompt: Like first, but forbid selection of the prompt entirely.
- directory: Like first, but select the prompt if it is a directory."
  :type '(choice (const prompt) (const first) (const no-prompt) (const directory)))

(defcustom romacs-complete-scroll-margin 0
  "Number of lines at the top and bottom when scrolling.
The value should lie between 0 and romacs-complete-count/2."
  :type 'natnum)

(defcustom romacs-complete-cycle nil
  "Enable cycling for `romacs-complete-next' and `romacs-complete-previous'."
  :type 'boolean)

(defcustom romacs-complete-multiline
  (cons #("↲" 0 1 (face romacs-complete-multiline)) #("…" 0 1 (face romacs-complete-multiline)))
  "Replacements for multiline strings."
  :type '(cons (string :tag "Newline") (string :tag "Truncation")))

;;;; Minibuffer state

(defvar-local romacs-complete--hilit #'identity
  "Lazy candidate highlighting function.")

(defvar-local romacs-complete--index -1
  "Index of current candidate or negative for prompt selection.")

(defvar-local romacs-complete--input nil
  "Cons of last minibuffer contents and point or t.")

(defvar-local romacs-complete--candidates nil
  "Vector of ordered candidates, or nil if there are none.")

(defvar-local romacs-complete--metadata nil
  "Completion metadata.")

(defvar-local romacs-complete--base ""
  "Base string, which is concatenated with the candidate.")

(defvar-local romacs-complete--total 0
  "Length of `romacs-complete--candidates'.")

(defvar-local romacs-complete--lock-candidate nil
  "Lock-in current candidate.")

(defvar-local romacs-complete--lock-groups nil
  "Lock-in current group order.")

(defvar-local romacs-complete--titles nil
  "Group title at each candidate index, or nil without group headings.")

(defvar-local romacs-complete--groups nil
  "List of current group titles.")

(defvar-local romacs-complete--allow-prompt nil
  "Prompt selection is allowed.")

(defun romacs-complete--metadata-get (prop)
  "Return PROP from completion metadata."
  (completion-metadata-get romacs-complete--metadata prop))

(defun romacs-complete--default ()
  "Return the first default offered by this reader."
  (or (car-safe minibuffer-default) minibuffer-default))

(defun romacs-complete--query ()
  "The current input and point within it."
  (cons (minibuffer-contents-no-properties) (max 0 (- (point) (minibuffer-prompt-end)))))

(defvar-local romacs-complete-loading nil
  "Non-nil while the completion table awaits matches for this input.
An asynchronous reader can set this to the pending request to suppress
the no-match note.  On reply or error for that request, clear it and
call `romacs-complete-refresh' on the buffer.  Use `failed' instead of
nil for an error already reported.  The region clears this on exit.")

(defun romacs-complete--unmatched-p ()
  "Whether an empty result merits a note for the current query."
  (and minibuffer-completion-table (not romacs-complete-loading)
       (not (eq romacs-complete-preselect 'prompt))
       (length> (car-safe romacs-complete--input) 0)
       (equal romacs-complete--input (romacs-complete--query))))

(defvar-local romacs-complete-known-total nil
  "Total matches when the reader has loaded only part of a known result.")

(defun romacs-complete--format-count ()
  "The count to show for this selection."
  (pcase-let ((`(,outer . ,inner) romacs-complete-count-format))
    (format outer
            (cond
             ((zerop romacs-complete--total) "0")
             ((and (< romacs-complete--index 0) romacs-complete--allow-prompt
                   (equal romacs-complete-count-format romacs-complete--default-count-format))
              (number-to-string romacs-complete--total))
             (t (format inner (cond ((>= romacs-complete--index 0) (1+ romacs-complete--index))
                                    (romacs-complete--allow-prompt "*")
                                    (t "!"))
                        (or romacs-complete-known-total romacs-complete--total)))))))

(defvar-local romacs-complete--count-ov nil
  "Overlay aligning the prompt and the count on the first input line.")

(defun romacs-complete--count-gap (count room)
  "Leave the cursor at the input and align COUNT one space inside the edge.
ROOM is the space left after the input in pixels, estimated in columns."
  (let ((inhibit-read-only t))
    (ignore-errors
      (let ((height (face-attribute (get-text-property 0 'face count) :height nil 'default))
            (pixels (string-pixel-width (concat count " ") (current-buffer))))
        (when (and (or (eq height 'unspecified) (<= height (face-attribute 'default :height)))
                   (<= 1 pixels room))
          (concat (propertize " " 'cursor t)
                  (propertize " " 'display `(space :align-to (- right (,pixels))))))))))

(defvar-local romacs-complete-count-hint nil
  "Optional reader hint to the left of the count, if both fit.")

(defun romacs-complete--count-suffix ()
  "The count on the first input line, unless it would crowd the input or
\"No match\" says it (`romacs-complete--unmatched-p').
Point is at the line's end.  Include the icon indent and depth indicator."
  (when-let* ((romacs-complete-count-format)
              ((not (and (zerop romacs-complete--total) (romacs-complete--unmatched-p))))
              (width (window-body-width (minibuffer-window) t))
              (column (if face-remapping-alist (default-font-width) (frame-char-width)))
              ((and (> column 0) (<= (- (point) (point-min)) (/ width column)))))
    (let* ((count (propertize (string-trim-right (romacs-complete--format-count)) 'face 'romacs-complete-note))
           (parts (list (buffer-substring-no-properties (point-min) (point))))
           (composition-function-table nil))
      (dolist (ov (overlays-in (point-min) (point)))
        (when-let* ((prefix (overlay-get ov 'before-string)))
          (push prefix parts))
        (when (and (not (eq ov romacs-complete--count-ov)) (overlay-get ov 'after-string))
          (setq count "")))
      (when-let* (((not (string-empty-p count)))
                  (line (apply #'concat parts))
                  ((not (string-match-p "[\n\t]" count)))
                  ((not (string-match-p "[\n\t]" line)))
                  (room (- width (* column (+ 2 (string-width line))))))
        (or (when-let* ((hint romacs-complete-count-hint)
                        (both (concat hint "  " count))
                        (gap (romacs-complete--count-gap both room)))
              (concat gap both))
            (when-let* ((gap (romacs-complete--count-gap count room)))
              (concat gap count)))))))

(defun romacs-complete--align-count (indent)
  "Show INDENT before the prompt and the count after the first input line."
  (let ((ov romacs-complete--count-ov) (inhibit-field-text-motion t))
    (save-excursion
      (goto-char (point-min))
      (end-of-line)
      (move-overlay ov (point-min) (point))
      (overlay-put ov 'before-string indent)
      (overlay-put ov 'after-string (romacs-complete--count-suffix))
      (when (and (eq (char-after) ?\n) (>= (point) (minibuffer-prompt-end)) (overlay-get ov 'after-string))
        (romacs-complete--remove-face (point) (1+ (point)) 'romacs-complete-current)))))

;;;; Completion table

(defun romacs-complete--field (str pt table pred)
  "Return the field around PT in STR for TABLE and PRED."
  (let* ((before (substring str 0 pt))
         (after (substring str pt))
         ;; bug#47678: partial-completion can fail before the slashes of "~//".
         (bounds (condition-case nil
                     (completion-boundaries before table pred after)
                   (t (cons 0 (length after))))))
    (substring str (car bounds) (+ pt (cdr bounds)))))

(defvar romacs-fzf--tie-order)
(defvar romacs-fzf--snapshot-order)

(defun romacs-complete--completions (str pt table pred field history)
  "Return (CANDIDATES BASE HIGHLIGHT) for STR at PT in TABLE with PRED."
  (let* ((completion-styles (or (romacs-complete--metadata-get 'completion-styles) completion-styles))
         (ties (and history (not (romacs-complete--metadata-get 'display-sort-function))
                    (not (romacs-complete--metadata-get 'cycle-sort-function))))
         (romacs-fzf--snapshot-order
          (and ties (functionp table)
               (or (memq (romacs-complete--metadata-get 'category) '(command symbol-help))
                   (eq history 'extended-command-history))
               #'romacs-complete--ordered-names))
         (romacs-fzf--tie-order
          (and ties (not romacs-fzf--snapshot-order) (not (string-empty-p field))
               #'romacs-complete--ties)))
    (dlet ((completion-lazy-hilit t) (completion-lazy-hilit-fn nil))
      (let* ((all (completion-all-completions str table pred pt romacs-complete--metadata))
             (tail (last all))
             (base (substring str 0 (or (cdr tail) 0))))
        (when tail (setcdr tail nil))
        (list all base (or completion-lazy-hilit-fn #'identity))))))

;; Romacs: vertico calls `completion-pcm--filename-try-filter', which
;; builds its regexp with `regexp-opt' and matches every candidate on
;; every key; the candidates of one directory are the same strings from
;; key to key (`romacs-completion-candidates' keeps the listing), so each
;; is matched once per minibuffer.
(defvar-local romacs-complete--ignored nil
  "(EXTENSIONS CASE-FOLD REGEXP MEMO): the regexp of
`completion-pcm--filename-try-filter' for `completion-ignored-extensions'
EXTENSIONS and `case-fold-search' CASE-FOLD, and whether each candidate
string (by identity) matched it.")

(defun romacs-complete--filename-try-filter (all field)
  "Filter ignored names from ALL, retaining an exact match for FIELD.
Keep ALL when every name is ignored."
  (when all
    (unless (and romacs-complete--ignored
                 (equal (nth 0 romacs-complete--ignored) completion-ignored-extensions)
                 (eq (nth 1 romacs-complete--ignored) case-fold-search))
      (setq romacs-complete--ignored
            (list (copy-sequence completion-ignored-extensions) case-fold-search
                  (concat "\\(?:\\`\\.\\.?/\\|" (regexp-opt completion-ignored-extensions) "\\)\\'")
                  (make-hash-table :test #'eq))))
    (pcase-let ((`(,_ ,_ ,re ,memo) romacs-complete--ignored) (try nil) (exact nil))
      (dolist (f all)
        (let* ((known (gethash f memo 'unknown))
               (ignored (if (eq known 'unknown) (puthash f (string-match-p re f) memo) known)))
          (cond ((not ignored) (push f try))
                ((equal f field) (setq exact field)))))
      (cond ((null try) all)
            ((and exact (not (equal field ""))) (cons field (nreverse try)))
            (t (nreverse try))))))

(defun romacs-complete--remote-p (path)
  "Return t if PATH is a remote path."
  (string-match-p "\\`/[^/|:]+:" (substitute-in-file-name path)))

;;;; Candidate order

(defun romacs-complete--move-to-front (elem list)
  "Move all ELEM (also duplicates) to front of LIST."
  (if (member elem list)
      (nconc (cl-loop for x in list if (equal x elem) collect x)
             (delete elem list))
    list))

(defun romacs-complete--cycle (list n)
  "Rotate LIST to position N."
  (nconc (copy-sequence (nthcdr n list)) (seq-take list n)))

(defun romacs-complete--group-by (fun elems)
  "Return (CANDIDATES GROUPS TITLES) grouped by FUN, preserving the order in ELEMS."
  (let ((groups (make-hash-table :test #'equal)) titles first runs)
    (cl-loop for tail on elems
             for title = (funcall fun (car tail) nil)
             for group = (gethash title groups)
             do (if group
                    (progn (setcdr (cdr group) tail)
                           (setcdr group tail))
                  (puthash title (cons tail tail) groups)
                  (push title titles)))
    (setq titles (nreverse titles))
    (when-let* ((title (seq-find (lambda (key) (gethash key groups))
                                 romacs-complete--lock-groups)))
      (setq titles (romacs-complete--cycle titles (seq-position titles title))))
    (dolist (title (reverse titles))
      (let ((group (gethash title groups)))
        (setcdr (cdr group) nil)
        (when romacs-complete-group-format
          (push (make-vector (length (car group)) title) runs))
        (setcdr (cdr group) first)
        (setq first (car group))))
    (list first titles (and runs (apply #'vconcat runs)))))

;;;; Selection

(defun romacs-complete--prompt-allowed-p (str table pred require-match missing)
  "Whether STR may be selected under REQUIRE-MATCH for TABLE and PRED.
MISSING means the default is absent from the candidates for empty input."
  (and (not (eq romacs-complete-preselect 'no-prompt))
       (or missing (eq romacs-complete-preselect 'prompt) (functionp require-match)
           (memq require-match '(nil confirm confirm-after-completion))
           (test-completion str table pred))))

(defun romacs-complete--locked-index (all allow-prompt)
  "Locate the previous selection in ALL, including the prompt if ALLOW-PROMPT."
  (when romacs-complete--lock-candidate
    (if (< romacs-complete--index 0)
        (and allow-prompt -1)
      (seq-position all (aref romacs-complete--candidates romacs-complete--index)))))

(defun romacs-complete--select (index &optional lock)
  "Remember INDEX.  LOCK also preserves an explicit loss of choice."
  (setq romacs-complete--index index
        romacs-complete--lock-candidate (or lock (>= index 0) romacs-complete--allow-prompt)))

;;;; Sorting (vertico-sort.el)

(defvar-local romacs-complete-sort--history nil
  "History hash table and corresponding base string.")

(defcustom romacs-complete-sort-history-duplicate 10
  "History position shift for duplicate history elements.
The more often a duplicate element occurs in the history, the earlier it
appears in the completion list.  The shift decays exponentially with
`romacs-complete-sort-history-decay'.  Note that duplicates occur only if
`history-delete-duplicates' is disabled."
  :group 'romacs-complete-faces
  :type 'number)

(defcustom romacs-complete-sort-history-decay 10
  "Exponential decay for the position shift of duplicate elements.
The shift will decay away after `romacs-complete-sort-history-duplicate' times
`romacs-complete-sort-history-decay' history elements."
  :group 'romacs-complete-faces
  :type 'number)

(defun romacs-complete-sort--history ()
  "Recompute history hash table and return it."
  (or (and (equal (car romacs-complete-sort--history) romacs-complete--base) (cdr romacs-complete-sort--history))
      (let* ((base romacs-complete--base)
             (base-len (length base))
             (hist (and (not (eq minibuffer-history-variable t)) ;; Disabled for `t'.
                        (symbol-value minibuffer-history-variable)))
             (ht (make-hash-table :test #'equal :size (length hist)))
             (file-p (and (> base-len 0) ;; Step-wise completion, unlike `project-find-file'
                          (eq minibuffer-history-variable 'file-name-history)))
             (curr-file (when-let* ((win (and file-p (minibuffer-selected-window)))
                                    (file (buffer-file-name (window-buffer win))))
                          (abbreviate-file-name file)))
             (decay (/ -1.0 (* romacs-complete-sort-history-duplicate romacs-complete-sort-history-decay))))
        (cl-loop for elem in hist for idx from 0
                 when (and (not (equal curr-file elem))
                           (or (= base-len 0) (string-prefix-p base elem)))
                 do (let* ((sep (and file-p (string-search "/" elem base-len)))
                           (key (if (= base-len 0) elem (substring elem base-len (and sep (1+ sep)))))
                           (prior (gethash key ht))
                           (rank (cond (prior (- prior (round (* romacs-complete-sort-history-duplicate
                                                                (exp (* decay idx))))))
                                       ((= idx 0) (/ most-negative-fixnum 2))
                                       (t idx))))
                      (puthash key rank ht)))
        (cdr (setq romacs-complete-sort--history (cons base ht))))))

(defun romacs-complete-sort-history-length-alpha (candidates)
  "Sort CANDIDATES by history, length, alpha."
  (romacs-complete--recent (minibuffer--sort-by-length-alpha candidates)))

(defun romacs-complete--recent (candidates &optional bound)
  "Recent CANDIDATES first, then those in BOUND, preserving other order."
  (let ((history (and (not (eq minibuffer-history-variable t))
                      (boundp minibuffer-history-variable) (symbol-value minibuffer-history-variable)
                      (romacs-complete-sort--history)))
        recent local rest)
    (if (not (or history bound)) candidates
      (dolist (cand candidates)
        (let ((rank (and history (gethash cand history))))
          (cond (rank (push (cons rank cand) recent))
                ((and bound (gethash cand bound)) (push cand local))
                (t (push cand rest)))))
      (nconc (mapcar #'cdr (sort recent #'car-less-than-car)) (nreverse local) (nreverse rest)))))

(defun romacs-complete-sort-length-alpha (candidates)
  "Sort CANDIDATES by length, alpha."
  (minibuffer--sort-by-length-alpha candidates))

(defcustom romacs-complete-sort-function #'romacs-complete-sort-history-length-alpha
  "Default sorting function, used if no `display-sort-function' is specified."
  :group 'romacs-complete
  :type '(choice
          (const :tag "No sorting" nil)
          (const :tag "By history, length and alpha" romacs-complete-sort-history-length-alpha)
          (const :tag "By length and alpha" romacs-complete-sort-length-alpha)
          (function :tag "Custom function")))

(defcustom romacs-complete-sort-override-function nil
  "Override sort function which overrides the `display-sort-function'."
  :group 'romacs-complete
  :type '(choice (const nil) function))

(defvar-local romacs-complete--ordered nil)
(defvar romacs-complete--presorted nil
  "Bound for one pass, set only if the matcher used an ordered snapshot.")

(declare-function romacs-help-ordered-names "romacs-help-completion" (names))

(defun romacs-complete--ordered-names (names query)
  "Keep help's alphabetical opening separate from its native search list.
Commands already come sorted.  Promote history once per snapshot."
  (unless (eq names (car romacs-complete--ordered))
    (setq romacs-complete--ordered (cons names (romacs-complete--recent names))))
  (cond
   ((not (string-empty-p query)) (cdr romacs-complete--ordered))
   ((and (eq (romacs-complete--metadata-get 'category) 'symbol-help)
         (fboundp 'romacs-help-ordered-names))
    (setq romacs-complete--presorted t)
    (romacs-help-ordered-names names))
   (t
    (setq romacs-complete--presorted (eq names (nth 3 romacs-commands--kept)))
    names)))

(defun romacs-complete--ties (matches base rank)
  "Order the first screen of MATCHES by history and name within equal scores.
Reapply RANK to just those rows.  Never reorder the table's search list."
  (let* ((romacs-complete--base base)
         (top (take romacs-complete-count matches))
         (sorted (romacs-complete--recent (romacs-commands--by-name top))))
    (nconc (funcall rank sorted) (nthcdr romacs-complete-count matches))))

(defun romacs-complete--local-commands ()
  "Names bound by the invoking mode, including prefixes but excluding parents."
  (let* ((win (minibuffer-selected-window))
         (map (with-current-buffer (if win (window-buffer win) (current-buffer)) (current-local-map)))
         (pending (list map))
         (seen (make-hash-table :test #'eq))
         (bound (make-hash-table :test #'equal)))
    (while pending
      (let ((keys (pop pending)))
        (when (and (keymapp keys) (not (gethash keys seen)))
          (puthash keys t seen)
          (map-keymap-internal
           (lambda (event cmd)
             (unless (memq event '(menu-bar tool-bar remap))
               (cond ((keymapp cmd) (push cmd pending))
                     ((symbolp cmd) (puthash (symbol-name cmd) t bound)))))
           keys))))
    bound))

(defun romacs-complete--opening-order (table category sorter)
  "Which order to use before typing into TABLE of CATEGORY with SORTER."
  (cond ((eq category 'imenu) 'document)
        (sorter 'declared)
        ((eq category 'file) 'files)
        ((eq category 'command) 'commands)
        ((eq category 'symbol-help) 'names)
        ((or (obarrayp table) (hash-table-p table) (functionp table)) 'names)
        (t 'listed)))

(defvar crm-completion-table)

(defun romacs-complete--sort (all field table)
  (let* ((category (if (eq minibuffer-history-variable 'extended-command-history)
                       'command (romacs-complete--metadata-get 'category)))
         ;; Cycle order is a fallback for opening, never for a typed match.
         (sorter (or (romacs-complete--metadata-get 'display-sort-function)
                     (and (string-empty-p field) (romacs-complete--metadata-get 'cycle-sort-function)))))
    (cond
     (romacs-complete-sort-override-function (funcall romacs-complete-sort-override-function all))
     ((not (string-empty-p field)) (funcall (or sorter romacs-complete-sort-function #'identity) all))
     ((and (not sorter) (not (eq romacs-complete-sort-function #'romacs-complete-sort-history-length-alpha)))
      (funcall (or romacs-complete-sort-function #'identity) all))
     (t
      (when (eq table 'crm--collection-fn) (setq table crm-completion-table))
      (pcase (romacs-complete--opening-order table category sorter)
        ('document all)
        ('declared (romacs-complete--recent (funcall sorter all)))
        ('files (romacs-complete-sort-history-length-alpha all))
        ((and kind (or 'names 'commands))
         (romacs-complete--recent (if romacs-complete--presorted all (romacs-commands--by-name all))
                                  (and (eq kind 'commands) (romacs-complete--local-commands))))
        (_ (romacs-complete--recent all)))))))

(defun romacs-complete--order-candidates (all field file default &optional table)
  "Return (CANDIDATES GROUPS TITLES) for ALL, promoting FIELD and DEFAULT.
For FILE completion filter ignored names first and prefer FIELD's directory."
  (when file
    (setq all (romacs-complete--filename-try-filter all field)))
  (setq all (romacs-complete--sort all field table))
  (when (and (stringp default) (not (equal default "")))
    (setq all (romacs-complete--move-to-front default all)))
  (unless (equal field "")
    (when (and file (not (string-suffix-p "/" field)))
      (setq all (romacs-complete--move-to-front (concat field "/") all)))
    (setq all (romacs-complete--move-to-front field all)))
  (setq all (delete-consecutive-dups all))
  (if-let* ((group (and all (romacs-complete--metadata-get 'group-function))))
      (romacs-complete--group-by group all)
    (list all nil nil)))

(defun romacs-complete--compute (input table pred default rm &optional metadata history)
  "Return completion state for INPUT in the source buffer.
Use TABLE, PRED, DEFAULT and require-match RM.  Reuse METADATA if supplied.
DEFAULT can be a function, called after matching, as a table may set it then.
HISTORY is the reader's history variable, absent outside a reader.
Bind `completion-extra-properties' here and when preparing visible rows."
  (pcase-let* ((`(,str . ,pt) input)
               (romacs-complete--metadata (or metadata (completion-metadata (substring str 0 pt) table pred)))
               (minibuffer-history-variable (or history t))
               (field (romacs-complete--field str pt table pred))
               (file (eq 'file (romacs-complete--metadata-get 'category)))
               (romacs-complete--presorted nil)
               (`(,all ,base ,hilit) (romacs-complete--completions str pt table pred field history))
               (default (if (functionp default) (funcall default) default))
               (romacs-complete--base base)
               (`(,candidates ,groups ,titles) (romacs-complete--order-candidates all field file default table))
               (missing (and default (equal str "") (not (member default candidates))))
               (allowed (romacs-complete--prompt-allowed-p str table pred rm missing))
               (lock (romacs-complete--locked-index candidates allowed))
               (rows (and candidates (vconcat candidates))))
    `((romacs-complete--input . ,input)
      (romacs-complete--base . ,romacs-complete--base)
      (romacs-complete--metadata . ,romacs-complete--metadata)
      (romacs-complete--candidates . ,rows)
      (romacs-complete--total . ,(length rows))
      (romacs-complete--hilit . ,hilit)
      (romacs-complete--allow-prompt . ,allowed)
      (romacs-complete--lock-candidate . ,lock)
      (romacs-complete--groups . ,groups)
      (romacs-complete--titles . ,titles)
      (romacs-complete--index
       . ,(cond (lock)
                ((or missing (eq romacs-complete-preselect 'prompt) (not candidates)) -1)
                ((and file (eq romacs-complete-preselect 'directory)
                      (= (length romacs-complete--base) (length str))
                      (test-completion str table pred)) -1)
                (t 0))))))

;;;; Selected candidate and highlighting

(defun romacs-complete--remove-face (beg end face &optional obj)
  "Remove FACE between BEG and END from OBJ."
  (while (< beg end)
    (let ((next (next-single-property-change beg 'face obj end)))
      (when-let* ((val (get-text-property beg 'face obj)))
        (put-text-property beg next 'face (remq face (ensure-list val)) obj))
      (setq beg next))))

(defun romacs-complete--hilit (cand)
  "Highlight CAND string with lazy highlighting."
  ;; bug#77754: Highlight unquoted string.
  (romacs-complete--accent
   (funcall romacs-complete--hilit (substring (or (get-text-property
                                                   0 'completion--unquoted cand) cand)))))

;; Romacs: matched characters in one face, whichever style matched them.
(defun romacs-complete--match-face-p (face)
  "Whether FACE is a completion style's face for matched characters."
  (and (symbolp face)
       (or (memq face '(romacs-fzf-match completions-common-part))
           (string-prefix-p "orderless-match-face-" (symbol-name face)))))

(defun romacs-complete--accent (str)
  "STR with the style's match faces replaced by `romacs-complete-match'."
  (let ((pos 0) (len (length str)))
    (while (< pos len)
      (let* ((next (next-single-property-change pos 'face str len))
             (faces (ensure-list (get-text-property pos 'face str))))
        (when (seq-some #'romacs-complete--match-face-p faces)
          (put-text-property pos next 'face
                             (cons 'romacs-complete-match (seq-remove #'romacs-complete--match-face-p faces))
                             str))
        (setq pos next)))
    str))

(defun romacs-complete--decorate (rows)
  "Respect a CAPF's deprecation and kind on visible ROWS only."
  (let ((kind (plist-get completion-extra-properties :company-kind))
        (deprecated (plist-get completion-extra-properties :company-deprecated)))
    (if (not (or kind deprecated)) rows
      (let ((labels (when kind
                      (cl-loop for (name _ suffix) in rows
                               collect (and (not (string-empty-p name)) (string-empty-p (or suffix ""))
                                            (funcall kind name))))))
        (unless (seq-some (lambda (x) (not (equal x (car labels)))) (cdr labels))
          (setq labels nil))
        (cl-loop for (name prefix suffix) in rows
                 for label = (pop labels)
                 do (when (and deprecated (funcall deprecated name))
                      (setq name (copy-sequence name))
                      (add-face-text-property 0 (length name) '(:strike-through t) nil name))
                 collect (list name prefix (if label (propertize (format " %s" label)
                                                                 'face 'romacs-ui-muted)
                                             suffix)))))))

(defun romacs-complete--affixate (cands)
  "Annotate CANDS using the table's affixes or annotations."
  (if-let* ((aff (romacs-complete--metadata-get 'affixation-function)))
      (funcall aff cands)
    (let ((ann (romacs-complete--metadata-get 'annotation-function)))
      (cl-loop for cand in cands
               for text = (or (and ann (funcall ann cand)) "")
               for suffix = (if (or (not ann) (text-property-not-all 0 (length text) 'face nil text))
                                text
                              (propertize text 'face 'completions-annotations))
               collect (list cand "" suffix)))))

(defun romacs-complete--visible-candidates (start count)
  "Read the category, grouping function and affixed matches from START."
  (let* ((group (and romacs-complete-group-format (romacs-complete--metadata-get 'group-function)))
         (visible (cl-loop for i from start below (min romacs-complete--total (+ start count))
                           collect (romacs-complete--hilit (aref romacs-complete--candidates i))))
         (affixes (romacs-complete--affixate visible)))
    (list (romacs-complete--metadata-get 'category) group (romacs-complete--decorate affixes))))

(defun romacs-complete--candidate (&optional hl)
  "Return current candidate string with optional highlighting if HL is non-nil."
  (let ((content (or (car-safe romacs-complete--input) (minibuffer-contents-no-properties))))
    (cond
     ((>= romacs-complete--index 0)
      (let ((cand (substring (aref romacs-complete--candidates romacs-complete--index))))
        ;; XXX Drop the completions-common-part face which is added by the
        ;; `completion--twq-all' hack.  This should better be fixed in Emacs
        ;; itself, the corresponding code is already marked as fixme.
        (romacs-complete--remove-face 0 (length cand) 'completions-common-part cand)
        (concat romacs-complete--base (if hl (romacs-complete--hilit cand) cand))))
     ((and (equal content "") (romacs-complete--default)))
     (t content))))

(defun romacs-complete--suffix ()
  "Return the input after the current completion field."
  (let* ((at (max (point) (minibuffer-prompt-end)))
         (before (buffer-substring-no-properties (minibuffer-prompt-end) at))
         (after (buffer-substring-no-properties at (point-max)))
         (end (cdr (completion-boundaries before minibuffer-completion-table
                                          minibuffer-completion-predicate after))))
    (substring after end)))

(defun romacs-complete-join-term (cand tail prefix-p &optional exiting)
  "Return (BEFORE . AFTER) for inserting CAND before TAIL in a term query.
PREFIX-P means CAND is an unfinished field prefix, which takes no space.
Otherwise a trailing space is added at end-of-line unless EXITING is
non-nil or CAND already ends in a space; a whitespace-only TAIL advances
point past one blank without adding another."
  (cond
   (prefix-p (cons cand tail))
   ((string-empty-p tail)
    (cons (if (or exiting (string-suffix-p " " cand)) cand (concat cand " ")) ""))
   ((string-match-p "\\`[[:space:]]+\\'" tail)
    (if exiting
        (cons cand tail)
      (cons (concat cand (substring tail 0 1)) (substring tail 1))))
   (t (cons cand tail))))

(defun romacs-complete--term-prefix-selected-p ()
  "Return non-nil when the selected candidate is an unfinished term prefix."
  (when-let* ((prefix-fn (romacs-complete--metadata-get 'romacs-complete-term-prefix-p))
              ((>= romacs-complete--index 0))
              ((< romacs-complete--index romacs-complete--total)))
    (funcall prefix-fn (aref romacs-complete--candidates romacs-complete--index))))

(defun romacs-complete-insert (&optional exiting)
  "Insert current candidate in minibuffer.
It takes the place of the field at point, as the completion table's
boundaries end it; the input after that field stays.
When EXITING is non-nil, term-completion tables omit any trailing space."
  (interactive)
  (when (> romacs-complete--total 0)
    (let* ((romacs-complete--index (max 0 romacs-complete--index))
           (cand (romacs-complete--candidate))
           (pt (max 0 (- (point) (minibuffer-prompt-end))))
           (suffix (romacs-complete--suffix))
           ;; A directory supplies the slash even when "li sp" shrinks to "lisp".
           (tail (if (and (string-prefix-p "/" suffix) (string-suffix-p "/" cand)
                          (eq 'file (romacs-complete--metadata-get 'category)))
                     (substring suffix 1)
                   (completion--merge-suffix cand pt suffix)))
           (prefix-fn (romacs-complete--metadata-get 'romacs-complete-term-prefix-p)))
      (pcase-let ((`(,before . ,after)
                   (if prefix-fn
                       (romacs-complete-join-term
                        cand tail
                        (funcall prefix-fn (aref romacs-complete--candidates romacs-complete--index))
                        exiting)
                     (cons cand tail))))
        (when prefix-fn (setq romacs-complete--lock-candidate nil))
        (delete-minibuffer-contents)
        (insert before)
        (save-excursion (insert after))))))

(provide 'romacs-complete-state)
;;; romacs-complete-state.el ends here
