;;; romacs-org-chrome.el --- Architectural headings, blocks, and GPU motion for Org  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Bold, calm Romacs UI chrome for Org buffers: fixed-axis GPU SDF
;; heading markers, fold line-count pills, visible baseline-aligned
;; `title:', continuous 3px GPU left rails with reveal-at-point block
;; caps, dimmed done checklist items, emphasis reveal-at-point, and
;; prose pathway arrows.  GPU motion lives in `romacs-org-motion'.

;;; Code:

(require 'cl-lib)
(require 'face-remap)
(require 'romacs-ui)
(require 'romacs-ui-faces)
(require 'romacs-org-motion)

(declare-function org-invisible-p "org-macs" (&optional pos folding-only))
(declare-function org-end-of-subtree "org" (&optional invisible-ok to-heading element))
(declare-function org-entry-is-done-p "org" ())
(declare-function romacs-color-from-oklab "crates/romacs-vm/src/prims/colour.rs" (lab))
(declare-function romacs-color--oklch "crates/romacs-vm/src/prims/colour.rs" (l chroma hue))
(declare-function romacs-color-oklab "crates/romacs-vm/src/prims/colour.rs" (hex))

(defgroup romacs-org-chrome nil
  "Architectural headings, blocks, and GPU motion for Org."
  :group 'org-modern
  :group 'romacs-ui)

(defcustom romacs-org-chrome-title t
  "Style `#+title:' as an architectural Romacs document masthead."
  :type 'boolean
  :group 'romacs-org-chrome)

(defcustom romacs-org-chrome-headings t
  "Style Org headings with GPU geometric nodes and level-1 trailing rules."
  :type 'boolean
  :group 'romacs-org-chrome)

(defcustom romacs-org-chrome-blocks t
  "Style Org quote, callout, and source blocks with continuous GPU rails."
  :type 'boolean
  :group 'romacs-org-chrome)

(defcustom romacs-org-chrome-motion t
  "Enable subtle GPU motion in Org buffers (entry beacon, unfold/done flashes)."
  :type 'boolean
  :group 'romacs-org-chrome)

(defcustom romacs-org-chrome-study-polish t
  "Enable emphasis reveal-at-point, done-item dimming, and prose arrows."
  :type 'boolean
  :group 'romacs-org-chrome)

(defcustom romacs-org-chrome-beacon-settle-seconds 4.4
  "Seconds the active-section GPU beacon breathes before settling to a haloed orb.
Nil keeps it breathing while the buffer has focus."
  :type '(choice (const :tag "Continuous while focused" nil) number)
  :group 'romacs-org-chrome)

;;;; Faces

(defface romacs-org-chrome-arrow '((t :inherit romacs-ui-rule-label))
  "Prettified directional pathway arrow in Org prose.")

(defface romacs-org-chrome-done-item '((t :inherit romacs-ui-muted))
  "Dimmed text face for checked `[X]' Org checklist items.")

(defface romacs-org-chrome-fold-badge '((t :inherit romacs-ui-pill-muted :height 0.83 :weight normal))
  "Compact soft pill showing hidden line count on a folded heading.")

(defface romacs-org-chrome-callout-info '((t :inherit romacs-ui-callout-info :extend t))
  "Calm tinted band for Org note and info callout blocks.")

(defface romacs-org-chrome-meta-label '((t :inherit romacs-ui-kv-label :weight normal))
  "Uniform dimmed chrome label face for Org metadata keywords and block headers.")

(defface romacs-org-chrome-title-keyword '((t :inherit (org-document-title romacs-ui-kv-label) :weight light))
  "Quiet hacker-style face for the visible `#+title:' keyword prefix.")

(defface romacs-org-chrome-src-band '((t :inherit romacs-ui-pill :extend t))
  "Subtle lifted surface for Org source and example blocks.")

(defface romacs-org-chrome-beacon '((t :inherit romacs-ui-accent))
  "Colour of the active Org section's breathing GPU beacon.")

(defun romacs-org-chrome--callout-tint (bg fg hue)
  "Calm callout tint off BG in HUE keeping FG legible, softer on light themes."
  (pcase-let* ((`(,l . ,_) (romacs-color-oklab bg))
               (light (> l 0.5))
               (step (if light -0.026 (max 0.042 (- 0.19 l))))
               (chroma (if light 0.015 0.026))
               (rad (* (or hue 210) (/ float-pi 180)))
               (floor (min 7.0 (* 0.85 (romacs-color-contrast fg bg))))
               (tint nil))
    (while (progn (setq tint (romacs-color-from-oklab
                              (romacs-color--oklch (+ l step) chroma rad)))
                  (and (< (romacs-color-contrast fg tint) floor) (> (abs step) 0.006)))
      (setq step (* step 0.8)))
    tint))

(defun romacs-org-chrome--surface-band (bg fg)
  "Derive a subtle theme-undertone block surface off BG keeping FG legible."
  (let* ((l (car (romacs-color-oklab bg)))
         (dark (< l 0.5))
         (frac (if dark 0.065 0.055))
         (tint (romacs-color-mix bg fg frac)))
    (when dark
      (while (and (< (car (romacs-color-oklab tint)) 0.18) (< frac 0.25))
        (setq frac (+ frac 0.015) tint (romacs-color-mix bg fg frac))))
    tint))

(defun romacs-org-chrome--refresh-faces (&rest _)
  "Derive block bands, done-item dim, fold badge, and beacon faces from theme."
  (let* ((colours (romacs-ui-faces-colours))
         (bg (plist-get colours :bg))
         (fg (plist-get colours :fg))
         (label-fg nil))
    (when (and bg fg)
      (let* ((band (romacs-org-chrome--surface-band bg fg))
             (info-hue (romacs-ui-faces--hue (romacs-color-hex (face-foreground 'romacs-ui-info nil t))))
             (info-band (romacs-org-chrome--callout-tint bg fg info-hue))
             (done-fg (romacs-ui-faces--on (romacs-color-mix fg bg 0.50) (list bg) 2.8)))
        (setq label-fg (romacs-ui-faces--on (romacs-color-mix fg bg 0.45) (list bg band) 3.8))
        (romacs-ui-faces--set 'romacs-org-chrome-src-band `(:background ,band :extend t))
        (romacs-ui-faces--set 'romacs-org-chrome-callout-info `(:background ,info-band :extend t))
        (romacs-ui-faces--set 'romacs-org-chrome-done-item `(:foreground ,done-fg))
        (romacs-ui-faces--set 'romacs-org-chrome-meta-label `(:foreground ,label-fg :weight normal)))))
  (let* ((pill-spec '((t :inherit romacs-ui-pill-muted :height 0.83 :weight normal)))
         (kv-fg (or (romacs-color-hex (face-foreground 'romacs-org-chrome-meta-label nil t))
                    (romacs-color-hex (face-foreground 'romacs-ui-kv-label nil t))))
         (kw-spec (if (and kv-fg (facep 'org-document-title))
                      `((t :inherit org-document-title :foreground ,kv-fg :weight light))
                    '((t :inherit romacs-org-chrome-meta-label :weight light)))))
    (unless (equal pill-spec (get 'romacs-org-chrome-fold-badge 'face-defface-spec))
      (face-spec-set 'romacs-org-chrome-fold-badge pill-spec 'face-defface-spec))
    (unless (equal kw-spec (get 'romacs-org-chrome-title-keyword 'face-defface-spec))
      (face-spec-set 'romacs-org-chrome-title-keyword kw-spec 'face-defface-spec)))
  (let* ((lead (and (facep 'romacs-org-modern-level-1)
                    (not (equal (get 'romacs-org-modern-level-1 'face-defface-spec) '((t))))))
         (target (cond (lead 'romacs-ui-accent)
                       ((facep 'org-level-1) 'org-level-1)
                       (t 'romacs-ui-accent)))
         (spec `((t :inherit ,target))))
    (unless (equal spec (get 'romacs-org-chrome-beacon 'face-defface-spec))
      (face-spec-set 'romacs-org-chrome-beacon spec 'face-defface-spec))))

(add-hook 'romacs-chrome-faces-functions #'romacs-org-chrome--refresh-faces)
(with-eval-after-load 'org-faces (romacs-org-chrome--refresh-faces))
(romacs-org-chrome--refresh-faces)

(defun romacs-org-chrome--override-colour-p (face)
  "Return non-nil when FACE's spec sets `:inherit' or `:foreground'."
  (when-let* ((spec (and (facep face) (cdar (get face 'face-defface-spec)))))
    (or (plist-get spec :inherit) (plist-get spec :foreground))))

(defun romacs-org-chrome--level-face (level)
  "Heading face symbol for Org outline LEVEL (1-based)."
  (cond
   ((and (= level 1) (romacs-org-chrome--override-colour-p 'romacs-org-modern-level-1)) 'romacs-org-modern-level-1)
   ((and (= level 2) (romacs-org-chrome--override-colour-p 'romacs-org-modern-level-2)) 'romacs-org-modern-level-2)
   (t (let ((sym (intern (format "org-level-%d" (1+ (mod (1- level) 8))))))
        (if (facep sym) sym 'romacs-ui-accent)))))

;;;; Pure heading marker and trailing rule builders

(defun romacs-org-chrome--tree-node (kind face width step)
  "GPU SDF node display spec of KIND (`filled', `ring', `match') in FACE."
  (list 'tree :width width :step step :lane 0 :node kind :node-face face))

(defun romacs-org-chrome--rail-glyph (face)
  "Continuous 3px GPU left rail in FACE, or `▌' when non-graphic."
  (if (display-graphic-p)
      (propertize "▌" 'face face 'display '(space :width 1 :rule rail))
    (propertize "▌" 'face face)))

(defun romacs-org-chrome-heading-marker (level folded active _motion)
  "Return fallback propertized marker string for LEVEL, FOLDED, and ACTIVE."
  (let ((face (romacs-org-chrome--level-face level)))
    (pcase level
      (1 (propertize (cond (folded "○ ") (active "◉ ") (t "● ")) 'face face))
      (2 (propertize (if folded "◇ " "◆ ") 'face face))
      (3 (propertize (if folded "▫ " "▪ ") 'face face))
      (_ (propertize "· " 'face face)))))

(defun romacs-org-chrome-heading-tail (_level folded _active hidden-lines &optional _tagged)
  "Return trailing decoration string for a heading when FOLDED.
Expanded headings stay free of trailing rules so typing stays clean."
  (and folded hidden-lines (> hidden-lines 0)
       (concat " " (propertize (format " +%d lines " hidden-lines)
                               'face 'romacs-org-chrome-fold-badge))))

;;;; Heading overlays & active section tracking

(defvar-local romacs-org-chrome--title-overlays nil
  "Overlays styling the `#+title:' masthead in this buffer.")

(defvar-local romacs-org-chrome--heading-overlays nil
  "Overlays styling Org headings in this buffer.")

(defvar-local romacs-org-chrome--block-overlays nil
  "Overlays styling Org blocks in this buffer.")

(defvar-local romacs-org-chrome--reveal-range nil
  "List (BEG-MARKER END-MARKER INVISIBLE) of emphasis markers revealed at point.")

(defvar-local romacs-org-chrome--active-l1 nil
  "Marker at the start of the active level-1 heading, or nil.")

(defvar-local romacs-org-chrome--beacon-settled nil
  "Non-nil once the current active section's entry beacon has settled.")

(defvar-local romacs-org-chrome--refresh-timer nil
  "Idle timer coalescing chrome refreshes after buffer edits.")

(defvar-local romacs-org-chrome--saved-ellipsis nil
  "Saved `buffer-display-table' slot 4 value restored when chrome turns off.")

(defvar-local romacs-org-chrome--meta-remap nil
  "Face-remap cookie unifying `org-document-info-keyword' across themes.")

(defun romacs-org-chrome--hidden-line-count (heading-bol)
  "Count lines hidden under the folded heading at HEADING-BOL."
  (save-excursion
    (goto-char heading-bol)
    (let ((eol (line-end-position))
          (end (save-excursion (org-end-of-subtree t t) (point))))
      (max 0 (1- (count-lines eol end))))))

(defun romacs-org-chrome--current-l1-bol ()
  "Buffer position of the level-1 heading enclosing point, or nil."
  (save-excursion
    (beginning-of-line)
    (if (looking-at "^\\* ")
        (point)
      (when (re-search-backward "^\\* " nil t)
        (point)))))

(defun romacs-org-chrome--folded-last-base (pos eol)
  "Visible display string of the last character POS..EOL before a fold."
  (let ((prev-disp (get-text-property pos 'display))
        (ch (char-after pos)))
    (cond ((stringp prev-disp) (copy-sequence prev-disp))
          ;; Trailing colon of Org `:tags:' becomes a space under org-modern.
          ((and (eq ch ?:) (save-excursion (goto-char pos) (looking-back ":[[:alnum:]_@#%]+:" (line-beginning-position))))
           " ")
          ;; Leave unpropertized so it inherits the heading's face once (no double height).
          (t (buffer-substring-no-properties pos eol)))))

(defun romacs-org-chrome--style-folded-tail (eol _level hidden-lines)
  "Attach a compact folded line-count pill before Org's fold boundary at EOL."
  (when (and hidden-lines (> hidden-lines 0))
    (let* ((pos (1- eol))
           (base (romacs-org-chrome--folded-last-base pos eol))
           (badge (concat "  " (propertize (format " +%d lines " hidden-lines)
                                           'face 'romacs-org-chrome-fold-badge)))
           (ov (make-overlay pos eol nil t nil)))
      (overlay-put ov 'romacs-org-chrome 'heading)
      (overlay-put ov 'display (concat base badge))
      (overlay-put ov 'evaporate t)
      (overlay-put ov 'priority 15)
      (push ov romacs-org-chrome--heading-overlays))))

(defun romacs-org-chrome--space-overlay (beg end width-px)
  "Create a heading spacer overlay covering BEG..END of WIDTH-PX pixels."
  (let ((ov (make-overlay beg end nil t nil)))
    (overlay-put ov 'romacs-org-chrome 'heading)
    (overlay-put ov 'display (list 'space :width (list width-px)))
    (overlay-put ov 'evaporate t)
    (overlay-put ov 'priority 12)
    (push ov romacs-org-chrome--heading-overlays)))

(defun romacs-org-chrome--apply-heading-marker (bol stars-end level folded active)
  "Apply a fixed-slot GPU SDF node so all heading titles share one left x."
  (let* ((face (romacs-org-chrome--level-face level))
         (graphic (display-graphic-p))
         (star-only (max (1+ bol) (1- stars-end)))
         (ov (make-overlay bol (if (and graphic (<= level 3)) star-only stars-end) nil t nil)))
    (overlay-put ov 'romacs-org-chrome 'heading)
    (overlay-put ov 'evaporate t)
    (overlay-put ov 'priority 12)
    (cond
     ((and graphic (= level 1))
      (let ((kind (cond (folded 'ring) (active 'match) (t 'filled))))
        (overlay-put ov 'display (romacs-org-chrome--tree-node kind face 20 (if folded 16 14))))
      (romacs-org-chrome--space-overlay star-only stars-end 10))
     ((and graphic (= level 2))
      (overlay-put ov 'before-string (propertize " " 'display '(space :width (2))))
      (overlay-put ov 'display (romacs-org-chrome--tree-node 'ring face 18 7))
      (romacs-org-chrome--space-overlay star-only stars-end 10))
     ((and graphic (= level 3))
      (overlay-put ov 'before-string (propertize " " 'display '(space :width (4))))
      (overlay-put ov 'display (romacs-org-chrome--tree-node (if folded 'ring 'filled) face 16 6))
      (romacs-org-chrome--space-overlay star-only stars-end 10))
     (t
      (overlay-put ov 'display (romacs-org-chrome-heading-marker level folded active nil))))
    (push ov romacs-org-chrome--heading-overlays)))

(defun romacs-org-chrome--apply-beacon-slot (bol stars-end)
  "Align the live beacon's star slot to the exact 30px axis of static markers."
  (let* ((star-only (max (1+ bol) (1- stars-end)))
         (ov-pre (make-overlay bol star-only nil t nil))
         (ov-sp (make-overlay star-only stars-end nil t nil)))
    (overlay-put ov-pre 'romacs-org-chrome 'heading)
    (overlay-put ov-pre 'before-string (propertize " " 'display '(space :width (3))))
    (overlay-put ov-pre 'evaporate t)
    (overlay-put ov-pre 'priority 12)
    (overlay-put ov-sp 'romacs-org-chrome 'heading)
    (overlay-put ov-sp 'display '(space :width (14)))
    (overlay-put ov-sp 'evaporate t)
    (overlay-put ov-sp 'priority 12)
    (push ov-pre romacs-org-chrome--heading-overlays)
    (push ov-sp romacs-org-chrome--heading-overlays)))

(defun romacs-org-chrome--start-beacon (bol)
  "Start the active-section GPU beacon at BOL and settle it after timeout."
  (romacs-org-motion-start-beacon
   bol 'romacs-org-chrome-beacon romacs-org-chrome-beacon-settle-seconds
   (lambda (m)
     (and (marker-buffer m)
          (buffer-local-value 'romacs-org-chrome-mode (marker-buffer m))
          (eq (marker-position m)
              (and romacs-org-chrome--active-l1
                   (marker-position romacs-org-chrome--active-l1)))))
   (lambda (pos)
     (when (and romacs-org-chrome-mode romacs-org-chrome--active-l1
                (eql (marker-position romacs-org-chrome--active-l1) pos))
       (setq romacs-org-chrome--beacon-settled t)
       (romacs-org-chrome-refresh-headings)))))

(defun romacs-org-chrome--style-heading (bol stars-end eol level active-bol)
  "Apply marker overlay (and folded line-count pill when folded) to a heading."
  (let* ((folded (and (< eol (point-max)) (org-invisible-p eol)))
         (active (and (= level 1) active-bol (= bol active-bol)))
         (motion (romacs-org-motion-active-p romacs-org-chrome-motion))
         (live-beacon (and (= level 1) active (not folded) motion
                           (not romacs-org-chrome--beacon-settled)
                           (display-graphic-p)))
         (hidden (and folded (romacs-org-chrome--hidden-line-count bol))))
    (if live-beacon
        (progn
          (romacs-org-chrome--apply-beacon-slot bol stars-end)
          (romacs-org-chrome--start-beacon bol))
      (romacs-org-chrome--apply-heading-marker bol stars-end level folded active))
    (when (and folded (> eol stars-end))
      (romacs-org-chrome--style-folded-tail eol level hidden))))

(defun romacs-org-chrome--clear-headings ()
  "Remove all heading overlays and stop any heading beacon."
  (romacs-org-motion-stop-beacon)
  (mapc #'delete-overlay romacs-org-chrome--heading-overlays)
  (setq romacs-org-chrome--heading-overlays nil))

(defun romacs-org-chrome-refresh-headings ()
  "Rebuild architectural heading overlays and active section marker."
  (romacs-org-chrome--clear-headings)
  (when romacs-org-chrome-headings
    (let ((active-bol (romacs-org-chrome--current-l1-bol)))
      (setq romacs-org-chrome--active-l1 (and active-bol (copy-marker active-bol nil)))
      (save-excursion
        (goto-char (point-min))
        (while (re-search-forward "^\\(\\*+\\) " nil t)
          (let* ((bol (match-beginning 0))
                 (stars-end (match-end 0))
                 (eol (line-end-position))
                 (level (- (match-end 1) (match-beginning 1))))
            (romacs-org-chrome--style-heading bol stars-end eol level active-bol)))))))

;;;; Document title masthead

(defun romacs-org-chrome--clear-title ()
  "Remove all `#+title:' masthead overlays in this buffer."
  (mapc #'delete-overlay romacs-org-chrome--title-overlays)
  (setq romacs-org-chrome--title-overlays nil))

(defun romacs-org-chrome-refresh-title (&optional shimmer)
  "Highlight `#+title:' with a baseline-aligned muted keyword and bold title."
  (romacs-org-chrome--clear-title)
  (when romacs-org-chrome-title
    (save-excursion
      (goto-char (point-min))
      (let ((case-fold-search t))
        (when (re-search-forward "^\\([ \t]*#\\+title:\\)[ \t]*\\(.*\\)$" (min (point-max) 2048) t)
          (let* ((ov-kw (make-overlay (match-beginning 0) (match-end 1) nil t nil)))
            (overlay-put ov-kw 'romacs-org-chrome 'title)
            (overlay-put ov-kw 'face 'romacs-org-chrome-title-keyword)
            (overlay-put ov-kw 'evaporate t)
            (overlay-put ov-kw 'priority 14)
            (push ov-kw romacs-org-chrome--title-overlays)
            (when (and shimmer (< (match-beginning 2) (match-end 0)))
              (romacs-org-motion-flash-range
               (match-beginning 2) (match-end 0) romacs-org-chrome-motion 'romacs-ui-flash 280))))))))

;;;; Callout-style blocks

(defconst romacs-org-chrome--block-tones
  '(("note" . info)
    ("info" . info)
    ("tip" . info)
    ("important" . warning)
    ("warning" . warning)
    ("caution" . warning)
    ("danger" . error))
  "Mapping from lowercase Org callout block type to `romacs-ui' tone.
Quotes and source blocks use neutral theme surfaces rather than violet.")

(defun romacs-org-chrome--block-faces (type)
  "Return (BAND-FACE . RAIL-FACE) for lowercase Org block TYPE."
  (cond
   ((string= type "quote")
    (cons 'romacs-org-chrome-src-band 'romacs-ui-rule-accent))
   ((when-let* ((tone (cdr (assoc type romacs-org-chrome--block-tones))))
      (cons (if (eq tone 'info) 'romacs-org-chrome-callout-info
              (romacs-ui-faces--tone-face 'callout tone))
            (romacs-ui-faces--tone-face 'callout-rail tone))))
   (t (cons 'romacs-org-chrome-src-band 'romacs-ui-rule))))

(defun romacs-org-chrome--style-block-body (from to band prefix)
  "Apply continuous rail PREFIX and BAND face to each line in FROM..TO."
  (save-excursion
    (goto-char from)
    (while (< (point) to)
      (let* ((bol (line-beginning-position))
             (eol (min to (line-end-position)))
             (ov (make-overlay bol (min to (1+ eol)) nil t nil)))
        (overlay-put ov 'romacs-org-chrome 'block)
        (overlay-put ov 'face band)
        (overlay-put ov 'before-string prefix)
        (overlay-put ov 'wrap-prefix prefix)
        (overlay-put ov 'evaporate t)
        (overlay-put ov 'priority 7)
        (push ov romacs-org-chrome--block-overlays))
      (forward-line 1))))

(defun romacs-org-chrome--style-block (beg beg-eol end-bol end-eol type _rest)
  "Apply continuous GPU rail and surface overlays to one Org block.
Keeps `#+begin_' and `#+end_' lines directly editable in place, using a
quiet rail-only bottom cap on `#+end_' that reveals raw text at point."
  (pcase-let* ((`(,band . ,rail) (romacs-org-chrome--block-faces type))
               (prefix (concat (romacs-org-chrome--rail-glyph rail) " ")))
    (add-face-text-property 0 (length prefix) band t prefix)
    (romacs-org-chrome--style-block-body beg (min (point-max) (1+ end-eol)) band prefix)
    (when (< beg beg-eol)
      (let ((hdr (make-overlay beg beg-eol nil t nil)))
        (overlay-put hdr 'romacs-org-chrome 'block)
        (overlay-put hdr 'face 'romacs-org-chrome-meta-label)
        (overlay-put hdr 'evaporate t)
        (overlay-put hdr 'priority 9)
        (push hdr romacs-org-chrome--block-overlays)))
    (when (< end-bol end-eol)
      (let ((cap (make-overlay end-bol end-eol nil t nil)))
        (overlay-put cap 'romacs-org-chrome 'block-end)
        (unless (<= end-bol (point) end-eol) (overlay-put cap 'display " "))
        (overlay-put cap 'evaporate t)
        (overlay-put cap 'priority 11)
        (push cap romacs-org-chrome--block-overlays)))))

(defun romacs-org-chrome--update-block-caps ()
  "Reveal raw `#+end_*' text when point enters a block's closing line."
  (let ((pt (point)))
    (dolist (ov romacs-org-chrome--block-overlays)
      (when (and (overlay-buffer ov) (eq (overlay-get ov 'romacs-org-chrome) 'block-end))
        (let* ((at-pt (<= (overlay-start ov) pt (overlay-end ov)))
               (want (if at-pt nil " ")))
          (unless (equal (overlay-get ov 'display) want)
            (overlay-put ov 'display want)))))))

(defun romacs-org-chrome--clear-blocks ()
  "Remove all block overlays in this buffer."
  (mapc #'delete-overlay romacs-org-chrome--block-overlays)
  (setq romacs-org-chrome--block-overlays nil))

(defun romacs-org-chrome-refresh-blocks ()
  "Rebuild continuous-rail overlays for Org blocks in this buffer."
  (romacs-org-chrome--clear-blocks)
  (when romacs-org-chrome-blocks
    (save-excursion
      (goto-char (point-min))
      (let ((case-fold-search t))
        (while (re-search-forward "^[ \t]*#\\+begin_\\([^ \t\n]+\\)\\(.*\\)$" nil t)
          (let ((beg (match-beginning 0))
                (beg-eol (match-end 0))
                (type (downcase (match-string-no-properties 1)))
                (rest (match-string-no-properties 2)))
            (when (re-search-forward (format "^[ \t]*#\\+end_%s\\b.*$" (regexp-quote type)) nil t)
              (romacs-org-chrome--style-block
               beg beg-eol (match-beginning 0) (match-end 0) type rest))))))))

;;;; Study polish: emphasis reveal-at-point, done-item dimming & pathway arrows

(defconst romacs-org-chrome--arrow-table
  '(("<->" . "↔") ("->" . "→") ("<-" . "←") ("=>" . "⇒"))
  "Prose pathway arrow replacements.")

(defconst romacs-org-chrome--polish-keywords
  `((,(regexp-opt (mapcar #'car romacs-org-chrome--arrow-table) t)
     (0 (romacs-org-chrome--fontify-arrow)))
    ("^[ \t]*[-+*0-9.)]+[ \t]+\\[X\\][ \t]+\\(.+\\)$"
     (1 'romacs-org-chrome-done-item prepend)))
  "Font-lock keywords for prose pathway arrows and dimmed done checklist items.")

(defun romacs-org-chrome--in-code-or-table-p (pos)
  "Return non-nil if POS is inside an Org table, src block, or code span."
  (let ((faces (ensure-list (get-text-property pos 'face))))
    (or (save-excursion (goto-char pos) (beginning-of-line) (looking-at-p "^[ \t]*|"))
        (cl-some (lambda (f) (memq f '(org-block org-code org-verbatim org-meta-line org-table)))
                 faces))))

(defun romacs-org-chrome--fontify-arrow ()
  "Apply typographic display glyph to a matched prose arrow."
  (let ((beg (match-beginning 0))
        (end (match-end 0)))
    (unless (romacs-org-chrome--in-code-or-table-p beg)
      (when-let* ((glyph (cdr (assoc (match-string-no-properties 1)
                                     romacs-org-chrome--arrow-table))))
        (put-text-property beg end 'display
                           (propertize glyph 'face 'romacs-org-chrome-arrow)))))
  nil)

(defun romacs-org-chrome--clear-reveal ()
  "Restore any emphasis markers currently revealed at point."
  (when romacs-org-chrome--reveal-range
    (pcase-let ((`(,beg ,end ,inv) romacs-org-chrome--reveal-range))
      (when (and (marker-buffer beg) (marker-buffer end))
        (let ((b (marker-position beg))
              (e (marker-position end)))
          (when (and (< b e) (<= e (point-max)))
            (with-silent-modifications
              (put-text-property b (min (1+ b) e) 'invisible inv)
              (put-text-property (max b (1- e)) e 'invisible inv)))))
      (set-marker beg nil)
      (set-marker end nil))
    (setq romacs-org-chrome--reveal-range nil)))

(defun romacs-org-chrome--emphasis-bounds (pos)
  "Return (BEG . END) of an Org emphasis span enclosing POS, or nil."
  (save-excursion
    (let ((bol (line-beginning-position))
          (eol (line-end-position))
          (found nil))
      (goto-char bol)
      (while (and (not found)
                  (re-search-forward
                   "\\(?:^\\|[[:space:]({\"'/-]\\)\\([*/=_~+]\\)[^ \t\n]\\(?:[^\n]*?[^ \t\n]\\)?\\1\\(?:$\\|[[:space:])},.;:!?\"'/-]\\)"
                   eol t))
        (let ((beg (match-beginning 1))
              (end (save-excursion (goto-char (match-end 1))
                                   (search-forward (match-string 1) eol t))))
          (when (and end (<= beg pos) (<= pos end))
            (setq found (cons beg end)))))
      found)))

(defun romacs-org-chrome--update-reveal ()
  "Reveal hidden Org emphasis markers when point is inside an emphasis span."
  (let* ((bounds (and romacs-org-chrome-study-polish
                      (bound-and-true-p org-hide-emphasis-markers)
                      (romacs-org-chrome--emphasis-bounds (point))))
         (prev (and romacs-org-chrome--reveal-range
                    (marker-buffer (nth 0 romacs-org-chrome--reveal-range))
                    (cons (marker-position (nth 0 romacs-org-chrome--reveal-range))
                          (marker-position (nth 1 romacs-org-chrome--reveal-range))))))
    (unless (equal bounds prev)
      (romacs-org-chrome--clear-reveal)
      (when bounds
        (let* ((b (car bounds))
               (e (cdr bounds))
               (inv (or (get-text-property b 'invisible)
                        (get-text-property (1- e) 'invisible))))
          (when inv
            (with-silent-modifications
              (remove-text-properties b (min (1+ b) e) '(invisible nil))
              (remove-text-properties (max b (1- e)) e '(invisible nil)))
            (setq romacs-org-chrome--reveal-range
                  (list (copy-marker b nil) (copy-marker e t) inv))))))))

;;;; Lifecycle & hooks

(defun romacs-org-chrome--flash-heading (pos)
  "Flash the heading title text (before trailing tags) on the line at POS."
  (save-excursion
    (goto-char pos)
    (when (looking-at "^\\*+ +\\(.*?\\)\\(?:[ \t]+:[[:alnum:]_@#%:]+:\\)?[ \t]*$")
      (romacs-org-motion-flash-range
       (match-beginning 1) (match-end 1)
       romacs-org-chrome-motion 'romacs-ui-flash 520))))

(defun romacs-org-chrome--flash-block (end-pos)
  "Flash the body of the Org block ending at END-POS."
  (save-excursion
    (goto-char end-pos)
    (let ((case-fold-search t))
      (when (looking-at "^[ \t]*#\\+end_\\([^ \t\n]+\\)")
        (let ((type (match-string-no-properties 1)))
          (when (re-search-backward (format "^[ \t]*#\\+begin_%s\\b" (regexp-quote type)) nil t)
            (forward-line 1)
            (when (< (point) end-pos)
              (romacs-org-motion-flash-range
               (point) (1- end-pos) romacs-org-chrome-motion 'romacs-ui-flash 260))))))))

(defun romacs-org-chrome--flush-transition ()
  "Run any queued newline commit transition immediately in `post-command-hook'."
  (when-let* ((pending (romacs-org-motion-take-pending)))
    (when (timerp romacs-org-chrome--refresh-timer)
      (cancel-timer romacs-org-chrome--refresh-timer)
      (setq romacs-org-chrome--refresh-timer nil))
    (pcase-let ((`(,kind . ,pos) pending))
      (pcase kind
        ('title (romacs-org-chrome-refresh-title t))
        ('heading
         (setq romacs-org-chrome--beacon-settled nil)
         (romacs-org-chrome-refresh-headings)
         (romacs-org-chrome--flash-heading pos))
        ('block-end
         (romacs-org-chrome-refresh-blocks)
         (romacs-org-chrome--flash-block pos))
        ('rule
         (romacs-org-motion-sweep-rule
          pos romacs-org-chrome-motion
          (lambda (m) (and (marker-buffer m)
                           (buffer-local-value 'romacs-org-chrome-mode (marker-buffer m))))))))))

(defun romacs-org-chrome--on-cycle (state)
  "Refresh headings on `org-cycle-hook' and gently flash an unfolded heading."
  (when romacs-org-chrome-mode
    (setq romacs-org-chrome--beacon-settled nil)
    (romacs-org-chrome-refresh-headings)
    (when (memq state '(children subtree))
      (romacs-org-motion-flash-line romacs-org-chrome-motion 'romacs-ui-flash 260))))

(defun romacs-org-chrome--on-todo-change ()
  "Give a subtle success flash when a heading transitions to DONE."
  (when (and romacs-org-chrome-mode (fboundp 'org-entry-is-done-p) (org-entry-is-done-p))
    (romacs-org-motion-flash-line romacs-org-chrome-motion 'romacs-ui-success 280)))

(defun romacs-org-chrome--on-checkbox ()
  "Give a subtle success flash when a checkbox on the current line is checked."
  (when (and romacs-org-chrome-mode
             (save-excursion (beginning-of-line) (looking-at-p "^[ \t]*[-+*0-9.)]+[ \t]+\\[X\\]")))
    (romacs-org-motion-flash-line romacs-org-chrome-motion 'romacs-ui-success 240)))

(defun romacs-org-chrome--post-command ()
  "Flush newline transitions, sync active beacon, and reveal markers at point."
  (romacs-org-chrome--flush-transition)
  (when romacs-org-chrome-headings
    (let ((cur (romacs-org-chrome--current-l1-bol))
          (prev (and romacs-org-chrome--active-l1
                     (marker-buffer romacs-org-chrome--active-l1)
                     (marker-position romacs-org-chrome--active-l1))))
      (unless (eql cur prev)
        (setq romacs-org-chrome--beacon-settled nil)
        (romacs-org-chrome-refresh-headings))))
  (romacs-org-chrome--update-block-caps)
  (romacs-org-chrome--update-reveal))

(defun romacs-org-chrome--structural-change-p (beg end old-len)
  "Return non-nil if the edit BEG..END (replacing OLD-LEN chars) may affect
heading stars, fold lines, or block fences."
  (or (> old-len 0)
      (save-excursion
        (goto-char beg)
        (or (search-forward "\n" end t)
            (progn (beginning-of-line)
                   (let ((case-fold-search t))
                     (or (looking-at-p "^[ \t]*#\\+\\(?:begin\\|end\\)_")
                         (and (looking-at "^\\([ \t]*#\\+title:\\)")
                              (<= beg (match-end 1)))
                         (and (looking-at "^\\(\\*+\\)[ \t]*")
                              (<= beg (+ (match-end 0) 1))))))))))

(defun romacs-org-chrome--schedule-refresh (beg end old-len)
  "Queue newline commit transitions or coalesce chrome refresh after edits."
  (when romacs-org-chrome-mode
    (unless (romacs-org-motion-queue-newline beg end old-len)
      (when (romacs-org-chrome--structural-change-p beg end old-len)
        (when (timerp romacs-org-chrome--refresh-timer)
          (cancel-timer romacs-org-chrome--refresh-timer))
        (let ((buf (current-buffer)))
          (setq romacs-org-chrome--refresh-timer
                (run-with-idle-timer
                 0.15 nil
                 (lambda ()
                   (when (buffer-live-p buf)
                     (with-current-buffer buf
                       (setq romacs-org-chrome--refresh-timer nil)
                       (when romacs-org-chrome-mode
                         (romacs-org-chrome-refresh))))))))))))

(defvar romacs-spell-exclude-faces)

(defvar-local romacs-org-chrome--saved-spell-exclude nil
  "Saved `(WAS-LOCAL . VALUE)' of `romacs-spell-exclude-faces' before chrome.")

(defun romacs-org-chrome--exclude-tag-spell (enable)
  "Exclude Org tag pills from native spell-check when ENABLE, else restore."
  (if enable
      (when (boundp 'romacs-spell-exclude-faces)
        (setq romacs-org-chrome--saved-spell-exclude
              (cons (local-variable-p 'romacs-spell-exclude-faces)
                    romacs-spell-exclude-faces))
        (setq-local romacs-spell-exclude-faces
                    (cl-union '(org-modern-tag org-tag romacs-org-chrome-fold-badge)
                              romacs-spell-exclude-faces)))
    (when romacs-org-chrome--saved-spell-exclude
      (if (car romacs-org-chrome--saved-spell-exclude)
          (setq-local romacs-spell-exclude-faces (cdr romacs-org-chrome--saved-spell-exclude))
        (kill-local-variable 'romacs-spell-exclude-faces))
      (setq romacs-org-chrome--saved-spell-exclude nil))))

(defun romacs-org-chrome-refresh (&optional shimmer-title)
  "Refresh masthead, headings, and blocks in the current Org buffer."
  (interactive)
  (when romacs-org-chrome-mode
    (romacs-org-chrome-refresh-title shimmer-title)
    (romacs-org-chrome-refresh-headings)
    (romacs-org-chrome-refresh-blocks)
    (romacs-org-chrome--update-reveal)))

(defun romacs-org-chrome--clear-arrows ()
  "Remove prose arrow display properties left by `romacs-org-chrome-mode'."
  (let ((pos (point-min)))
    (with-silent-modifications
      (while (< pos (point-max))
        (let ((next (next-single-property-change pos 'display nil (point-max)))
              (disp (get-text-property pos 'display)))
          (when (and (stringp disp) (eq (get-text-property 0 'face disp) 'romacs-org-chrome-arrow))
            (remove-text-properties pos next '(display nil)))
          (setq pos next))))))

(defun romacs-org-chrome--set-ellipsis (hide)
  "Hide Org's default fold ellipsis when HIDE is non-nil, else restore it."
  (if hide
      (when (and romacs-org-chrome-headings (display-graphic-p))
        (unless buffer-display-table
          (setq buffer-display-table (make-display-table)))
        (setq romacs-org-chrome--saved-ellipsis (cons t (display-table-slot buffer-display-table 4)))
        (set-display-table-slot buffer-display-table 4 []))
    (when (and romacs-org-chrome--saved-ellipsis buffer-display-table)
      (set-display-table-slot buffer-display-table 4 (cdr romacs-org-chrome--saved-ellipsis)))
    (setq romacs-org-chrome--saved-ellipsis nil)))

(defun romacs-org-chrome--teardown ()
  "Remove all hooks, timers, markers, and overlays owned by Org chrome."
  (romacs-org-chrome--set-ellipsis nil)
  (romacs-org-chrome--exclude-tag-spell nil)
  (when romacs-org-chrome--meta-remap
    (face-remap-remove-relative romacs-org-chrome--meta-remap)
    (setq romacs-org-chrome--meta-remap nil))
  (font-lock-remove-keywords nil romacs-org-chrome--polish-keywords)
  (remove-hook 'org-cycle-hook #'romacs-org-chrome--on-cycle t)
  (remove-hook 'org-after-todo-state-change-hook #'romacs-org-chrome--on-todo-change t)
  (remove-hook 'org-checkbox-statistics-hook #'romacs-org-chrome--on-checkbox t)
  (remove-hook 'post-command-hook #'romacs-org-chrome--post-command t)
  (remove-hook 'after-change-functions #'romacs-org-chrome--schedule-refresh t)
  (when (timerp romacs-org-chrome--refresh-timer) (cancel-timer romacs-org-chrome--refresh-timer))
  (setq romacs-org-chrome--refresh-timer nil)
  (when romacs-org-chrome--active-l1
    (set-marker romacs-org-chrome--active-l1 nil)
    (setq romacs-org-chrome--active-l1 nil))
  (romacs-org-motion-teardown)
  (romacs-org-chrome--clear-title)
  (romacs-org-chrome--clear-headings)
  (romacs-org-chrome--clear-blocks)
  (romacs-org-chrome--clear-reveal)
  (romacs-org-chrome--clear-arrows)
  (font-lock-flush))

;;;###autoload
(define-minor-mode romacs-org-chrome-mode
  "Architectural headings, GPU rails on blocks, study polish, and motion for Org."
  :global nil
  :group 'romacs-org-chrome
  (if romacs-org-chrome-mode
      (progn
        (setq romacs-org-chrome--beacon-settled nil
              romacs-org-chrome--meta-remap
              (face-remap-add-relative 'org-document-info-keyword 'romacs-org-chrome-meta-label))
        (romacs-org-chrome--set-ellipsis t)
        (romacs-org-chrome--exclude-tag-spell t)
        (when romacs-org-chrome-study-polish
          (font-lock-add-keywords nil romacs-org-chrome--polish-keywords 'append)
          (font-lock-flush))
        (add-hook 'org-cycle-hook #'romacs-org-chrome--on-cycle 90 t)
        (add-hook 'org-after-todo-state-change-hook #'romacs-org-chrome--on-todo-change nil t)
        (add-hook 'org-checkbox-statistics-hook #'romacs-org-chrome--on-checkbox nil t)
        (add-hook 'post-command-hook #'romacs-org-chrome--post-command nil t)
        (add-hook 'after-change-functions #'romacs-org-chrome--schedule-refresh nil t)
        (romacs-org-chrome-refresh t))
    (romacs-org-chrome--teardown)))

(provide 'romacs-org-chrome)
;;; romacs-org-chrome.el ends here
