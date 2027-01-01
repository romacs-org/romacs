;;; romacs-mode-menu.el --- Universal mode menu and grouped prefix menus  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; `romacs-mode-menu-mode' binds C-; and C-c ? to show a registered menu,
;; an annotated local map, or groups of the buffer's live bindings.
;; Pausing after a prefix shows its `keymap-popup' groups with live additions,
;; or groups derived from its bindings.  Both use `romacs-grid' for layout.
;;
;; Domain packages register their own menus with
;; `romacs-mode-menu-register' and `romacs-mode-menu-register-prefix';
;; lazy `(FEATURE . SYMBOL)' targets load on first use.

;;; Code:

(eval-when-compile (require 'cl-lib))
(require 'seq)
(require 'subr-x)
(require 'romacs-grid)
(require 'romacs-popup)
(require 'keymap-popup)
(require 'romacs-menu-registry)
(require 'romacs-truncate)
(require 'romacs-view-keys)

;; The popup package may have loaded before the layer backend.
(when (and (fboundp 'romacs-popup-show)
           (eq (default-value 'keymap-popup-backend)
               #'keymap-popup-backend-side-window))
  (set-default 'keymap-popup-backend #'keymap-popup-backend-layer))

(defgroup romacs-mode-menu nil
  "Universal mode menu and grouped prefix menus."
  :group 'romacs-popup)

(declare-function which-key--hide-popup "which-key" ())

(defun romacs-mode-menu--escape (_prompt)
  "Cancel a displayed prefix on unbound physical Escape, else translate to ESC."
  (if (and romacs-popup--card
           (not (member (car romacs-popup--card) '([27] [27 27]))) ; ESC ESC ESC quits
           (equal (this-single-command-keys) (vconcat (car romacs-popup--card) [escape])))
      (progn
        ;; Quitting in translation bypasses which-key's pre-command cleanup.
        (when (bound-and-true-p which-key-mode) (which-key--hide-popup))
        (keyboard-quit))
    [27]))

(defun romacs-mode-menu--sync-prefix-renderer ()
  "Sync `romacs-popup-prefix-renderer' with `romacs-mode-menu-mode'."
  (setq romacs-popup-prefix-renderer
        (and (bound-and-true-p romacs-mode-menu-mode)
             romacs-mode-menu-prefix-hints
             #'romacs-mode-menu--render-prefix-panel))
  (let ((escape (lookup-key function-key-map [escape])))
    (cond ((and romacs-popup-prefix-renderer (equal escape [27]))
           (define-key function-key-map [escape] #'romacs-mode-menu--escape))
          ((and (not romacs-popup-prefix-renderer) (eq escape #'romacs-mode-menu--escape))
           (define-key function-key-map [escape] [27])))))

(defcustom romacs-mode-menu-prefix-hints t
  "When non-nil, `romacs-mode-menu-mode' renders prefix hints as grouped menus."
  :type 'boolean
  :set (lambda (option value)
         (set-default option value)
         (romacs-mode-menu--sync-prefix-renderer))
  :group 'romacs-mode-menu)

(defvar romacs-mode-menu--saved-global nil
  "Prior `global-map' bindings replaced by `romacs-mode-menu-mode'.
Alist of (KEY . DEF) entries.")

(defun romacs-mode-menu--keys ()
  "Return the list of valid key strings configured in `romacs-mode-menu-key'."
  (delete-dups (seq-filter (lambda (k) (and (stringp k) (key-valid-p k)))
                           (ensure-list romacs-mode-menu-key))))

(defun romacs-mode-menu--raw-global-binding (key)
  "Return the raw binding for KEY in `global-map' without running filters."
  (let* ((vec (key-parse key))
         (n (length vec))
         (parent (if (> n 1) (lookup-key global-map (substring vec 0 (1- n)) t) global-map))
         (last (and (> n 0) (aref vec (1- n)))))
    (when (keymapp parent)
      (catch 'found
        (map-keymap-internal
         (lambda (ev def) (when (equal ev last) (throw 'found def)))
         parent)
        nil))))

(defun romacs-mode-menu--restore-global-key ()
  "Restore the previous raw `global-map' bindings for `romacs-mode-menu'."
  (dolist (entry romacs-mode-menu--saved-global)
    (pcase-let ((`(,key . ,prev) entry))
      (when (eq (romacs-mode-menu--raw-global-binding key) #'romacs-mode-menu)
        (define-key global-map (key-parse key) prev))))
  (setq romacs-mode-menu--saved-global nil))

(defun romacs-mode-menu--install-global-key ()
  "Bind `romacs-mode-menu' in `global-map' when `romacs-mode-menu-mode' is on.
Using `global-map' preserves modes that bind `C-c' as a direct command
\(browser insert, terminal) or bind `C-c ?' locally (BibTeX)."
  (romacs-mode-menu--restore-global-key)
  (when (bound-and-true-p romacs-mode-menu-mode)
    (dolist (key (romacs-mode-menu--keys))
      (let ((prev (romacs-mode-menu--raw-global-binding key)))
        (unless (eq prev #'romacs-mode-menu)
          (push (cons key prev) romacs-mode-menu--saved-global))
        (define-key global-map (key-parse key) #'romacs-mode-menu)))))

(defun romacs-mode-menu--set-key (option value)
  "Set OPTION to VALUE and update the global bindings when active."
  (romacs-mode-menu--restore-global-key)
  (set-default option value)
  (romacs-mode-menu--install-global-key))

(defcustom romacs-mode-menu-key '("C-;" "C-c ?")
  "Key sequence or list of key sequences bound globally to `romacs-mode-menu'."
  :type '(choice (const :tag "None" nil) key (repeat key))
  :set #'romacs-mode-menu--set-key
  :group 'romacs-mode-menu)

(defconst romacs-mode-menu--ignored-commands
  '(self-insert-command undefined ignore digit-argument negative-argument
    universal-argument next-line previous-line forward-button backward-button
    tabulated-list-previous-column tabulated-list-next-column
    scroll-up-command scroll-down-command beginning-of-buffer end-of-buffer)
  "Commands omitted from automatically grouped fallback menus.")

(defconst romacs-mode-menu--ignored-events
  '(menu-bar tool-bar tab-bar header-line mode-line remap keymap-popup
    t left-fringe right-fringe vertical-scroll-bar horizontal-scroll-bar)
  "Non-keyboard events omitted from automatically grouped fallback menus.")

;;; Label helpers

(defun romacs-mode-menu--strip-mode-prefix (words mode)
  "Drop leading WORDS shared with MODE's name, keeping at least one word."
  (let ((mode-words (and mode (split-string (symbol-name mode) "-" t))))
    (while (and (cdr words) mode-words (equal (car words) (car mode-words)))
      (setq words (cdr words) mode-words (cdr mode-words)))
    (when (and (cdr words) (member (car words) '("romacs" "mode")))
      (setq words (cdr words)))
    words))

(defun romacs-mode-menu--humanise-name (name &optional mode)
  "Turn Elisp symbol NAME into a short readable label, stripping MODE words."
  (let* ((clean (replace-regexp-in-string
                 "\\(?:-\\(?:prefix\\|command\\|map\\)\\)+\\'" "" name))
         (clean (replace-regexp-in-string "\\`ctl-x-" "" clean))
         (words (romacs-mode-menu--strip-mode-prefix
                 (split-string clean "-" t) mode))
         (joined (mapconcat (lambda (w) (if (equal w "prev") "previous" w)) words " ")))
    (if (string-empty-p joined) name
      (concat (upcase (substring joined 0 1)) (substring joined 1)))))

(defun romacs-mode-menu--binding-label (binding &optional mode)
  "Return a readable label for keymap BINDING in MODE, or nil."
  (cond
   ((and (consp binding) (eq (car binding) 'menu-item))
    (or (and (stringp (nth 1 binding)) (not (string-empty-p (nth 1 binding)))
             (nth 1 binding))
        (romacs-mode-menu--binding-label (nth 2 binding) mode)))
   ((symbolp binding)
    (romacs-mode-menu--humanise-name (symbol-name binding) mode))
   ((keymapp binding)
    (or (keymap-prompt binding)
        (and-let* ((var (romacs-popup--map-variable binding)))
          (romacs-mode-menu--humanise-name (symbol-name var) mode))
        (catch 'many
          (let (only)
            (map-keymap (lambda (_ cmd)
                          (setq cmd (romacs-mode-menu--effective-binding cmd))
                          (when (commandp cmd)
                            (when (and only (not (eq only cmd))) (throw 'many "More"))
                            (setq only cmd))) binding)
            (or (and only (romacs-mode-menu--binding-label only mode)) "More")))))
   ((functionp binding)
    (let ((doc (ignore-errors (documentation binding t))))
      (if (and doc (not (string-empty-p doc)))
          (romacs-first-line doc)
        "Command")))))

;;; Mode menu resolution and automatic fallback

(defun romacs-mode-menu--event-typed-p (event)
  "Return non-nil when keymap EVENT is a keyboard event."
  (or (integerp event)
      (and (symbolp event) (not (memq event romacs-mode-menu--ignored-events))
           (not (string-match-p "mouse\\|wheel\\|drag\\|touch" (symbol-name event))))))

(defun romacs-mode-menu--effective-binding (binding)
  "Unwrap a `menu-item' BINDING to its real command or keymap."
  (if (and (consp binding) (eq (car binding) 'menu-item))
      (nth 2 binding)
    binding))

(defun romacs-mode-menu--collect-entries (map &optional prefix)
  "Collect displayable entries from keymap MAP under optional PREFIX vector.
Returns records (KEY-STR LABEL PREFIX-P BUCKET BINDING)."
  (let (out (seen (make-hash-table :test 'equal)))
    (map-keymap
     (lambda (event binding)
       (let ((eff (romacs-mode-menu--effective-binding binding)))
         (when (and eff (romacs-mode-menu--event-typed-p event)
                    (not (memq eff romacs-mode-menu--ignored-commands)))
           (let* ((vec (if prefix (vconcat prefix (vector event)) (vector event)))
                  (key-str (key-description vec)))
             (unless (or (gethash key-str seen)
                         (eq eff this-command)
                         (eq eff #'romacs-mode-menu))
               (puthash key-str t seen)
               (cond
                ((and (null prefix) (memq event (list ?\C-c meta-prefix-char)) (keymapp eff))
                 (setq out (nconc (nreverse (romacs-mode-menu--collect-entries
                                             eff (vector event)))
                                  out)))
                ((or (keymapp eff) (commandp eff))
                 (let ((bucket (cond ((keymapp eff) 'submenus)
                                     ((and prefix (eql (aref prefix 0) ?\C-c)) 'mode)
                                     (t 'commands))))
                   (push (list key-str (romacs-mode-menu--binding-label binding major-mode)
                               (eq bucket 'submenus) bucket eff)
                         out)))))))))
     map)
    (nreverse out)))

(defconst romacs-mode-menu--list-labels
  '((tabulated-list-sort . "Sort by column") (tabulated-list-filter . "Filter rows")
    (tabulated-list-widen-current-column . "Widen column")
    (tabulated-list-narrow-current-column . "Narrow column")
    (revert-buffer . "Refresh") (quit-window . "Close view") (describe-mode . "Describe mode")))

(defun romacs-mode-menu--motion-p (command)
  "Recognize directional commands, excluding edits like backward deletion."
  (when (symbolp command)
    (let ((words (romacs-mode-menu--strip-mode-prefix
                  (split-string (symbol-name command) "-" t) major-mode)))
      (and (member (car words) '("previous" "prev" "next" "forward" "backward"))
           (not (member (cadr words) '("delete" "kill")))))))

(defun romacs-mode-menu--group-entries (entries)
  "Group aliases by command, keeping the real key for dispatch."
  ;; `seq-group-by' orders groups by their last occurrence.  Walk backwards
  ;; so the first binding determines each command's position.
  (let (out motion)
    (dolist (group (seq-group-by (lambda (entry) (nth 4 entry)) (reverse entries)))
      (let* ((key (keymap-popup-alias-key (mapcar #'car (cdr group))
                                          (and (cddr group) (romacs-view-keys-binding (car group)))))
             (item (assoc key (cdr group)))
             (label (alist-get (car group) romacs-mode-menu--list-labels)))
        (setcar item key)
        (when label (setf (nth 1 item) label (nth 3 item) 'list))
        (if (and (eq (nth 3 item) 'commands) (romacs-mode-menu--motion-p (car group)))
            (push item motion)
          (push item out))))
    (nconc out motion)))

(defun romacs-mode-menu--bucket-specs (entries bucket title)
  "Build `keymap-popup-attach' specs for BUCKET entries under TITLE."
  (when-let* ((items (seq-filter (lambda (e) (eq (nth 3 e) bucket)) entries)))
    (append (list :group title)
            (cl-loop for (key label prefix _ binding) in items
                     collect key collect (if prefix (list label :keymap binding) (list label binding))))))

(defun romacs-mode-menu--fallback-keymap (&optional map)
  "Build a grouped menu from MAP or the current buffer's local map."
  (let* ((local (or map (current-local-map) (current-global-map)))
         (entries (romacs-mode-menu--group-entries (romacs-mode-menu--collect-entries local)))
         (specs (append (romacs-mode-menu--bucket-specs entries 'commands "Commands")
                        (romacs-mode-menu--bucket-specs entries 'mode "Mode")
                        (romacs-mode-menu--bucket-specs entries 'submenus "Submenus")
                        (romacs-mode-menu--bucket-specs entries 'list "List")))
         (map (make-sparse-keymap))
         (name (if (derived-mode-p 'special-mode) (string-trim (buffer-name) "[ *]+" "[ *]+") mode-name))
         (title (string-trim (if (stringp name) (substring-no-properties name) (format-mode-line name)))))
    (set-keymap-parent map local)
    (when specs
      (keymap-popup-attach map specs
                           :description (if (string-empty-p title) "Mode Menu" title)
                           :exit-key "C-g" :flow t))
    (and specs map)))

(defun romacs-mode-menu--registered-minor ()
  "Return the registered menu target for an active minor mode, or nil."
  (romacs-menu-registry-find
   romacs-mode-menu--modes
   (seq-filter (lambda (mode) (and (boundp mode) (symbol-value mode) (not (eq mode major-mode))))
               (append (hash-table-keys (car romacs-mode-menu--modes))
                       (hash-table-keys (cdr romacs-mode-menu--modes))))))

(defun romacs-mode-menu--own-map (mode)
  "Return the keymap of MODE itself, here if it is the major mode, or nil."
  (if (eq mode major-mode) (current-local-map)
    (let ((map (intern-soft (format "%s-map" mode))))
      (and map (boundp map) (keymapp (symbol-value map)) (symbol-value map)))))

(defun romacs-mode-menu--attached (mode default &optional prefix)
  "Return MODE's keymap, or its map at PREFIX, if a menu of its own is there.
One its parent mode has is not its own.  One of ours does not win over DEFAULT.
Where the local map inherits the menu it is that map, with the live keys."
  (let* ((at (lambda (mode)
               (when-let* ((map (and mode (romacs-mode-menu--own-map mode)))) (if prefix (lookup-key map prefix t) map))))
         (rows (lambda (map) (and (keymapp map) (keymap-popup--meta map 'descriptions))))
         (map (funcall at mode)) (own (funcall rows map)) (live (funcall at major-mode)))
    (and own (not (eq own (funcall rows (funcall at (get mode 'derived-mode-parent)))))
         (not (and default (gethash own romacs-mode-menu--own-rows)))
         (if (eq own (funcall rows live)) live map))))

(defun romacs-mode-menu--registered-major ()
  "Return the menu target of `major-mode' or its nearest ancestor with one, or nil."
  (romacs-menu-registry-find romacs-mode-menu--modes (derived-mode-all-parents major-mode)
                             #'romacs-mode-menu--attached))

(defun romacs-mode-menu--target-keymap (target)
  "Resolve TARGET to a keymap if it names or returns one, else nil."
  (let ((resolved (romacs-mode-menu--resolve-target target)))
    (cond
     ((keymapp resolved) resolved)
     ((and (symbolp resolved) (boundp resolved) (keymapp (symbol-value resolved)))
      (symbol-value resolved))
     ((and (functionp resolved) (not (commandp resolved)))
      (let ((val (funcall resolved)))
        (and (keymapp val) val))))))

(defun romacs-mode-menu--open-target (target)
  "Open mode menu TARGET (keymap symbol, command, function, or lazy pair).
Return non-nil if something opened, the menu if it can."
  (if-let* ((map (romacs-mode-menu--target-keymap target)))
      (or (keymap-popup map) t)
    (let ((command (romacs-mode-menu--resolve-target target)))
      (when (commandp command) (call-interactively command) t))))

(defun romacs-mode-menu--local-annotated-p (map)
  "Return non-nil when keymap MAP carries `keymap-popup' descriptions."
  (and (keymapp map)
       (keymap-popup--descriptions-present-p
        (keymap-popup--collect-descriptions map))))

(defun romacs-mode-menu-major-keymap (overlay)
  "Return the current mode's menu with OVERLAY bindings taking precedence.
Use the registered major-mode map or the local map.  Group unannotated
local bindings after applying OVERLAY so the labels reflect the view."
  (let* ((target (romacs-mode-menu--registered-major))
         (registered (and target (romacs-mode-menu--target-keymap target)))
         (map (make-composed-keymap overlay (or registered (current-local-map)))))
    (cond (registered map)
          (target nil)
          ((romacs-mode-menu--local-annotated-p map) map)
          (t (romacs-mode-menu--fallback-keymap map)))))

;;;###autoload
(defun romacs-mode-menu ()
  "Open the organized floater menu for the current buffer's mode.
Checks registered minor-mode menus, registered major-mode menus (walking
parent modes), an annotated local keymap, and finally builds a grouped
menu automatically from the buffer's live local bindings."
  (interactive)
  (let ((minor (romacs-mode-menu--registered-minor))
        (major (romacs-mode-menu--registered-major))
        (local (current-local-map)))
    (cond
     ((and minor (romacs-mode-menu--open-target minor)))
     ((and major (romacs-mode-menu--open-target major)))
     ((romacs-mode-menu--local-annotated-p local)
      (keymap-popup local))
     ((when-let* ((fallback (romacs-mode-menu--fallback-keymap)))
        (keymap-popup fallback)
        t))
     (t (message "No mode bindings in %s" major-mode)))))

;;; Organized prefix menus (replacing which-key flat lists)

(defun romacs-mode-menu--attached-at (key default)
  "Return the annotated keymap that KEY, (PREFIX-VECTOR . MODE), runs, or nil.
For a MODE it is as in `romacs-mode-menu--attached', with DEFAULT.  For none it
is on any keymap active here."
  (pcase-let ((`(,prefix . ,mode) key))
    (if mode (romacs-mode-menu--attached mode default prefix)
      (seq-find #'romacs-mode-menu--local-annotated-p
                (mapcar (lambda (map) (lookup-key map prefix t)) (current-active-maps t))))))

(defun romacs-mode-menu--prefix-keymap (prefix)
  "Return (MAP . MODE-STRIP-PREFIX) for PREFIX, or nil if uncurated.
Checks what is registered for PREFIX or annotated on its keymap, from the mode
up and then in all, then the current mode's menu."
  (let ((vec (romacs-mode-menu--normalize-prefix prefix)))
    (or
     (when-let* ((map (romacs-mode-menu--target-keymap
                       (romacs-menu-registry-find
                        romacs-mode-menu--prefixes
                        (mapcar (lambda (mode) (cons vec mode)) (append (derived-mode-all-parents major-mode) '(nil)))
                        #'romacs-mode-menu--attached-at)))
                 ((romacs-mode-menu--local-annotated-p map)))
       (cons map nil))
     (when-let* ((target (or (romacs-mode-menu--registered-minor)
                             (romacs-mode-menu--registered-major)))
                 (map (romacs-mode-menu--target-keymap target))
                 ((romacs-mode-menu--local-annotated-p map)))
       (cons map (key-description vec))))))

(defun romacs-mode-menu--strip-prefix-rows (rows prefix-str)
  "Filter ROWS to entries under PREFIX-STR and strip that prefix from keys.
Drop entries shadowed by `romacs-mode-menu-key' while `romacs-mode-menu-mode'
is enabled."
  (let ((lead (concat prefix-str " "))
        (menu-keys (and (bound-and-true-p romacs-mode-menu-mode)
                        (romacs-mode-menu--keys))))
    (keymap-popup--dedupe-descriptions
     (keymap-popup--map-groups
      rows
      (lambda (group)
        (plist-put
         (copy-sequence group) :entries
         (seq-keep
          (lambda (entry)
            (let ((k (plist-get entry :key)))
              (when (and (stringp k) (string-prefix-p lead k)
                         (not (member k menu-keys)))
                (plist-put (copy-sequence entry) :key
                           (substring k (length lead))))))
          (plist-get group :entries))))))))

(defun romacs-mode-menu--rows-keys (rows)
  "Return a hash-table of key strings present in ROWS."
  (let ((seen (make-hash-table :test 'equal)))
    (dolist (entry (keymap-popup--flatten-with-groups rows) seen)
      (when-let* ((k (plist-get entry :key)))
        (puthash k t seen)))))

(defun romacs-mode-menu--render-entry-line (key label prefix-p key-width &optional command)
  "Format one prefix menu line with right-aligned KEY, LABEL, PREFIX-P, KEY-WIDTH."
  (let* ((shown (keymap-popup--display-key key))
         (width (keymap-popup--key-width shown))
         (kw (max key-width width))
         (lead (make-string (- kw width) ?\s))
         (key-str (concat lead shown
                          (propertize "  " 'romacs-grid-align (+ 4 kw))))
         (text (romacs-menu-row command (propertize label 'face 'romacs-popup-description) prefix-p)))
    (concat "  " key-str text)))

(defun romacs-mode-menu--render-winner-block (title winners)
  "Render WINNERS from `romacs-popup--card-entries' as a titled block."
  (when winners
    (let* ((kw (seq-reduce (lambda (w e)
                             (max w (keymap-popup--key-width (keymap-popup--display-key (car e)))))
                           winners 0))
           (header (propertize title 'face 'keymap-popup-group-header))
           (lines (mapcar
                   (lambda (e)
                     (let* ((raw (nth 1 e))
                            (label (if (and (not (nth 2 e))
                                            (string-match-p "-" raw)
                                            (not (string-match-p " " raw)))
                                       (romacs-mode-menu--humanise-name raw major-mode)
                                     (if (string-empty-p raw) raw
                                       (concat (upcase (substring raw 0 1))
                                               (substring raw 1))))))
                       (romacs-mode-menu--render-entry-line
                        (car e) (romacs-grid-cut label 22) (nth 2 e) kw (nth 5 e))))
                   winners)))
      (cons header lines))))

(defun romacs-mode-menu--split-extra-blocks (entries title max-per-block)
  "Chunk ENTRIES into titled blocks of at most MAX-PER-BLOCK items."
  (let (blocks (rest entries) (idx 0))
    (while rest
      (let* ((chunk (seq-take rest max-per-block))
             (hdr (if (= idx 0) title (format "%s (%d)" title (1+ idx)))))
        (push (romacs-mode-menu--render-winner-block hdr chunk) blocks)
        (setq rest (nthcdr max-per-block rest) idx (1+ idx))))
    (nreverse blocks)))

(defun romacs-mode-menu--filter-live-rows (rows prefix)
  "Filter curated ROWS against live bindings under PREFIX.
Return (FILTERED-ROWS . OVERRIDE-WINNERS), where OVERRIDE-WINNERS lists
live replacements for any curated entry shadowed by a different command."
  (let (overrides)
    (cons
     (keymap-popup--dedupe-descriptions
      (keymap-popup--map-groups
       rows
       (lambda (group)
         (plist-put
          (copy-sequence group) :entries
          (seq-filter
           (lambda (e)
             (let* ((key (plist-get e :key))
                    (full (and key (vconcat prefix (key-parse key))))
                    (live (and full (key-binding full t))))
               (cond
                ((null live) nil)
                ((eq (plist-get e :type) 'keymap) (keymapp live))
                ((eq (plist-get e :command) live) t)
                ((and (commandp live) (not (memq live romacs-mode-menu--ignored-commands)))
                 (push (list key (romacs-mode-menu--binding-label live major-mode)
                             nil 'mode 0 live nil nil)
                       overrides)
                 nil))))
           (plist-get group :entries))))))
     (nreverse overrides))))

(defun romacs-mode-menu--entry-covered-p (winner shown)
  "Return non-nil when WINNER's key or merged alias is in SHOWN."
  (or (gethash (car winner) shown)
      (seq-some (lambda (k) (gethash k shown)) (nth 6 winner))))

(defun romacs-mode-menu--prefix-winners (prefix)
  "Return live `romacs-popup--card-entries' for PREFIX without metadata rows."
  (seq-remove (lambda (e) (equal (car e) "<keymap-popup>"))
              (romacs-popup--card-entries (romacs-mode-menu--normalize-prefix prefix))))

(defun romacs-mode-menu--merge-mode-extras (overrides unshown strip-prefix)
  "Combine OVERRIDES with non-duplicated mode entries from UNSHOWN."
  (let ((extra (unless strip-prefix (seq-filter (lambda (e) (eq (nth 3 e) 'mode)) unshown)))
        (seen (make-hash-table :test 'equal)) out)
    (dolist (e (append overrides extra) (nreverse out))
      (unless (gethash (car e) seen)
        (puthash (car e) t seen)
        (push e out)))))

(defun romacs-mode-menu--curated-layout (prefix map strip-prefix)
  "Build (TITLE PRIMARY-BLOCKS EXTRA-BLOCKS ROW-COUNTS) from curated MAP."
  (let* ((raw (keymap-popup--resolve-descriptions
               (keymap-popup--collect-descriptions map) map))
         (winners (romacs-mode-menu--prefix-winners prefix))
         (romacs-menu-icon-column (romacs-popup-menu-icons winners))
         (stripped (if strip-prefix
                       (romacs-mode-menu--strip-prefix-rows raw strip-prefix)
                     raw))
         (filtered (romacs-mode-menu--filter-live-rows stripped prefix))
         (rows (car filtered))
         (overrides (cdr filtered))
         (rendered-rows (keymap-popup--rows-to-columns rows nil t))
         (primary (apply #'append rendered-rows))
         (shown (romacs-mode-menu--rows-keys rows))
         (unshown (seq-remove (lambda (e)
                                (romacs-mode-menu--entry-covered-p e shown))
                              winners))
         (mode-extra (romacs-mode-menu--merge-mode-extras overrides unshown strip-prefix))
         (mode-keys (let ((h (make-hash-table :test 'equal)))
                      (dolist (e mode-extra h) (puthash (car e) t h))))
         (tail-extra (seq-remove (lambda (e) (gethash (car e) mode-keys)) unshown))
         (mode-blocks (and mode-extra
                           (list (romacs-mode-menu--render-winner-block
                                  "Mode" (seq-take mode-extra 14)))))
         (tail-blocks (and tail-extra
                           (romacs-mode-menu--split-extra-blocks
                            tail-extra "More" 12)))
         (desc (keymap-popup--meta map 'description))
         (title (and desc (keymap-popup--resolve-description desc))))
    (when primary
      (list title
            (append primary mode-blocks)
            tail-blocks
            (if (or mode-blocks strip-prefix) nil (mapcar #'length rendered-rows))))))

(defun romacs-mode-menu--auto-prefix-layout (prefix)
  "Build (TITLE PRIMARY-BLOCKS nil nil) by auto-grouping PREFIX bindings."
  (let* ((entries (romacs-mode-menu--prefix-winners prefix))
         (romacs-menu-icon-column (romacs-popup-menu-icons entries))
         (mode-items (seq-filter (lambda (e) (and (eq (nth 3 e) 'mode) (not (nth 2 e)))) entries))
         (submenus (seq-filter (lambda (e) (nth 2 e)) entries))
         (globals (seq-filter (lambda (e) (and (not (eq (nth 3 e) 'mode)) (not (nth 2 e)))) entries))
         (blocks (delq nil
                       (append
                        (romacs-mode-menu--split-extra-blocks mode-items "Mode" 12)
                        (romacs-mode-menu--split-extra-blocks submenus "Submenus" 12)
                        (romacs-mode-menu--split-extra-blocks globals "Commands" 12)))))
    (when blocks
      (list nil blocks nil nil))))

(defun romacs-mode-menu--prefix-can-page-p (prefix)
  "Return non-nil when `help-char' is unbound under PREFIX so paging works."
  (null (key-binding (vconcat (romacs-mode-menu--normalize-prefix prefix) (vector help-char)) t)))

(defun romacs-mode-menu--prefix-pages (prefix rows cols)
  "Compute (TITLE . PAGES) for PREFIX inside ROWS by COLS, or nil."
  (let* ((vec (romacs-mode-menu--normalize-prefix prefix))
         (found (romacs-mode-menu--prefix-keymap vec))
         (layout (or (and found
                          (romacs-mode-menu--curated-layout
                           vec (car found) (cdr found)))
                     (romacs-mode-menu--auto-prefix-layout vec))))
    (when layout
      (pcase-let* ((`(,title ,primary ,extra ,row-counts) layout)
                   (body-rows (max 1 (- rows 5)))
                   (can-page (romacs-mode-menu--prefix-can-page-p vec))
                   (p1 (romacs-grid-pages primary body-rows cols row-counts))
                   (p2 (and can-page extra (romacs-grid-pages extra body-rows cols)))
                   (pages (if can-page (append p1 p2) (list (car p1)))))
        (when (car pages) (cons title pages))))))

(defun romacs-mode-menu--prefix-cancel-key (prefix)
  "Return the event that cancels PREFIX without taking a command's key."
  (if (memq (key-binding (vconcat prefix [?\C-g]) t) '(nil keyboard-quit ignore))
      ?\C-g
    (or (cl-loop for key in (where-is-internal 'keyboard-quit)
                 when (and (= (length key) 1) (not (key-binding (vconcat prefix key) t)))
                 return (aref key 0))
        (let ((binding (key-binding (vconcat prefix [escape]) t)))
          (when (or (memq binding '(keyboard-quit ignore))
                    (and (null binding) (not (member prefix '([27] [27 27])))
                         (eq (lookup-key local-function-key-map [escape]) #'romacs-mode-menu--escape)))
            ?\e)))))

(defun romacs-mode-menu--prefix-header (prefix title body-width)
  "Format the prefix panel header with PREFIX, TITLE, and right-aligned quit hint."
  (let* ((left (concat (propertize (key-description prefix) 'face 'keymap-popup-key)
                       (unless (string-empty-p (or title ""))
                         (concat "  " (propertize title 'face 'keymap-popup-title)))))
         (key (romacs-mode-menu--prefix-cancel-key prefix))
         (hint (if key (keymap-popup-exit-hint (single-key-description key)) ""))
         (gap (propertize (make-string (max 7 (- body-width (string-width left) (string-width hint))) ?\s)
                          'display `(space :align-to (- right ,(1+ (string-width hint))))))
         (rule (when (display-graphic-p)
                 (concat "\n" (propertize " " 'display '(space :align-to right :rule hairline)
                                          'face 'romacs-popup-dim)))))
    (concat left (and key gap) hint rule)))

(defun romacs-mode-menu--format-prefix-page (prefix title pages index)
  "Format page INDEX of PAGES for PREFIX and optional TITLE."
  (let* ((count (length pages))
         (page (nth index pages))
         (body-width (apply #'max 20 (mapcar #'string-width page)))
         (header (romacs-mode-menu--prefix-header prefix title body-width))
         (can-page (and (> count 1) (romacs-mode-menu--prefix-can-page-p prefix)))
         (footer (when can-page
                   (concat (propertize (format "%d/%d · " (1+ index) count) 'face 'romacs-popup-also)
                           (propertize (key-description (vector help-char)) 'face 'keymap-popup-key)
                           (propertize (if (< (1+ index) count) " next" " first")
                                       'face 'romacs-popup-also)))))
    (concat header (if (display-graphic-p) "\n" "\n\n") (string-join page "\n")
            (if footer (concat "\n\n" footer) ""))))

(defun romacs-mode-menu--render-prefix-panel (prefix page)
  "Render PREFIX's grouped menu at PAGE into a floating `panel'."
  (let* ((room (romacs-popup-room 'panel))
         (cols (max 20 (- (car room) 2))) ; left margin and continuation cell
         (rows (max 6 (cdr room)))
         (result (romacs-mode-menu--prefix-pages prefix rows cols)))
    (when result
      (pcase-let* ((`(,title . ,pages) result)
                   (idx (mod page (length pages)))
                   (text (romacs-mode-menu--format-prefix-page prefix title pages idx))
                   (lines (split-string text "\n"))
                   (width (+ 2 (seq-reduce (lambda (w l) (max w (romacs-layer--toast-width l))) lines 1)))
                   (height (length lines)))
        (romacs-popup-show-prefix 'panel prefix idx pages text
                                  :columns (min width (car room)) :lines height)))))

;;; Global minor mode

(declare-function org-at-table-p "org" (&optional table-type))
(declare-function org-table-field-info "org-table" (arg))
(defvar org-mode-map)

(defun romacs-mode-menu--org-help-filter (cmd)
  "Use `romacs-mode-menu' outside Org tables while bound to `C-c ?'."
  (if (and (bound-and-true-p romacs-mode-menu-mode)
           (member "C-c ?" (romacs-mode-menu--keys))
           (not (org-at-table-p)))
      #'romacs-mode-menu
    cmd))

(with-eval-after-load 'org
  (when (eq (keymap-lookup org-mode-map "C-c ?") #'org-table-field-info)
    (keymap-set org-mode-map "C-c ?"
                '(menu-item "" org-table-field-info
                            :filter romacs-mode-menu--org-help-filter))))

(defun romacs-mode-menu--prefix-quit ()
  "Honor the grouped menu's quit hint without overriding a prefix binding."
  (when (and (null this-command) romacs-mode-menu-prefix-hints)
    (if-let* ((prefix (car romacs-popup--card)))
        (when (eq last-command-event (romacs-mode-menu--prefix-cancel-key prefix))
          (setq this-command 'keyboard-quit))
      (when (and (> (length (this-single-command-keys)) 1)
                 (eq (key-binding (vector last-command-event)) 'keyboard-quit))
        (setq this-command 'keyboard-quit)))))

;;;###autoload
(define-minor-mode romacs-mode-menu-mode
  "Bind `romacs-mode-menu' globally and replace which-key pasta with grouped menus."
  :global t
  :group 'romacs-mode-menu
  (romacs-mode-menu--install-global-key)
  (if romacs-mode-menu-mode
      (add-hook 'pre-command-hook #'romacs-mode-menu--prefix-quit -10) ; before which-key hides the card
    (remove-hook 'pre-command-hook #'romacs-mode-menu--prefix-quit))
  (romacs-mode-menu--sync-prefix-renderer))

;;; Built-in lazy registrations (loaded on first use)

(dolist (spec '(("C-x" . (romacs-menus-prefixes . romacs-menus-ctl-x-map))
                ("C-h" . (romacs-menus-prefixes . romacs-menus-help-map))
                ("C-x p" . (romacs-menus-prefixes . romacs-menus-project-map))
                ("C-x v" . (romacs-menus-prefixes . romacs-menus-vc-map))
                ("C-x r" . (romacs-menus-prefixes . romacs-menus-register-map))
                ("C-x W" . (romacs-menus-prefixes . romacs-menus-window-map))
                ("C-x t" . (romacs-menus-prefixes . romacs-menus-tab-map))
                ("C-x 4" . (romacs-menus-prefixes . romacs-menus-other-window-map))
                ("C-x 5" . (romacs-menus-prefixes . romacs-menus-frame-map))
                ("C-x n" . (romacs-menus-prefixes . romacs-menus-narrow-map))
                ("C-x x" . (romacs-menus-prefixes . romacs-menus-buffer-map))
                ("M-s" . (romacs-menus-prefixes . romacs-menus-search-map))
                ("M-g" . (romacs-menus-prefixes . romacs-menus-goto-map))))
  (romacs-mode-menu-register-prefix-default (car spec) (cdr spec)))

(dolist (spec '((org-mode . (romacs-menus-editing . romacs-menus-org-map))
                (prog-mode . (romacs-menus-editing . romacs-menus-prog-map))
                (emacs-lisp-mode . (romacs-menus-editing . romacs-menus-elisp-map))
                (markdown-mode . (romacs-menus-editing . romacs-menus-markdown-map))
                (markdown-ts-mode . (romacs-menus-editing . romacs-menus-markdown-map))
                (text-mode . (romacs-menus-editing . romacs-menus-text-map))
                (sh-mode . (romacs-menus-editing . romacs-menus-sh-map))
                (bash-ts-mode . (romacs-menus-editing . romacs-menus-sh-map))
                (romacs-browser-mode . (romacs-browser-mode . romacs-browser-mode-map))
                (image-mode . (romacs-menus-tools . image-mode-map))
                (calendar-mode . (romacs-menus-views . romacs-menus-views-calendar))
                (xref--xref-buffer-mode . (romacs-menus-views . romacs-menus-views-xref))
                (proced-mode . (romacs-menus-views . romacs-menus-views-proced))
                (bookmark-bmenu-mode . (romacs-menus-views . romacs-menus-views-bookmarks))
                (flymake-project-diagnostics-mode . (romacs-menus-views . romacs-menus-views-problems))
                (package-menu-mode . (romacs-menus-views . romacs-menus-views-packages))
                (recentf-dialog-mode . (romacs-menus-views . romacs-menus-views-recent-files))
                (romacs-agent-research-mode . (romacs-menus-views . romacs-menus-views-research))
                (vc-log-graph-mode . (romacs-menus-views . romacs-menus-views-log))
                (vc-reflog-mode . (romacs-menus-views . romacs-menus-views-reflog))
                (vc-review-mode . (romacs-menus-views . romacs-menus-views-review))
                (vc-change-mode . (romacs-menus-views . romacs-menus-views-change))
                (backtrace-mode . (romacs-menus-views . romacs-menus-views-backtrace))
                (romacs-agent-limits-mode . (romacs-menus-views . romacs-menus-views-limits))
                (romacs-term-attention-mode . (romacs-menus-views . romacs-menus-views-terminals))
                (romacs-services-mode . (romacs-menus-views . romacs-menus-views-services))
                (romacs-authenticator-mode . (romacs-menus-views . romacs-menus-views-authenticator))
                (romacs-pass-menu-mode . (romacs-menus-views . romacs-menus-views-pass))
                (debugger-mode . (romacs-menus-views . romacs-menus-views-debugger))
                (dired-mode . (romacs-menus-tools . romacs-menus-dired-map))
                (ibuffer-mode . (romacs-menus-tools . romacs-menus-ibuffer-map))
                (diff-mode . (romacs-menus-tools . romacs-menus-diff-map))
                (compilation-mode . (romacs-menus-tools . romacs-menus-compilation-map))
                (grep-mode . (romacs-menus-tools . romacs-menus-grep-map))
                (occur-mode . (romacs-menus-tools . romacs-menus-occur-map))
                (help-mode . (romacs-menus-tools . romacs-menus-help-mode-map))
                (Info-mode . (romacs-menus-tools . romacs-menus-info-map))
                (eshell-mode . (romacs-menus-tools . romacs-menus-eshell-map))
                (comint-mode . (romacs-menus-tools . romacs-menus-comint-map))
                (log-edit-mode . (romacs-menus-tools . romacs-menus-log-edit-map))
                (vc-dir-mode . (romacs-menus-tools . romacs-menus-vc-dir-map))))
  (romacs-mode-menu-register-default (car spec) (cdr spec)))

;; Mode, keys, and the mode's own way to open the menu, if any.
(dolist (entry '((tabulated-list-mode)
                 (gnosis-study-mode . gnosis-study-help)))
  (romacs-view-keys-register-default
   (car entry) '((tabulated-list-filter . "filter") (tabulated-list-sort . "sort")) (cdr entry)))

(dolist (spec '((gnosis-dashboard-mode ((gnosis-review . "review") (gnosis-study-topic . "study"))
                                       gnosis-dashboard-menu)
                (gnosis-dashboard-nodes-mode ((gnosis-dashboard-nodes-visit . "visit")
                                              (gnosis-dashboard-nodes-show-links . "links")
                                              (gnosis-dashboard-nodes-study . "study")))
                (package-menu-mode ((package-menu-describe-package . "open") (package-menu-mark-install . "mark")
                                    (package-menu-execute . "execute") (tabulated-list-sort . "sort")))
                (ibuffer-mode ((ibuffer-visit-buffer . "open") (ibuffer-mark-forward . "mark")))
                (proced-mode ((proced-mark . "mark") (proced-send-signal . "signal")
                              (proced-filter-interactive . "filter"))
                             proced-help)
                (bookmark-bmenu-mode ((bookmark-bmenu-this-window . "open") (bookmark-bmenu-search . "search")
                                      (bookmark-bmenu-rename . "rename")))
                (flymake-project-diagnostics-mode
                 ((flymake-goto-diagnostic . "open") (flymake-show-diagnostic . "preview")))
                (dired-mode ((dired-find-file . "open") (dired-mark . "mark")
                             (dired-do-rename . "rename") (dired-do-copy . "copy"))
                            dired-summary)
                (compilation-mode ((compile-goto-error . "open") (recompile . "again")))
                (grep-mode ((compile-goto-error . "open") (recompile . "again")
                            (grep-change-to-grep-edit-mode . "edit")))
                (xref--xref-buffer-mode
                 ((xref-goto-xref . "open") (xref-query-replace-in-results . "replace")
                  (xref-change-to-xref-edit-mode . "edit")))
                (occur-mode ((occur-mode-goto-occurrence . "open") (occur-edit-mode . "edit")
                             (revert-buffer . "refresh")))
                (help-mode ((help-go-back . "back") (help-go-forward . "forward")
                            (help-view-source . "source")))
                (backtrace-mode ((backtrace-toggle-locals . "locals")))
                (debugger-mode ((debugger-continue . "continue") (debugger-step-through . "step")
                                (debugger-eval-expression . "eval") (backtrace-toggle-locals . "locals")))))
  (apply #'romacs-view-keys-register-default spec))

(provide 'romacs-mode-menu)
;;; romacs-mode-menu.el ends here
