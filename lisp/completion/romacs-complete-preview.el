;;; romacs-complete-preview.el --- Live snapshots inside the completion panel  -*- lexical-binding: t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; The panel reserves its right side at opening.  Readers supply snapshots
;; only after a short idle.  A callback holds the identity of its request.

;;; Code:

(eval-when-compile
  (require 'subr-x))
(require 'romacs-layer)
(require 'romacs-popup)
(require 'romacs-complete-rows)
(require 'romacs-media-preview)
(require 'romacs-key-hint)
(require 'romacs-quantity)
(require 'romacs-icons)

(defcustom romacs-complete-file-preview t
  "Show a preview beside completion rows on wide frames.
The choice applies to files, commands, buffers and other readers with a
provider.  Toggle with \\<romacs-complete-map>\\[romacs-complete-toggle-preview].
Playback starts only on request."
  :group 'romacs-complete
  :type 'boolean)

(defcustom romacs-complete-private-files
  (rx (or (seq (or string-start "/") (optional "#")
               (or ".authinfo" ".netrc" ".env" ".npmrc" ".pypirc" ".git-credentials" ".pgpass" ".my.cnf"
                   (seq ".aws/" (optional "#") "credentials")
                   (seq ".ssh/" (optional "#") "id_" (* (not (any "/"))))
                   "id_rsa" "id_dsa" "id_ecdsa" "id_ed25519" (seq "id_" (+ (not (any "/"))) "_sk") "identity")
               (or string-end "." "~" "#"))
          (seq "." (or "gpg" "age" "asc" "pem" "key" "p12" "pfx")
               (optional (or "#" "~" (seq ".~" (+ digit) "~"))) string-end)))
  "Files matching this regexp get a heading only, without reading the file."
  :group 'romacs-complete
  :type 'regexp)

(defun romacs-complete--private-file-p (file)
  (and file (string-match-p romacs-complete-private-files file)))

(defvar-local romacs-complete--preview-limit nil "Rows reserved for a two-pane picker.")
(defvar-local romacs-complete--list-columns nil "Width chosen from the opening page.")
(defun romacs-complete--command-keys (names)
  "Keep the bindings of NAMES when the preview gives the documentation."
  (cl-loop for (name prefix suffix) in (read-extended-command--affixation names)
           for key = (text-property-any 0 (length suffix) 'face 'romacs-popup-key suffix)
           collect (list name prefix (if key (substring suffix key) ""))))

(defvar-local romacs-complete--page nil "Last ordinary page beside a preview, without its band.")

(defun romacs-complete--page-lines (start end width inset)
  "Draw only rows START to END not already on the last page."
  (when (< start end)
    (let ((count (- end start)))
      (cddr (romacs-complete--layout (romacs-complete--prepare-rows start count) count nil width inset nil nil)))))

(defun romacs-complete--preview-page (start count width &optional inset)
  "Reuse the overlap on plain file and command pages.  Other tables may
annotate a whole page at once and must see every name together."
  (let* ((affix (romacs-complete--metadata-get 'affixation-function))
         (commands (eq affix 'read-extended-command--affixation)))
    (when (and (not (romacs-complete--metadata-get 'group-function))
               (or commands (and (not affix) (not (romacs-complete--metadata-get 'annotation-function))
                                 (eq (romacs-complete--metadata-get 'category) 'file))))
      (let* ((romacs-complete--metadata
              (if commands '(metadata (category . command) (affixation-function . romacs-complete--command-keys))
                romacs-complete--metadata))
             (key (list width inset romacs-icons-mode romacs-icons-source romacs-icons-ascii romacs-icons-surfaces
                        (and commands (with-current-buffer (window-buffer (minibuffer-selected-window))
                                        (romacs-key-hint-generation)))))
             (old (and (eq (car romacs-complete--page) romacs-complete--candidates)
                       (equal key (cadr romacs-complete--page)) (cddr romacs-complete--page)))
             (end (min (+ start count) romacs-complete--total))
             (first (or (car old) end))
             (low (min end (max start first)))
             (high (min end (max low (+ first (length (cdr old))))))
             (rows (append (romacs-complete--page-lines start low width inset)
                           (take (- high low) (nthcdr (max 0 (- low first)) (cdr old)))
                           (romacs-complete--page-lines high end width inset)))
             (selected (- romacs-complete--index start)))
        (setq romacs-complete--page (cl-list* romacs-complete--candidates key start rows))
        (let* ((lines (copy-sequence rows))
               (current (and (<= 0 selected) (nthcdr selected lines))))
          (when current
            (let ((text (copy-sequence (car current))))
              (add-face-text-property 0 (length text) 'romacs-complete-current 'append text)
              (setcar current text)))
          (cl-list* (and current selected) 0 lines))))))

(defvar romacs-complete--preview-state nil
  "The selection last considered for preview, and where it would fit.")

(defconst romacs-complete--preview-buffer " *romacs-complete-preview*")

(defvar romacs-complete-preview-functions nil
  "Completion categories and their preview providers.
A provider gets the selected name, available columns and lines and a
callback for its snapshot.  It runs in the reader, after a short idle.
If a name can refer to different items, set `romacs-complete-preview-item'
in table metadata to a function mapping the name to its target or id.")

(defvar-local romacs-complete--provider nil)
(defvar romacs-complete--preview-timer nil)
(defvar romacs-complete--preview-job nil)
(defvar romacs-complete--preview-window nil)

(defun romacs-complete--preview-provider ()
  (setq romacs-complete--provider
        (or (romacs-complete--metadata-get 'romacs-complete-preview)
            (alist-get (romacs-complete--metadata-get 'category) romacs-complete-preview-functions))))

(defun romacs-complete--preview-rows (root wide)
  "Allow up to twenty lines beside the preview in ROOT."
  (setq romacs-complete--preview-limit
        (and wide (min 20 (floor (* 0.55 (/ (frame-native-height root) (frame-char-height root))))))))

(defconst romacs-complete--list-inset 1
  "Columns before a row's icon and between the selection and the preview.")

(defun romacs-complete--list-width (columns)
  "Measure one page once.  Keep room for code when COLUMNS permit."
  (or romacs-complete--list-columns
      (let* ((category (romacs-complete--metadata-get 'category))
             (library (memq category '(library-item romacs-link)))
             (minimum (if (eq category 'command) 42 38))
             (extra (pcase category
                      ('command (+ 14 (* 2 romacs-complete--list-inset)))
                      ((or 'library-item 'romacs-link) 26)
                      (_ 6)))
             (longest (cl-loop for i below (min romacs-complete--preview-limit romacs-complete--total)
                               maximize (string-width (aref romacs-complete--candidates i)))))
        (setq romacs-complete--list-columns
              (min (if library (min 66 (- columns 35)) (min (max minimum (- columns 84)) (/ columns 2)))
                   (max (if library 50 34) (+ extra (or longest 0))))))))

(defun romacs-complete--rule-colour ()
  "Match the prompt rule drawn by separate_windows, 15% ink on glass."
  (apply #'format "#%02x%02x%02x"
         (cl-mapcar (lambda (ink glass) (/ (+ (* 3 ink) (* 17 glass) (* 10 257)) (* 20 257)))
                    (color-values (face-foreground 'romacs-complete-name nil t))
                    (color-values (face-background 'romacs-layer-glass nil t)))))

(defun romacs-complete--preview-open (frame)
  "Give FRAME a second pane for the lifetime of this reader."
  (unless (window-live-p romacs-complete--preview-window)
    (let* ((window (frame-root-window frame))
           (buffer (get-buffer-create romacs-complete--preview-buffer))
           (side (split-window window (min (romacs-complete--list-width (window-width window))
                                           (- (window-width window) 35)) 'right)))
      (setq romacs-complete--preview-window side)
      (set-window-parameter side 'no-other-window t)
      (with-current-buffer buffer
        (setq-local face-remapping-alist `((default romacs-complete-name default)
                                           (romacs-markdown-html romacs-complete-name)
                                           (vertical-border (:foreground ,(romacs-complete--rule-colour))))
                    truncate-lines t cursor-type nil mode-line-format nil
                    header-line-format nil buffer-undo-list t
                    buffer-display-table (romacs-layer-make-display-table 0 ?\s 1 ?\s))
        (erase-buffer))
      (set-window-buffer side buffer)
      ;; The layer's rounded selection extends four pixels beyond the text.
      (set-window-margins window 0 romacs-complete--list-inset)
      (set-window-margins side 1 1))))

(defun romacs-complete--image (file type root columns lines)
  "Fit the worker's checked FILE of TYPE within COLUMNS and LINES of ROOT."
  (let ((width (* (1- columns) (frame-char-width root)))
        (height (* (max 1 (1- lines)) (frame-char-height root))))
    (if (eq type 'media)
        (list 'media file width height)
      (create-image file type nil :scale 1 :max-width width
                    :max-height (if (and (eq type 'gif) (> lines 2)) (- height (frame-char-height root)) height)))))

(defun romacs-complete--preview-hint ()
  "The key that plays a recording or a GIF."
  (romacs-key-hint "\\<romacs-complete-map>\\[romacs-complete-play-preview] play/pause"))

(defvar romacs-complete--preview-shown nil
  "Request whose answer is on screen.")

(defun romacs-complete--preview-request ()
  "Identify the selected item and the space available for its preview."
  (let ((window romacs-complete--preview-window)
        (name (if romacs-complete--candidates (romacs-complete--candidate) ""))
        (item (romacs-complete--metadata-get 'romacs-complete-preview-item)))
    (list (current-buffer) name (- (window-body-width window) 2) (window-body-height window)
          (and item (not (string-empty-p name)) (funcall item name)))))

(defun romacs-complete-play-preview ()
  "Play or pause the selected local recording or GIF beside the prompt."
  (interactive)
  (unless (and (window-live-p romacs-complete--preview-window)
               romacs-complete--preview-shown
               (eq romacs-complete--preview-shown romacs-complete--preview-state)
               (equal romacs-complete--preview-state (romacs-complete--preview-request)))
    (user-error "No file preview"))
  (romacs-media-preview-toggle (window-buffer romacs-complete--preview-window)))

(defun romacs-complete--preview-stop ()
  "Invalidate the pending result before releasing a reader or asking a question."
  (when romacs-complete--preview-timer (cancel-timer romacs-complete--preview-timer))
  (let ((job romacs-complete--preview-job))
    (setq romacs-complete--preview-state nil romacs-complete--preview-shown nil
          romacs-complete--preview-timer nil romacs-complete--preview-job nil)
    (when (and job (not (isolate-future-done-p job))) (isolate-future-cancel job))))

(defun romacs-complete--preview-clear ()
  "Release the preview even if its window has already gone."
  (when (or romacs-complete--preview-state romacs-complete--preview-window)
    (romacs-complete--preview-stop)
    (let ((window romacs-complete--preview-window))
      (setq romacs-complete--preview-window nil)
      (when (window-live-p window)
        (set-window-margins (frame-first-window (window-frame window)) 0 0)
        (delete-window window)))
    (when-let* ((buffer (get-buffer romacs-complete--preview-buffer)))
      (with-current-buffer buffer
        (romacs-media-preview-clear)
        (erase-buffer))
      (romacs--release-claim buffer))))

(defun romacs-complete--whole-rows (window)
  "Stop the snapshot before a partial last row, including a wrapped one."
  (when-let* ((y (1- (window-body-height window t)))
              (hit (ignore-errors (posn-at-x-y 0 y window)))
              (start (posn-point hit))
              (cut (nth 3 (pos-visible-in-window-p start window t)))
              ((> cut 0)))
    (narrow-to-region (point-min) start)))

(defun romacs-complete--comment-line-p (line)
  "Whether LINE is commentary rather than a banner or code after a comment."
  (let ((body (string-trim line)))
    (when-let* ((start (get-text-property 0 'romacs-preview-comment body)))
      (and (string-match-p "[[:alnum:]]" body)
           (not (string-match-p (rx "*/" any) body))
           (or (eql 0 (string-match-p start body))
               (and (string-prefix-p "*" body)
                    (memq (get-text-property 0 'face body) '(font-lock-comment-face font-lock-doc-face))))))))

(defun romacs-complete--code-line (line width)
  "Wrap a full line of commentary at words.  Clip code at WIDTH."
  (if (romacs-complete--comment-line-p line)
      (progn (setq-local truncate-lines nil) line)
    (romacs-truncate line width)))

(defun romacs-complete--preview-draw (state content)
  "Draw CONTENT only while STATE is still the active request."
  (when (and (eq state romacs-complete--preview-state)
             (window-live-p romacs-complete--preview-window))
    (with-current-buffer (window-buffer romacs-complete--preview-window)
      (unless (cond ((eq (car-safe content) 'media) (apply #'romacs-media-preview-resize (cdr content)))
                    ((eq (car-safe content) 'image) (romacs-media-preview-refit content)))
        (romacs-media-preview-clear)
        (erase-buffer)
        (pcase content
          ((pred stringp)
           (setq-local truncate-lines (not (text-property-any 0 (length content) 'romacs-preview-prose t content))
                       word-wrap t truncate-partial-width-windows nil)
           (unless (romacs-secret-in 0 (length content) content)
             (setq content (romacs-mask-url-passwords content))
             (insert (if truncate-lines
                         (let ((truncate-string-ellipsis "…"))
                           (mapconcat (lambda (line) (romacs-complete--code-line line (nth 2 state)))
                                      (split-string content "\n") "\n"))
                       content))))
          (`(media ,file ,width ,height)
           (insert "\n")
           (romacs-media-preview-insert file width height (romacs-complete--preview-hint)))
          (`(image . ,properties)
           (insert "\n")
           (romacs-media-preview-image content)
           (when (eq (plist-get properties :type) 'gif)
             (insert "\n" (romacs-complete--preview-hint)))))
        (goto-char (point-min)))
      (setq romacs-complete--preview-shown state)
      (set-window-start romacs-complete--preview-window (point-min))
      (when (stringp content)
        (romacs-complete--whole-rows romacs-complete--preview-window)))))

(defun romacs-complete--preview-start (state)
  "Request STATE's preview in the reader which asked for it."
  (pcase-let ((`(,reader ,name ,width ,lines ,_) state))
    (when (and (eq state romacs-complete--preview-state)
               (active-minibuffer-window) (eq reader (window-buffer (active-minibuffer-window))))
      (setq romacs-complete--preview-timer nil)
      (with-current-buffer reader
        (condition-case err
            (if (string-empty-p name) (romacs-complete--preview-draw state nil)
              (funcall romacs-complete--provider name width lines
                       (lambda (snapshot) (romacs-complete--preview-draw state snapshot))))
          (error (romacs-complete--preview-draw state (error-message-string err))))))))

(defun romacs-complete--preview (_panel)
  "Follow the current selection after typing has paused."
  (when (and romacs-complete--provider (not (romacs-layer-question-reads-p))
             (window-live-p romacs-complete--preview-window))
    (let ((state (romacs-complete--preview-request)))
      (unless (equal state romacs-complete--preview-state)
        (romacs-complete--preview-stop)
        (setq romacs-complete--preview-state state
              romacs-complete--preview-timer
              (run-with-idle-timer 0.09 nil #'romacs-complete--preview-start state))))))

(defun romacs-complete--preview-heading (category name fact width)
  (let* ((icon (if (eq category 'command)
                   (romacs-icons-cell (romacs-icons-for-command (intern-soft name)) 'completion)
                 (romacs-icons-for-completion category name)))
         (room (max 6 (- width 2 (string-width (or icon "")) (string-width fact))))
         (title (romacs-truncate-middle (romacs-mask-url-passwords name) room)))
    (concat icon (propertize title 'face 'romacs-popup-title) "  "
            (propertize fact 'face 'romacs-complete-note) "\n\n")))

(defun romacs-complete--command-preview (name width _lines deliver)
  "Read NAME's binding and documentation in the invoking buffer."
  (funcall deliver
           (when-let* ((command (intern-soft name)) ((commandp command))
                       (source (minibuffer-selected-window)))
             (with-current-buffer (window-buffer source)
               (let ((doc (help-split-fundoc (documentation command) command 'doc))
                     (key (where-is-internal command overriding-local-map t)))
                 (concat (romacs-complete--preview-heading 'command name (if key (key-description key) "") width)
                         (when doc (romacs-complete-preview-prose doc))))))))

(defun romacs-complete--replacement (display)
  "Keep DISPLAY unless it only changes the size or position of the text."
  (when display
    (let ((specs (if (or (vectorp display) (consp (car-safe display))) display (list display))))
      (unless (seq-every-p (lambda (spec) (memq (car-safe spec) '(raise height min-width space-width))) specs)
        display))))

(defun romacs-complete--excerpt-part (at next display)
  "Copy visible text between AT and NEXT, replacing DISPLAY gaps with blanks."
  (unless (or (get-char-property at 'romacs-secret) (get-char-property at 'invisible))
    (cond
     ((null display)
      (let ((text (buffer-substring-no-properties at next)))
        (when-let* ((face (get-char-property at 'face)))
          (put-text-property 0 (length text) 'face face text))
        (when (eq (get-text-property at 'fontified) t)
          (put-text-property 0 (length text) 'fontified t text))
        text))
     ((and (stringp display) (string-blank-p display)) (make-string (length display) ?\s))
     ((or (memq (car-safe display) '(space margin align-to))
          (eq (car-safe (car-safe display)) 'margin)) " "))))

(defun romacs-complete--visible-text (at end)
  "Take only visible text with its faces from AT to END."
  (let ((page (bound-and-true-p romacs-page-mode)) parts)
    (while (< at end)
      (let* ((replacement (romacs-complete--replacement (get-char-property at 'display)))
             (next (if replacement (next-single-char-property-change at 'display nil end)
                     (next-char-property-change at end))))
        (when (and page (> at (point-min)))
          (cond ((and (eq (char-before at) ?\n) (eq (get-char-property at 'face) 'romacs-landing-label))
                 (push "\n" parts))
                ((and (eq (get-char-property at 'romacs-page-stop) 'chip)
                      (eq (char-before at) ?\s)
                      (not (get-char-property (1- at) 'romacs-page-stop)))
                 (push "  " parts))))
        (push (romacs-complete--excerpt-part at next replacement) parts)
        (setq at next)))
    (let ((text (apply #'concat (nreverse parts))))
      (when (and (derived-mode-p 'prog-mode) (stringp comment-start) (not (string-blank-p comment-start)))
        (put-text-property 0 (length text) 'romacs-preview-comment
                           (or comment-start-skip (regexp-quote (string-trim-right comment-start))) text))
      text)))

(defun romacs-complete--directory-rows (names)
  (mapconcat (lambda (entry) (concat (romacs-icons-for-completion 'file entry) entry)) names "\n"))

(defvar dired-re-dir)

(defun romacs-complete--dired-rows (end)
  "Read Dired's listed names up to END without touching the filesystem."
  (save-restriction
    (let (names)
      (narrow-to-region (point) end)
      (while (< (point) end)
        (when-let* ((start (text-property-any (point) (line-end-position) 'dired-filename t))
                    (stop (next-single-property-change start 'dired-filename nil (line-end-position)))
                    (name (romacs-complete--visible-text start stop))
                    ((not (string-empty-p name))))
          (push (if (looking-at-p dired-re-dir) (file-name-as-directory name) name) names))
        (forward-line))
      (romacs-complete--directory-rows (nreverse names)))))

(defun romacs-complete--preview-block (block line first)
  "Return the block enclosing the next line after LINE in BLOCK.
Only FIRST, the document's first line, can start front matter."
  (let ((case-fold-search t))
    (cond
     ((eq block 'unknown) block)
     (block (unless (string-match-p block line) block))
     ((and first (equal line "---")) (rx bos (or "---" "...") eos))
     ((and first (equal line "+++")) (rx bos "+++" eos))
     ((string-match (rx bos (* blank) (group (or (>= 3 "`") (>= 3 "~")))) line)
      (concat (rx bos (* blank)) (match-string 1 line) (rx (* blank) eos)))
     ((string-match (rx bos (* blank) "#+begin_" (group (+ (any alnum "_-")))) line)
      (concat (rx bos (* blank) "#+end_") (match-string 1 line) (rx (* blank) eos)))
     ((string-match-p (rx bos (* blank) ":" (+ (any alnum "_-")) ":" (* blank) eos) line)
      (rx bos (* blank) ":end:" (* blank) eos))
     ((string-match-p (rx bos (* blank) "\\begin{") line) (rx bos (* blank) "\\end{")))))

(defun romacs-complete--preview-block-at (start)
  "Find the block open at START, keeping the scan bounded."
  (if (or (buffer-narrowed-p) (> (- start (point-min)) 4096)) 'unknown
    (save-excursion
      (save-restriction
        (narrow-to-region (point-min) start)
        (goto-char (point-min))
        (let (block)
          (while (re-search-forward (rx bol (* blank) (any "#`~\\.:+-")) start t)
            (setq block (romacs-complete--preview-block
                         block (buffer-substring-no-properties (match-beginning 0) (pos-eol))
                         (= (match-beginning 0) (point-min)))))
          block)))))

(defun romacs-complete--prose-line-p (line)
  "Exclude structure and alignment, including tables in documentation."
  (not (string-match-p
        (rx (or (seq bos (or eos blank ">" "<" "#" ":" "[" "\\" "(fn " "---" "==="
                             "SCHEDULED:" "DEADLINE:" "CLOSED:" "http://" "https://"
                             (seq (= 4 digit) "-" (= 2 digit) "-") (seq (= 2 digit) ":" (= 2 digit) ":")
                             (seq (+ (not (any ", "))) "," (not blank))
                             (seq (or (+ "*") "-" "+" (seq (+ digit) (any ")."))) blank)))
                (seq (or blank "\\") eos) "|" "\t" (seq (not (any ".!?")) "  ")))
        line)))

(defun romacs-complete-preview-prose (text &optional block)
  "Reflow hard-wrapped prose in TEXT, possibly beginning inside BLOCK.
Join only where the next word would have passed a typical fill column."
  (let (previous pieces)
    (dolist (line (split-string text "\n"))
      (let* ((next (romacs-complete--preview-block block line (null pieces)))
             (plain (and (not block) (not next) (romacs-complete--prose-line-p line))))
        (when pieces
          (push (if (and previous plain
                         (> (+ (string-width previous) 1
                               (string-width (substring line 0 (string-search " " line)))) 65))
                    " " "\n")
                pieces))
        (push line pieces)
        (setq block next previous (and plain line))))
    (propertize (apply #'concat (nreverse pieces)) 'romacs-preview-prose t)))

(defun romacs-complete--prose-file-p (file)
  (not (and file (member (file-name-nondirectory file) '("CMakeLists.txt" "requirements.txt")))))

(defun romacs-complete--private-buffer-p ()
  "An indirect buffer shares the privacy of its source."
  (or romacs-preview-private (romacs-decrypted-buffer-p)
      (with-current-buffer (or (buffer-base-buffer) (current-buffer))
        (or romacs-preview-private
            (romacs-complete--private-file-p buffer-file-name)
            (romacs-complete--private-file-p buffer-file-truename)))))

(defconst romacs-complete--preview-modes
  '(("el" . emacs-lisp-mode) ("py" . python-mode) ("c" . c-mode) ("rs" . rust-ts-mode)
    ("org" . org-mode) ("md" . romacs-markdown-mode)))

(defun romacs-complete--preview-mode-p (mode)
  "Accept the file modes and their shipped tree-sitter replacements."
  (or (memq mode '(python-ts-mode c-ts-mode)) (rassq mode romacs-complete--preview-modes)))

(defun romacs-complete--keep-fontified (body coloured)
  "Keep BODY's fontified runs and Org document faces in COLOURED.
Other faces can outlive the markup that gave them to a buried buffer."
  (when (equal body coloured)
    (let ((at 0) (end (length body)))
      (while (< at end)
        (let ((next (next-property-change at body end))
              (face (get-text-property at 'face body)))
          (when (or (get-text-property at 'fontified body)
                    (memq face '(org-document-title org-document-info org-document-info-keyword)))
            (put-text-property at next 'face face coloured))
          (setq at next))))
    coloured))

(defconst romacs-complete--colour-limit 4096
  "Maximum number of characters to colour in a preview.")

(defun romacs-complete--markdown-body (text answer block)
  "Keep source colours before hiding links and reflowing the visible TEXT."
  (when-let* ((coloured (romacs-complete--keep-fontified text answer)))
    (with-temp-buffer
      (insert coloured)
      (romacs-complete-preview-prose (romacs-complete--visible-text (point-min) (point-max)) block))))

(defun romacs-complete--colour-from-start (start end text block deliver)
  "Parse TEXT with its opening context, then return only the excerpt."
  (let ((markdown (eq major-mode 'romacs-markdown-mode)))
    (when-let* (((<= (- (if markdown start end) (point-min)) romacs-complete--colour-limit))
                ((or markdown (not (text-property-any start end 'fontified t))))
                (prefix (romacs-complete--visible-text (point-min) start))
                (head (substring-no-properties (concat prefix text)))
                ((romacs-complete--colourable-p major-mode head)))
      (romacs-complete--request
       'romacs-complete--colour-head (list major-mode head nil markdown)
       (lambda (answer)
         (when-let* (((equal head answer))
                     (part (substring answer (length prefix))))
           (funcall deliver (if markdown (romacs-complete--markdown-body text part block) part))))))))

(defun romacs-complete--omit-cut-authority (start &optional full)
  "Back up to a URL's scheme if the cut could hide the @ after a password.
Stop at START.  FULL means the file read reached its byte limit."
  (when (and (not (bolp)) (or (not (eolp)) (and full (eobp))))
    (let ((cut (point)))
      (skip-chars-backward "^/?# \t\n\r" start)
      (if (and (>= (- (point) 3) start)
               (equal (buffer-substring-no-properties (- (point) 3) (point)) "://"))
          (progn (backward-char 3) (skip-chars-backward "a-zA-Z0-9+.-" start))
        (goto-char cut)))))

(defun romacs-complete--buffer-text (lines deliver)
  "Show LINES around point.  Fill in missing colours only with known context."
  (save-excursion
    (let* ((page (bound-and-true-p romacs-page-mode))
           (prose (and (not page) (derived-mode-p 'text-mode) (romacs-complete--prose-file-p buffer-file-name)))
           (here (if page (point-min) (point)))
           (start (max (point-min) (- here 4096)))
           (end (min (point-max) (+ here 8192))))
      (save-restriction
        (narrow-to-region start end)
        (goto-char here)
        (forward-line (- (/ lines 3)))
        (setq start (point))
        (forward-line lines)
        (setq end (point)))
      ;; Either cut can leave a password without its URL scheme or host.
      (save-restriction
        (widen)
        (goto-char end)
        (romacs-complete--omit-cut-authority start)
        (setq end (point))
        (goto-char start)
        (unless (bolp)
          (skip-chars-forward "^ \t\n\r" end)
          (setq start (point))))
      (let* ((text (if (derived-mode-p 'dired-mode) (romacs-complete--dired-rows end)
                     (romacs-complete--visible-text start end)))
             (block (and prose (romacs-complete--preview-block-at start)))
             (body (if prose (romacs-complete-preview-prose text block) text))
             (show (lambda (result)
                     (when-let* ((coloured (romacs-complete--keep-fontified body result)))
                       (funcall deliver coloured)))))
        (if (or page (derived-mode-p 'messages-buffer-mode))
            (funcall deliver (propertize (if page (string-trim-left text) text) 'romacs-preview-prose t))
          (funcall deliver body)
          (when (and (romacs-complete--preview-mode-p major-mode)
                     (not (or (buffer-narrowed-p) (eq block 'unknown)))
                     (text-property-not-all start end 'fontified t))
            (if (eq major-mode 'org-mode)
                (romacs-complete--request-org body block show)
              (romacs-complete--colour-from-start start end text block deliver))))))))

(defun romacs-complete--buffer-preview (name width lines deliver)
  "Show a bounded excerpt at point or the saved image, leaving NAME where it is."
  (if-let* ((source (get-buffer name)))
      (with-current-buffer source
        (let ((heading (romacs-complete--preview-heading 'buffer name (format-mode-line mode-name) width)))
          (cond
           ((romacs-complete--private-buffer-p) (funcall deliver heading))
           ((and (derived-mode-p 'image-mode) (not (buffer-modified-p))
                 buffer-file-name (not (file-remote-p buffer-file-name))
                 (not (find-file-name-handler buffer-file-name 'insert-file-contents)))
            (romacs-complete--request-file buffer-file-name width lines deliver))
           (t (romacs-complete--buffer-text lines (lambda (body) (funcall deliver (concat heading body))))))))
    (funcall deliver nil)))

(defun romacs-complete--colourable-p (mode text)
  "Colour markup by prefix, and code only for small, short-lined excerpts."
  (or (memq mode '(org-mode romacs-markdown-mode))
      (and (<= (length text) romacs-complete--colour-limit) (not (string-match-p ".\\{256\\}" text)))))

(defvar org-hide-emphasis-markers)
(defvar org-heading-regexp)
(defvar org-level-faces)
(defvar romacs-markdown-faces)
(declare-function org-do-emphasis-faces "org" (limit))
(declare-function romacs-markdown--fontify-buffer "markdown.rs" (beg end faces))

(defun romacs-complete--org-title ()
  "Give a title its final height even before Org loads."
  (when (looking-at (rx (* blank) (group "#+title:") (* blank)))
    (put-text-property (point) (match-end 1) 'face 'org-document-info-keyword)
    (put-text-property (match-end 0) (pos-eol) 'face 'org-document-title)))

(defun romacs-complete--colour-org (block)
  "Colour headings and ordinary text, leaving literal lines in BLOCK alone."
  (require 'org)
  (require 'org-element)
  (goto-char (point-min))
  (let ((org-hide-emphasis-markers nil))
    (while (not (eobp))
      (let* ((end (pos-eol))
             (next (romacs-complete--preview-block block (buffer-substring-no-properties (point) end) (bobp))))
        (unless block (romacs-complete--org-title))
        (unless (or block next (looking-at-p (rx (* blank) (any "#:"))))
          (when (looking-at org-heading-regexp)
            (let ((level (- (match-end 1) (match-beginning 1) 1)))
              (put-text-property (point) end 'face (nth (% level (length org-level-faces)) org-level-faces))))
          (save-restriction
            (narrow-to-region (point) end)
            (while (org-do-emphasis-faces end))))
        (setq block next)
        (forward-line)))))

(defun romacs-complete--colour-head (mode text &optional block keep-hidden)
  "Colour a short excerpt in the worker.  TEXT never selects a mode.
Start code modes on an empty buffer.  For markup use just the passive
formatters, ignoring document settings and embedded languages.
KEEP-HIDDEN preserves offsets for merging colours from a live buffer."
  (or (and (romacs-complete--preview-mode-p mode) (romacs-complete--colourable-p mode text)
           (ignore-errors
             (with-temp-buffer
               (let* ((inhibit-message t) (message-log-max nil)
                      (limit romacs-complete--colour-limit)
                      (head (if (> (length text) limit) (substring text 0 limit) text)))
                 (pcase mode
                   ('org-mode (insert head) (romacs-complete--colour-org block))
                   ('romacs-markdown-mode
                    (require 'romacs-markdown)
                    (insert head)
                    (with-silent-modifications
                      (romacs-markdown--fontify-buffer (point-min) (point-max) romacs-markdown-faces)))
                   (_ (delay-mode-hooks (funcall mode))
                      (insert head)
                      (font-lock-ensure)))
                 (let ((coloured (if keep-hidden (buffer-string)
                                   (romacs-complete--visible-text (point-min) (point-max)))))
                   (if (eq head text) coloured (concat coloured (substring text limit))))))))
      text))

(defun romacs-complete--text-head (file size age lines)
  "Read at most 16 KiB, colouring only the visible lines, in the worker."
  (let ((limit 16384))
    (with-temp-buffer
      (let* ((full (= (romacs-media-preview-insert-text file limit) limit))
             (binary (search-backward "\0" nil t))
             (mode (cdr (assoc-string (or (file-name-extension file) "") romacs-complete--preview-modes))))
        (cons (concat (file-size-human-readable size 'si " " "B") " · " age
                      (cond (binary " · Binary") ((> size limit) " · First 16 KiB")))
              (unless binary
                (goto-char (point-min))
                (when (eq mode 'org-mode) (romacs-complete--org-title))
                (forward-line lines)
                (when (and full (eobp))
                  ;; A split UTF-8 character leaves up to three raw bytes.
                  (cl-loop repeat 3 while (eq (char-charset (char-before)) 'eight-bit)
                           do (backward-char)))
                (romacs-complete--omit-cut-authority (point-min) full)
                (let ((text (if (eq mode 'org-mode) (buffer-substring (point-min) (point))
                              (romacs-complete--colour-head mode (buffer-substring-no-properties (point-min) (point))))))
                  (if (and (romacs-complete--prose-file-p file)
                           (string-match-p "\\.\\(txt\\|md\\|org\\|rst\\)\\'" file))
                      (romacs-complete-preview-prose text)
                    text))))))))

(defun romacs-complete--read-head (file lines type limit private)
  "Check FILE and obtain its snapshot in the worker, including for media."
  (let* ((file-name-handler-alist nil) (romacs-complete-private-files private)
         (file (file-truename file)))
    (cond
     ((romacs-complete--private-file-p file) '("Private"))
     ((file-directory-p file)
      (cons 'directory
            (mapcar (lambda (entry) (if (file-directory-p (expand-file-name entry file))
                                         (file-name-as-directory entry) entry))
                    (directory-files file nil directory-files-no-dot-files-regexp nil lines))))
     ((and (file-regular-p file) (file-readable-p file))
      (let* ((attrs (file-attributes file))
             (size (file-attribute-size attrs)))
        (cond
         ((and type (or (eq type 'media) (null limit) (<= size limit))) (cons 'image type))
         (type (list (file-size-human-readable size 'si " " "B")))
         (t (romacs-complete--text-head
             file size (romacs-age (float-time (file-attribute-modification-time attrs)) (float-time)) lines)))))
     (t '("Unavailable")))))

(defun romacs-complete--file-snapshot (file result width lines)
  (if (eq (car result) 'image)
      (romacs-complete--image file (cdr result) (romacs-chrome-root-frame) width lines)
    (let ((dir (eq (car result) 'directory))
          (title (file-name-nondirectory (directory-file-name file))))
      (concat (romacs-complete--preview-heading 'file (if dir (concat title "/") title)
                                               (if dir "Directory" (car result)) width)
              (if dir (romacs-complete--directory-rows (cdr result))
                (cdr result))))))

(defun romacs-complete--request (function args deliver)
  "Run FUNCTION on ARGS in the worker.  Deliver only the latest answer."
  (let* ((request romacs-complete--preview-state)
         (isolate-boot (if (eq isolate-boot 'bare) 'source isolate-boot))
         (job (apply #'isolate-spawn function
                     (append args '(:require (romacs-quantity romacs-complete-preview))))))
    (if (not (eq request romacs-complete--preview-state)) (isolate-future-cancel job)
      (setq romacs-complete--preview-job job)
      (isolate-on-done
       job (lambda (done)
             (when (eq done romacs-complete--preview-job)
               (setq romacs-complete--preview-job nil)
               (funcall deliver (ignore-errors (isolate-await done)))))))))

(defun romacs-complete--request-org (body block deliver)
  "Colour the reflowed BODY so emphasis can span a hard wrap."
  (romacs-complete--request
   'romacs-complete--colour-head (list 'org-mode (substring-no-properties body) block)
   (lambda (text)
     (when text
       (unless (facep 'org-level-1) (require 'org-faces))
       (funcall deliver (propertize text 'romacs-preview-prose t))))))

(defun romacs-complete--request-file (file width lines deliver)
  (let ((type (or (and (romacs-media-preview-file-p file) 'media) (image-supported-file-p file)))
        (state romacs-complete--preview-state)
        (show (lambda (answer)
                (funcall deliver (and answer (ignore-errors (romacs-complete--file-snapshot file answer width lines)))))))
    (romacs-complete--request
     'romacs-complete--read-head
     (list file (max 1 (- lines 2)) type large-file-warning-threshold romacs-complete-private-files)
     (lambda (result)
       (funcall show result)
       ;; Loading Org can take longer than reading the file.
       (when (and (eq state romacs-complete--preview-state)
                  (stringp (cdr result)) (equal (file-name-extension file) "org"))
         (romacs-complete--request-org (cdr result) nil (lambda (text) (funcall show (cons (car result) text)))))))))

(defun romacs-complete-preview-file (name width lines deliver)
  "Fetch a local preview of NAME without visiting it."
  (let ((file (unless (or (file-remote-p default-directory) (file-remote-p name))
                (expand-file-name name))))
    (cond
     ((romacs-complete--private-file-p file)
      (funcall deliver (romacs-complete--preview-heading 'file (file-name-nondirectory file) "Private" width)))
     ((or (not file) (find-file-name-handler file 'insert-file-contents)) (funcall deliver nil))
     (t (if-let* ((source (get-file-buffer file)))
            (romacs-complete--buffer-preview (buffer-name source) width lines deliver)
          (romacs-complete--request-file file width lines deliver))))))

(defun romacs-complete--file-name-preview (name width lines deliver)
  "Decode NAME as read by `read-file-name' before previewing it."
  (romacs-complete-preview-file (substitute-in-file-name name) width lines deliver))

(dolist (entry '((command . romacs-complete--command-preview)
                 (buffer . romacs-complete--buffer-preview)
                 (project-buffer . romacs-complete--buffer-preview)
                 (file . romacs-complete--file-name-preview)
                 (project-file . romacs-complete-preview-file)))
  (setf (alist-get (car entry) romacs-complete-preview-functions) (cdr entry)))

(provide 'romacs-complete-preview)
;;; romacs-complete-preview.el ends here
