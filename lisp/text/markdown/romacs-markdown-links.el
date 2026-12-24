;;; romacs-markdown-links.el --- Inspect, follow, and edit Markdown links -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Shared link resolution, render-time link identity annotation,
;; inspection, opening, and Org-like `C-c C-l' editing for
;; `romacs-markdown-mode' and Markdown renderers such as agent chats
;; (`romacs-agent-log-mode').  Parsing and label bounds stay in Rust
;; (`romacs-markdown--links' and `romacs-markdown--fontify-buffer' via
;; pulldown-cmark).

;;; Code:

(require 'romacs-markdown)
(require 'romacs-key-hint)
(require 'seq)
(require 'subr-x)

(defvar org-link-frame-setup)
(declare-function url-filename "url-parse" (urlobj))
(declare-function url-generic-parse-url "url-parse" (url))
(declare-function url-host "url-parse" (urlobj))
(declare-function url-target "url-parse" (urlobj))
(declare-function url-unhex-string "url-util" (str &optional allow-newlines))
(declare-function romacs-markdown--block-at "markdown.rs" (pos))
(declare-function romacs-markdown--fontify-buffer "markdown.rs" (beg end faces))
(declare-function romacs-markdown--links "markdown.rs" (beg end))
(declare-function documents-open-link "documents" (path &optional argument))
(declare-function gnosis-nodes-select "gnosis-nodes" (value table &optional restrictions flatten))
(declare-function gnosis-nodes-goto-id "gnosis-nodes" (&optional id))
(declare-function gnosis-library-cite-open "gnosis-library-cite" (path &optional argument validate))
(declare-function gnosis-lecture-open "gnosis-lecture" (path &optional argument validate))
(declare-function gnosis-model-explore-open "gnosis-model-explore" (resource &key view labels highlight))
(declare-function org-id-open "org-id" (link arg))

;;; Parser-owned label bounds

(defun romacs-markdown--link-close-in-buf (lbeg lend)
  "Return the buffer position of the closing `]' of link LBEG..LEND, or nil.
Requires `romacs-markdown-link' invisibility from Rust on LBEG..LEND."
  (when (and (< lbeg lend) (= (char-after lbeg) ?\[))
    (cond
     ((eq (get-text-property lbeg 'invisible) 'romacs-markdown-link)
      (text-property-any (1+ lbeg) lend 'invisible 'romacs-markdown-link))
     ((and (< (1+ lbeg) lend) (= (char-after (1+ lbeg)) ?\]))
      (1+ lbeg)))))

(defun romacs-markdown--link-label-in-buf (lbeg lend)
  "Extract the label of link LBEG..LEND using parser-owned invisibility bounds."
  (let ((ch (char-after lbeg)))
    (cond
     ((and (= ch ?<) (= (char-after (1- lend)) ?>))
      (buffer-substring-no-properties (1+ lbeg) (1- lend)))
     ((when-let* ((close (romacs-markdown--link-close-in-buf lbeg lend)))
        (buffer-substring-no-properties (1+ lbeg) close)))
     (t (buffer-substring-no-properties lbeg lend)))))

(defun romacs-markdown--inline-link-at-p (lbeg lend)
  "Return non-nil when link LBEG..LEND is an inline `[label](...)' link."
  (when-let* ((close (romacs-markdown--link-close-in-buf lbeg lend)))
    (and (< (1+ close) lend) (= (char-after (1+ close)) ?\())))

(defun romacs-markdown--link-label-via-parse (text lbeg lend)
  "Return (LABEL . INLINE-P) for link LBEG..LEND (1-based) in TEXT."
  (with-temp-buffer
    (insert text)
    (with-silent-modifications
      (romacs-markdown--fontify-buffer (point-min) (point-max) nil))
    (cons (romacs-markdown--link-label-in-buf lbeg lend)
          (romacs-markdown--inline-link-at-p lbeg lend))))

;;; Native link resolution

(defun romacs-markdown-links-in-string (text &optional extra-defs)
  "Return Markdown links in TEXT as a list of (BEG END LABEL DEST).
BEG and END are 0-based character offsets into TEXT.  EXTRA-DEFS, when
non-nil, is appended after a blank line to supply external reference
definitions without shifting offsets in TEXT."
  (let ((len (length text)))
    (with-temp-buffer
      (insert text)
      (when (and extra-defs (not (string-empty-p extra-defs)))
        (insert "\n\n" extra-defs "\n"))
      (let ((limit (1+ len))
            (links (romacs-markdown--links (point-min) (point-max)))
            (out nil))
        (when links
          (with-silent-modifications
            (romacs-markdown--fontify-buffer (point-min) limit nil))
          (pcase-dolist (`(,lbeg ,lend . ,dest) links)
            (when (<= lend limit)
              (push (list (1- lbeg) (1- lend)
                          (romacs-markdown--link-label-in-buf lbeg lend)
                          dest)
                    out))))
        (nreverse out)))))

(defun romacs-markdown-links-in-region (beg end)
  "Return Markdown links in BEG..END as a list of (START END LABEL DEST).
START and END are buffer positions.  Parses in a temporary buffer so
non-Markdown buffers do not build a whole-buffer block index."
  (mapcar (pcase-lambda (`(,lstart ,lend ,label ,dest))
            (list (+ beg lstart) (+ beg lend) label dest))
          (romacs-markdown-links-in-string (buffer-substring-no-properties beg end))))

(defun romacs-markdown-link-at (pos &optional beg end)
  "Return the Markdown link holding POS as (START END LABEL DEST), or nil.
When BEG and END are given, parse BEG..END as a standalone document;
otherwise use the current buffer's block index, and a full native parse
for a reference link the text outside its block may define."
  (if (and beg end)
      (seq-find (pcase-lambda (`(,lbeg ,lend . ,_)) (and (<= lbeg pos) (< pos lend)))
                (romacs-markdown-links-in-region beg end))
    (save-restriction
      (widen)
      (pcase-let* ((`(,bbeg . ,bend) (romacs-markdown--block-at pos))
                   (link (seq-find (pcase-lambda (`(,lbeg ,lend . ,_)) (and (<= lbeg pos) (< pos lend)))
                                   (romacs-markdown--links bbeg bend))))
        (when link
          (pcase-let* ((`(,lbeg ,lend . ,dest) link)
                       (has-invis (or (eq (get-text-property lbeg 'invisible) 'romacs-markdown-link)
                                      (= (char-after lbeg) ?<)
                                      (and (< (1+ lbeg) lend) (= (char-after (1+ lbeg)) ?\]))))
                       (parsed (unless has-invis
                                 (romacs-markdown--link-label-via-parse
                                  (buffer-substring-no-properties (point-min) (point-max)) lbeg lend)))
                       (label (if has-invis (romacs-markdown--link-label-in-buf lbeg lend) (car parsed)))
                       (inline-p (if has-invis (romacs-markdown--inline-link-at-p lbeg lend) (cdr parsed))))
            ;; The document's first definition of a label is the one.
            (when (and (not inline-p) (= (char-after lbeg) ?\[)
                       (or (> bbeg (point-min)) (string-empty-p dest)))
              (when-let* ((full (seq-find (pcase-lambda (`(,fbeg ,fend . ,_))
                                            (and (= fbeg lbeg) (= fend lend)))
                                          (romacs-markdown--links (point-min) (point-max)))))
                (setq dest (cddr full))))
            (list lbeg lend label dest)))))))

;;; Render-time link identity for plain strings

(defun romacs-markdown-plain-string-with-links (text &optional limit)
  "Like `romacs-markdown-plain-string', tagging links with target metadata.
Each link carries `romacs-markdown-link-target' as (LABEL . DEST).
When LIMIT is non-nil, only the first LIMIT characters of TEXT are
rendered while still resolving reference definitions from all of TEXT."
  (let ((descriptive romacs-markdown-link-descriptive))
    (with-temp-buffer
      (insert text)
      (let* ((cutoff (if limit (min (point-max) (+ (point-min) limit)) (point-max)))
             (links (romacs-markdown--links (point-min) (point-max)))
             (codes (with-silent-modifications
                      (cddr (romacs-markdown--fontify-buffer (point-min) cutoff romacs-markdown-faces)))))
        (romacs-markdown--colour-codes codes)
        (romacs-markdown-hide-markup (point-min) cutoff)
        (romacs-markdown--bar-quotes (point-min) cutoff)
        (romacs-markdown--box-codes codes cutoff t)
        (pcase-dolist (`(,lbeg ,lend . ,dest) links)
          (when (and (< lbeg cutoff) (not (string-empty-p dest)))
            (let ((label (romacs-markdown--link-label-in-buf lbeg (min lend cutoff))))
              (put-text-property lbeg (min lend cutoff)
                                 'romacs-markdown-link-target (cons label dest)))))
        (unless descriptive
          (romacs-markdown-clear-link-invisibility (point-min) cutoff))
        (let ((at (point-min))
              (drop (if descriptive '(romacs-markdown-markup romacs-markdown-link) '(romacs-markdown-markup)))
              (parts nil))
          (while (< at cutoff)
            (let ((next (next-single-property-change at 'invisible nil cutoff)))
              (unless (memq (get-text-property at 'invisible) drop)
                (push (buffer-substring at next) parts))
              (setq at next)))
          (apply #'concat (nreverse parts)))))))

;;; Opening links

(defvar romacs-markdown-link-handlers nil
  "Alist mapping lowercase URI schemes to link handlers.
Each entry is (SCHEME . HANDLER), where SCHEME is a lowercase scheme
string without a trailing colon (for example \"id\" or \"gnosis-model\")
and HANDLER is called with (REST OTHER-WINDOW) where REST is the part
after \"SCHEME:\".")

(defun romacs-markdown-register-link-handler (scheme handler)
  "Register HANDLER for Markdown URI SCHEME in `romacs-markdown-link-handlers'."
  (let ((key (downcase scheme)))
    (setf (alist-get key romacs-markdown-link-handlers nil nil #'equal) handler)))

(defun romacs-markdown--parse-line-fragment (fragment)
  "Parse GitHub/editor line anchor FRAGMENT (e.g. `L10', `L10-L20', `L10C4').
Return (LINE . COL) with integers or nil."
  (when (and fragment
             (string-match "\\`L\\([0-9]+\\)\\(?:C\\([0-9]+\\)\\)?\\(?:-L?[0-9]+\\(?:C[0-9]+\\)?\\)?\\'" fragment))
    (cons (string-to-number (match-string 1 fragment))
          (and (match-string 2 fragment) (string-to-number (match-string 2 fragment))))))

(defun romacs-markdown--parse-page-fragment (fragment)
  "Parse page anchor FRAGMENT (e.g. `page=13') as a positive integer, or nil."
  (let ((case-fold-search t))
    (when (and fragment (string-match "\\`page=\\([1-9][0-9]*\\)\\(?:&.*\\)?\\'" fragment))
      (string-to-number (match-string 1 fragment)))))

(defun romacs-markdown--in-target-window (other-window fn)
  "Call FN, selecting another window first when OTHER-WINDOW is non-nil.
Binds `org-link-frame-setup' to open files in the selected window so Org
link openers never switch windows a second time."
  (when other-window
    (select-window (or (and (not (one-window-p t)) (next-window nil 'no-minibuf))
                       (split-window-sensibly)
                       (selected-window))))
  (let ((org-link-frame-setup
         (cons '(file . find-file)
               (and (boundp 'org-link-frame-setup) org-link-frame-setup))))
    (funcall fn)))

(defun romacs-markdown--open-document (path page other-window)
  "Open document PATH at physical PAGE via `documents-open-link'.
Select another window first when OTHER-WINDOW is non-nil."
  (require 'documents)
  (romacs-markdown--in-target-window
   other-window
   (lambda () (documents-open-link (format "%s::%d" path page)))))

(defun romacs-markdown--open-id-link (id other-window)
  "Open Org or Gnosis node ID, in another window when OTHER-WINDOW is non-nil."
  (when (string-empty-p id) (user-error "Empty id link"))
  (romacs-markdown--in-target-window
   other-window
   (lambda ()
     (if (and (require 'gnosis-nodes nil t)
              (ignore-errors
                (or (gnosis-nodes-select 'file 'nodes `(= id ,id))
                    (gnosis-nodes-select 'file 'journal `(= id ,id)))))
         (gnosis-nodes-goto-id id)
       (require 'org-id)
       (org-id-open id nil)))))

(defun romacs-markdown--open-gnosis-cite-link (rest other-window)
  "Open citation REST in the selected window or another if OTHER-WINDOW."
  (require 'gnosis-library-cite)
  (romacs-markdown--in-target-window other-window (lambda () (gnosis-library-cite-open rest))))

(defun romacs-markdown--open-gnosis-lecture-link (rest other-window)
  "Open `gnosis-lecture:' link payload REST, in another window when OTHER-WINDOW."
  (require 'gnosis-lecture)
  (romacs-markdown--in-target-window other-window (lambda () (gnosis-lecture-open rest))))

(defun romacs-markdown--open-gnosis-model-link (rest other-window)
  "Open `gnosis-model:' link payload REST (RESOURCE or RESOURCE#TARGET).
Select another window first when OTHER-WINDOW is non-nil."
  (let* ((parts (split-string rest "#"))
         (resource (car parts))
         (target (or (and (cadr parts) (not (string-empty-p (cadr parts))) (cadr parts))
                     (when (string-match "\\`\\([^?]+\\)\\?target=\\([^&]+\\)" resource)
                       (prog1 (match-string 2 resource)
                         (setq resource (match-string 1 resource)))))))
    (when (string-empty-p resource) (user-error "Invalid gnosis-model link"))
    (require 'gnosis-model-explore)
    (romacs-markdown--in-target-window
     other-window
     (lambda ()
       (gnosis-model-explore-open resource :highlight (and target (list target)))))))

(romacs-markdown-register-link-handler "id" #'romacs-markdown--open-id-link)
(romacs-markdown-register-link-handler "gnosis-cite" #'romacs-markdown--open-gnosis-cite-link)
(romacs-markdown-register-link-handler "gnosis-lecture" #'romacs-markdown--open-gnosis-lecture-link)
(romacs-markdown-register-link-handler "gnosis-model" #'romacs-markdown--open-gnosis-model-link)

(defun romacs-markdown--open-scheme (dest other-window)
  "Dispatch DEST through `romacs-markdown-link-handlers' if its scheme matches."
  (when (string-match "\\`\\([a-zA-Z][a-zA-Z0-9+.-]*\\):\\(.*\\)\\'" dest)
    (when-let* ((handler (alist-get (downcase (match-string 1 dest))
                                    romacs-markdown-link-handlers nil nil #'equal)))
      (funcall handler (match-string 2 dest) other-window)
      t)))

(defun romacs-markdown--split-file-line-col (raw base-dir)
  "Resolve RAW against BASE-DIR as an existing file with optional `:LINE[:COL]'.
Return (PATH LINE . COL) when an existing file matches, or nil."
  (let ((dir (or base-dir default-directory)))
    (cond
     ((file-exists-p (expand-file-name raw dir))
      (list (expand-file-name raw dir) nil))
     ((and (string-match "\\`\\(.+\\):\\([0-9]+\\):\\([0-9]+\\)\\'" raw)
           (file-exists-p (expand-file-name (match-string 1 raw) dir)))
      (cons (expand-file-name (match-string 1 raw) dir)
            (cons (string-to-number (match-string 2 raw))
                  (string-to-number (match-string 3 raw)))))
     ((and (string-match "\\`\\(.+\\):\\([0-9]+\\)\\'" raw)
           (file-exists-p (expand-file-name (match-string 1 raw) dir)))
      (cons (expand-file-name (match-string 1 raw) dir)
            (cons (string-to-number (match-string 2 raw)) nil))))))

(defun romacs-markdown--decode-url-path (raw)
  "Percent-decode URL path RAW into a UTF-8 string, even with mixed Unicode."
  (require 'url-util)
  (decode-coding-string (url-unhex-string (encode-coding-string raw 'utf-8)) 'utf-8))

(defun romacs-markdown--file-url-parts (dest &optional local-only)
  "Decode a local `file://' URL DEST into (PATH LINE . COL) or (:page PATH . PAGE).
With LOCAL-ONLY, return nil before probing a decoded remote path."
  (require 'url-parse)
  (let* ((parsed (url-generic-parse-url dest))
         (host (url-host parsed))
         (raw-path (romacs-markdown--decode-url-path (or (url-filename parsed) "")))
         (frag (url-target parsed))
         (page (romacs-markdown--parse-page-fragment frag))
         (target (romacs-markdown--parse-line-fragment frag)))
    (when (and host (not (string-empty-p host)) (not (string-equal-ignore-case host "localhost")))
      (user-error "Non-local file link: %s" dest))
    (when (string-empty-p raw-path)
      (user-error "Invalid file link: %s" dest))
    (cond
     ((and local-only (file-remote-p raw-path)) nil)
     (page (cons :page (cons raw-path page)))
     (target (cons raw-path target))
     (t (or (romacs-markdown--split-file-line-col raw-path "/")
            (cons raw-path nil))))))

(defun romacs-markdown--open-file (path line col other-window)
  "Open PATH in OTHER-WINDOW when non-nil, jumping to LINE and COL if given."
  (funcall (if other-window #'find-file-other-window #'find-file) path)
  (when (and line (> line 0))
    (goto-char (point-min))
    (forward-line (1- line))
    (when (and col (> col 0))
      (move-to-column (1- col)))))

(defun romacs-markdown-local-file (dest &optional base-dir)
  "Return the local file named by DEST relative to BASE-DIR, without its anchor."
  (let ((dir (or base-dir default-directory)))
    (cond
     ((string-prefix-p "file:" dest t)
      (when-let* ((parts (romacs-markdown--file-url-parts dest t)))
        (if (eq (car parts) :page) (cadr parts) (car parts))))
     ((or (string-empty-p dest) (string-prefix-p "#" dest)
          (file-remote-p dir) (file-remote-p dest)
          (string-match-p "\\`[[:alpha:]][[:alnum:]+.-]*://" dest)) nil)
     (t (or (car (romacs-markdown--split-file-line-col dest dir))
            (unless (string-match-p "\\`[[:alpha:]][[:alnum:]+.-]*:" dest)
              (expand-file-name (car (split-string dest "#")) dir)))))))

(defun romacs-markdown-open-link (dest &optional base-dir other-window)
  "Open Markdown link destination DEST.
Runs `romacs-markdown-follow-link-functions' first.  Opens `file://'
URLs and local paths (resolved against BASE-DIR or `default-directory')
in Romacs, jumping to `#page=N' via `documents-open-link' or `#L<N>' /
`:LINE[:COL]' anchors; dispatches registered URI schemes through
`romacs-markdown-link-handlers' (`id:', `gnosis-cite:', `gnosis-lecture:',
`gnosis-model:'); opens other URI schemes with `browse-url'.  Uses
another window when OTHER-WINDOW is non-nil."
  (when (string-empty-p dest)
    (user-error "No definition for this link"))
  (unless (run-hook-with-args-until-success 'romacs-markdown-follow-link-functions dest)
    (cond
     ((string-prefix-p "file:" dest t)
      (let ((parts (romacs-markdown--file-url-parts dest)))
        (if (eq (car parts) :page)
            (romacs-markdown--open-document (cadr parts) (cddr parts) other-window)
          (romacs-markdown--open-file (car parts) (cadr parts) (cddr parts) other-window))))
     ((string-match-p "\\`[a-zA-Z][a-zA-Z0-9+.-]*://" dest)
      (or (romacs-markdown--open-scheme dest other-window)
          (browse-url dest)))
     ((when-let* ((colon (romacs-markdown--split-file-line-col dest base-dir)))
        (romacs-markdown--open-file (car colon) (cadr colon) (cddr colon) other-window)
        t))
     ((romacs-markdown--open-scheme dest other-window))
     ((string-match-p "\\`[a-zA-Z][a-zA-Z0-9+.-]*:" dest)
      (browse-url dest))
     ((string-prefix-p "#" dest)
      (user-error "A link within the file: %s" dest))
     (t
      (let* ((parts (split-string dest "#"))
             (raw-path (expand-file-name (car parts) (or base-dir default-directory)))
             (page (romacs-markdown--parse-page-fragment (cadr parts))))
        (if page
            (romacs-markdown--open-document raw-path page other-window)
          (let* ((frag-pos (romacs-markdown--parse-line-fragment (cadr parts)))
                 (resolved (if frag-pos (cons raw-path frag-pos)
                             (or (romacs-markdown--split-file-line-col raw-path base-dir)
                                 (cons raw-path nil)))))
            (romacs-markdown--open-file (car resolved) (cadr resolved) (cddr resolved) other-window))))))))

(defun romacs-markdown-follow-link ()
  "Follow the link at point: a URL in a browser, a file in a buffer."
  (interactive)
  (let ((link (or (funcall (or romacs-markdown-link-at-point-function #'romacs-markdown-link-at) (point))
                  (user-error "No link at point"))))
    (romacs-markdown-open-link (nth 3 link) default-directory)))

(put 'romacs-markdown-follow-link 'completion-predicate
     #'romacs-markdown--link-display-managed-p)

;;; Inspecting and editing links

(defun romacs-markdown--inspect-message (dest copy)
  "Format an echo message inspecting or copying link destination DEST."
  (if copy
      (concat (propertize "Copied link: " 'face 'shadow)
              (propertize dest 'face 'romacs-markdown-url))
    (let ((hints (romacs-key-hints '((romacs-markdown-follow-link . "open")
                                     (romacs-markdown-toggle-link-display . "toggle"))
                                   'shadow)))
      (concat (propertize "Link: " 'face 'shadow)
              (propertize dest 'face 'romacs-markdown-url)
              (if (string-empty-p hints) "" (concat "  " hints))))))

(defun romacs-markdown-inspect-link (&optional copy)
  "Display the destination of the Markdown link at point in the echo area.
With prefix argument COPY, also copy the destination to the kill ring."
  (interactive "P")
  (let* ((link (or (funcall (or romacs-markdown-link-at-point-function #'romacs-markdown-link-at) (point))
                   (user-error "No link at point")))
         (dest (nth 3 link)))
    (when (string-empty-p dest)
      (user-error "No definition for this link"))
    (when copy (kill-new dest))
    (message "%s" (romacs-markdown--inspect-message dest copy))
    dest))

(put 'romacs-markdown-inspect-link 'completion-predicate
     #'romacs-markdown--link-display-managed-p)

(defun romacs-markdown--skip-code-span (raw pos len)
  "Advance past a CommonMark code span at POS in RAW (length LEN)."
  (let ((ticks 0) (i pos))
    (while (and (< i len) (= (aref raw i) ?\`))
      (setq ticks (1+ ticks) i (1+ i)))
    (let ((j i) (closed nil))
      (while (and (< j len) (not closed))
        (if (/= (aref raw j) ?\`)
            (setq j (1+ j))
          (let ((run 0))
            (while (and (< (+ j run) len) (= (aref raw (+ j run)) ?\`))
              (setq run (1+ run)))
            (setq j (+ j run))
            (when (= run ticks) (setq closed j)))))
      (or closed i))))

(defun romacs-markdown--escape-label (label)
  "Escape unmatched `]' characters outside code spans in LABEL."
  (let ((i 0) (len (length label)) (depth 0) (out nil))
    (while (< i len)
      (let ((ch (aref label i)))
        (cond
         ((= ch ?\\)
          (push (substring label i (min (+ i 2) len)) out)
          (setq i (+ i 2)))
         ((= ch ?\`)
          (let ((next (romacs-markdown--skip-code-span label i len)))
            (push (substring label i next) out)
            (setq i next)))
         ((= ch ?\[)
          (setq depth (1+ depth) i (1+ i))
          (push "[" out))
         ((= ch ?\])
          (push (if (> depth 0) (progn (setq depth (1- depth)) "]") "\\]") out)
          (setq i (1+ i)))
         (t
          (push (char-to-string ch) out)
          (setq i (1+ i))))))
    (apply #'concat (nreverse out))))

(defun romacs-markdown--encode-dest (dest)
  "Encode DEST for CommonMark inline link syntax so it round-trips verbatim."
  (let* ((escaped (replace-regexp-in-string
                   "\\\\\\([!\"#$%&'()*+,-./:;<=>?@\\[\\\\\\]^_`{|}~]\\)"
                   "\\\\\\\\\\1" dest))
         (escaped (replace-regexp-in-string
                   "&\\(\\(?:[a-zA-Z0-9]+\\|#[0-9]+\\|#[xX][0-9a-fA-F]+\\);\\)"
                   "\\\\&\\1" escaped)))
    (if (string-match-p "[ \t\n()]" escaped)
        (concat "<" escaped ">")
      escaped)))

(defun romacs-markdown--autolink-dest-p (dest)
  "Return non-nil when DEST is valid as a CommonMark `<...>' autolink."
  (or (string-match-p "\\`[a-zA-Z][a-zA-Z0-9+.-]+:[^ \t\n<>]*\\'" dest)
      (string-match-p "\\`[^ \t\n<>@]+@[^ \t\n<>@]+\\'" dest)))

(defun romacs-markdown--valid-inline-link-p (formatted dest &optional expect-label)
  "Return non-nil when FORMATTED parses back as one link targeting DEST."
  (let ((parsed (romacs-markdown-links-in-string formatted)))
    (and (= (length parsed) 1)
         (= (nth 0 (car parsed)) 0)
         (= (nth 1 (car parsed)) (length formatted))
         (equal (nth 3 (car parsed)) dest)
         (or (null expect-label) (equal (nth 2 (car parsed)) expect-label)))))

(defun romacs-markdown--format-inline-link (dest label)
  "Format DEST and LABEL as a validated Markdown link."
  (let* ((safe-dest (romacs-markdown--encode-dest dest))
         (verbatim (if (string-empty-p label)
                       (if (romacs-markdown--autolink-dest-p dest)
                           (format "<%s>" dest)
                         (format "[%s](%s)" dest safe-dest))
                     (format "[%s](%s)" label safe-dest))))
    (if (romacs-markdown--valid-inline-link-p verbatim dest (unless (string-empty-p label) label))
        verbatim
      (let* ((raw-label (if (string-empty-p label) dest label))
             (escaped (format "[%s](%s)" (romacs-markdown--escape-label raw-label) safe-dest)))
        (unless (romacs-markdown--valid-inline-link-p escaped dest)
          (user-error "Cannot format valid Markdown link for %S" dest))
        escaped))))

(defun romacs-markdown-insert-link (&optional arg)
  "Insert a Markdown link, or edit the link at point (like Org `C-c C-l').
When point is on a link in an editable buffer, prompt with its current
destination and description so you can inspect or change them.  In a
read-only buffer, inspect the link at point instead (with prefix ARG,
copy its destination)."
  (interactive "P")
  (if buffer-read-only
      (romacs-markdown-inspect-link arg)
    (let* ((link (romacs-markdown-link-at (point))))
      (when (and link (or (< (nth 0 link) (point-min)) (> (nth 1 link) (point-max))))
        (user-error "Link extends outside narrowed region"))
      (let* ((region (and (not link) (use-region-p) (cons (region-beginning) (region-end))))
             (init-dest (if link (nth 3 link) ""))
             (init-label (cond (link (nth 2 link))
                               (region (buffer-substring-no-properties (car region) (cdr region)))
                               (t "")))
             (dest (read-string "Link: " init-dest))
             (label (read-string "Description: " init-label)))
        (unless (and link (equal dest init-dest) (equal label init-label))
          (when (string-empty-p dest)
            (user-error "Link destination is empty"))
          (let ((replacement (romacs-markdown--format-inline-link dest label)))
            (cond
             (link
              (delete-region (nth 0 link) (nth 1 link))
              (insert replacement))
             (region
              (delete-region (car region) (cdr region))
              (insert replacement))
             (t (insert replacement)))))))))

(put 'romacs-markdown-insert-link 'completion-predicate
     #'romacs-markdown--link-display-managed-p)

(provide 'romacs-markdown-links)
;;; romacs-markdown-links.el ends here
