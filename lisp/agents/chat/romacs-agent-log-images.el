;;; romacs-agent-log-images.el --- An agent chat's image links  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A file goes to an agent as a Markdown link in the message's text,
;; [image](PATH): the agent reads it where it is, and nothing is copied.
;; The chat (romacs-agent-log.el) shows a sent message's image link as its
;; file's name, and its image under the text.  The composer shows a link as
;; its chip's number, by an overlay (its text stays the user's alone, and
;; is sent as typed).
;;
;; An image is drawn as rows of slices, a line tall each, so the chat
;; scrolls a line at a time past it; images go side by side while they
;; fit.  Its size comes from its header
;; (`romacs-image-header-size'); it is decoded when a row of it is
;; drawn, off the evaluator.

;;; Code:

(require 'cl-lib)
(require 'romacs-attach)
(require 'romacs-ui-card)
(require 'romacs-agent-glyphs)
(require 'romacs-agent-log-core)
(require 'romacs-agent-log-fit)
(require 'romacs-agent-log-quote)

(declare-function romacs-markdown--fontify "crates/romacs-vm/src/prims/markdown.rs"
                  (beg end faces &optional from hide-links))

(require 'romacs-media-preview)

(defcustom romacs-agent-log-image-lines 8
  "How many lines tall a sent message's image is shown at most in an
agent chat; never enlarged, and narrower in a narrower window."
  :type 'natnum
  :group 'romacs-agent)

(defface romacs-agent-log-image-link '((t :inherit romacs-attach-chip))
  "An image link in an agent chat, shown as its file's name: an
attachment's chip.")

(defconst romacs-agent-log-images-label-regexp "\\[\\(\\(?:\\\\.\\|[^][\\\n]\\)*\\)\\]"
  "A Markdown link's label, its text in group 1: a bracket or backslash
in it escaped by a backslash, so `a[0 [image](x.png)' links `image' only.")

(defconst romacs-agent-log-images-regexp
  (let ((type "\\.[a-zA-Z0-9]+"))
    (concat "\\[\\(?:\\\\.\\|[^][\\\n]\\)*\\](\\(?:<\\([^<>\n]+" type "\\)>\\|\\([^ \t\n()<>]+" type "\\)\\))"))
  "A candidate Markdown file link: its target in group 1, written in
angle brackets, or else in group 2.  Its label is as
`romacs-agent-log-images-label-regexp' reads it.")

(defconst romacs-agent-log-images--gap 12
  "Pixels between two images side by side.")

(defconst romacs-agent-log-images--margin 6
  "Pixels above and below a row of images, apart from the text.")

(defun romacs-agent-log-images-link (file)
  "FILE as a message links it: [image](FILE) for an image, else
[file](FILE); in angle brackets when its name has a space or parenthesis."
  (let ((file (expand-file-name file)))
    (format "[%s](%s)"
            (if (string-match-p "\\.\\(?:png\\|jpe?g\\|webp\\|gif\\)\\'" (downcase file)) "image" "file")
            (if (string-match-p "[ \t()<>]" file) (concat "<" file ">") file))))

(defun romacs-agent-log-images--code (text)
  "Where TEXT holds code, as Romacs's Markdown parses it (CommonMark):
\(BEG . END) offsets of each code span's and code block's text, in order."
  (with-temp-buffer
    (insert text)
    (with-silent-modifications
      (romacs-markdown--fontify (point-min) (point-max)
                                '((code . romacs-agent-log-images--code) (code-block . romacs-agent-log-images--code))))
    (let ((ranges nil) (at (point-min)))
      (while (< at (point-max))
        (let ((next (next-single-property-change at 'face nil (point-max))))
          (when (memq 'romacs-agent-log-images--code (ensure-list (get-text-property at 'face)))
            (push (cons (1- at) (1- next)) ranges))
          (setq at next)))
      (nreverse ranges))))

(defun romacs-agent-log-images--escaped-p (text at)
  "Whether the character at AT in TEXT is escaped: an odd run of
backslashes before it."
  (let ((n 0))
    (while (and (> (- at n) 0) (eq (aref text (- at n 1)) ?\\)) (setq n (1+ n)))
    (cl-oddp n)))

(defun romacs-agent-log-images-links (string &optional start end)
  "The local media links in STRING, or in the current buffer from START to END
when STRING is nil: (BEG END FILE) each, in order, FILE expanded.  A
link in code (`romacs-agent-log-images--code') or after an escaping
backslash is text, not a link."
  (let* ((case-fold-search nil) (links nil)
         (text (or string (buffer-substring-no-properties start end)))
         (offset (if string 0 start))
         ;; Parsed only when a link may be there: most text has none.
         (code (and (string-search "](" text) (romacs-agent-log-images--code text)))
         (at 0))
    (while (string-match romacs-agent-log-images-regexp text at)
      (let ((beg (match-beginning 0)) (end (match-end 0)))
        ;; An escaped bracket opens no link; a link with any of it in
        ;; code is none.
        (setq at end)
        ;; Both in order: code that ends before this link is before the rest too.
        (while (and code (<= (cdar code) beg)) (pop code))
        (let ((file (or (match-string 1 text) (match-string 2 text))))
          (when (and (not (romacs-agent-log-images--escaped-p text beg))
                     (not (and code (< (caar code) end)))
                     (not (string-match-p "\\`[[:alpha:]][[:alnum:]+.-]*:" file))
                     (or (member (downcase (or (file-name-extension file) "")) '("png" "jpg" "jpeg" "webp" "gif"))
                         (romacs-media-preview-file-p file))
                     (not (file-remote-p (expand-file-name file))))
            (push (list (+ offset beg) (+ offset end) (expand-file-name file)) links)))))
    (nreverse links)))

(defun romacs-agent-log-images--width (columns)
  "The pixels images are laid out in, inside a message's box in a chat of
COLUMNS: a column stays free, as a row as wide as its window wraps."
  (max 1 (- (* (1- columns) (frame-char-width)) (* 2 romacs-agent-log-message-pad))))

(defun romacs-agent-log-images--measured (file)
  "FILE and the size of its image, (FILE . (W . H)), as its header gives it;
nil when it gives none or images cannot be shown."
  (when-let* (((display-images-p))
              ((not (romacs-media-preview-file-p file)))
              (pixels (romacs-image-header-size file)))
    (cons file pixels)))

(defun romacs-agent-log-images--image (measured width lines)
  "The image MEASURED, (FILE . (W . H)), within WIDTH pixels by LINES lines,
never enlarged, in whole lines: (W ROWS FILE), W its width in pixels and
ROWS its height in lines."
  (pcase-let ((`(,file . ,pixels) measured))
    (let* ((line (default-line-height))
           ;; Whole lines, rounded down: a last row shorter than a line
           ;; would stand apart from the rest.
           (rows (max 1 (min lines (/ (cdr pixels) line) (/ (* (cdr pixels) width) (* (car pixels) line))))))
      (list (max 1 (min width (/ (* (car pixels) rows line) (cdr pixels)))) rows file))))

(defun romacs-agent-log-images--slices (image margin)
  "IMAGE's rows, (W ROWS FILE), as slices a line tall each, MARGIN pixels
above its first and below its last."
  (pcase-let* ((`(,w ,rows ,file) image)
               (line (default-line-height))
               (spec (create-image file nil nil :width w :height (* rows line) :ascent 'center
                                   :margin (cons 0 margin))))
    (mapcar (lambda (row) (propertize " " 'romacs-markdown-link-target (cons (file-name-nondirectory file) file)
                                    'display `((slice 0 ,(* row line) ,w ,line) ,spec)))
            (number-sequence 0 (1- rows)))))

(defun romacs-agent-log-images--label (name &optional face)
  "What an image link shows in place of its text: NAME after the image
glyph, one word, so that a line never breaks between them, in FACE.
The chat and its composer show the no-break space plain."
  (propertize (concat (romacs-agent-glyph 'image) "\u00a0" name) 'face (or face 'romacs-agent-log-image-link)))

(defun romacs-agent-log-images--pack (images width)
  "IMAGES, (W ROWS FILE) each, in groups side by side within WIDTH, nil
for each its own group."
  (let ((groups nil) (group nil) (used 0))
    (dolist (image images)
      (let ((more (+ (car image) (if group romacs-agent-log-images--gap 0))))
        (when (and group (> (+ used more) (or width 0)))
          (push (nreverse group) groups)
          (setq group nil used 0 more (car image)))
        (push image group)
        (setq used (+ used more))))
    (when group (push (nreverse group) groups))
    (nreverse groups)))

(defun romacs-agent-log-images--stack (images width)
  "IMAGES, (W ROWS FILE) each, as lines: side by side while they fit in
WIDTH (nil: one under another), a blank line between groups; the last
line's newline left to what follows.  A group's images are set off from
the text by a margin only when they are of one height: a margin makes
its row taller, which would cut through a taller image beside it."
  (let ((gap (propertize " " 'display `(space :width (,romacs-agent-log-images--gap)))))
    (mapconcat
     (lambda (group)
       (let* ((rows (mapcar #'cadr group))
              (margin (if (cl-every (lambda (n) (= n (car rows))) rows) romacs-agent-log-images--margin 0))
              (slices (mapcar (lambda (image) (cons (car image) (romacs-agent-log-images--slices image margin))) group)))
         (mapconcat
          (lambda (row)
            (mapconcat (lambda (image)
                         (or (nth row (cdr image))
                             (propertize " " 'display `(space :width (,(car image))))))
                       slices gap))
          (number-sequence 0 (1- (apply #'max rows)))
          "\n")))
     (romacs-agent-log-images--pack images width)
     "\n\n")))

(defun romacs-agent-log-images--rows (measured columns)
  "The rows of the images MEASURED, (FILE . (W . H)) each, in a chat of
COLUMNS: one piece that fits itself to another width, reading no file."
  (let ((width (romacs-agent-log-images--width columns)))
    (propertize (romacs-agent-log-images--stack
                 (mapcar (lambda (one) (romacs-agent-log-images--image one width romacs-agent-log-image-lines)) measured)
                 width)
                'romacs-agent-log-images (cons measured columns) 'romacs-agent-log-fit #'romacs-agent-log-images--fit)))

(defun romacs-agent-log-images--fit (at columns)
  "Lay the images around AT out again if COLUMNS ask for it; return their end."
  (let* ((laid (get-text-property at 'romacs-agent-log-images))
         (end (next-single-property-change at 'romacs-agent-log-images nil romacs-agent-log--end))
         (beg (previous-single-property-change end 'romacs-agent-log-images nil (point-min))))
    (if (= (cdr laid) columns) end
      (let ((rows (romacs-agent-log-images--rows (car laid) columns)))
        ;; What the transcript marks there: its box, its turn.
        (cl-loop for (key value) on (text-properties-at beg) by #'cddr
                 unless (memq key '(display romacs-agent-log-images romacs-agent-log-fit romacs-markdown-link-target))
                 do (put-text-property 0 (length rows) key value rows))
        (romacs-agent-log-quote--replace beg end rows)
        (+ beg (length rows))))))

;;; A sent message

(defun romacs-agent-log-images-message (text)
  "TEXT, a sent message, as the transcript shows it: (TEXT . ROWS), its
image links shown as their files' names, and ROWS their images' rows to
draw under it, nil when it links none that can be shown.  The text is
the message's still, for a copy or a search."
  (let ((links (romacs-agent-log-images-links text)) (text (copy-sequence text)) (measured nil))
    (pcase-dolist (`(,beg ,end ,file) links)
      (add-text-properties beg end
                           (list 'romacs-markdown-link-target (cons (file-name-nondirectory file) file)
                                 'help-echo file) text)
      (when-let* ((image (romacs-agent-log-images--measured file))) (push image measured))
      (when (or (assoc file measured) (romacs-media-preview-file-p file))
        (put-text-property beg end 'display (romacs-agent-log-images--label (file-name-nondirectory file)) text)))
    ;; The width is read only for a message that links an image.
    (cons text (and measured (romacs-agent-log-images--rows (nreverse measured) (romacs-agent-log-fit-width))))))

;;; The composer

(defvar-local romacs-agent-log-images--composer nil
  "Overlays for the composer's image links, in order.")

(defun romacs-agent-log-images--mark-box (lit)
  "The box a composer's mark stands on, a selection's when LIT."
  (romacs-ui-box :face (if lit 'romacs-input-mark-lit 'romacs-input-mark) :radius 6 :extent 'inline :bleed '(0 . -1)))

(defun romacs-agent-log-images-light (lit-p)
  "Light the composer's marks whose link LIT-P, called with where one
starts, holds for."
  (dolist (overlay romacs-agent-log-images--composer)
    (let* ((lit (and (overlay-start overlay) (funcall lit-p (overlay-start overlay))))
           (box (romacs-agent-log-images--mark-box lit)))
      (unless (equal box (overlay-get overlay 'romacs-block))
        (overlay-put overlay 'romacs-block box)
        (overlay-put overlay 'display
                     (romacs-agent-log-images--mark-text (overlay-get overlay 'romacs-agent-log-number) lit))))))

(defun romacs-agent-log-images--mark-text (number &optional lit)
  "What the composer shows for its image link NUMBER, a column on each side
of it in its box: the cursor stands in the first.  LIT is that box's."
  (concat "\u00a0" (romacs-agent-log-images--label (number-to-string number)
                                         (if lit 'romacs-input-mark-ink 'romacs-input-key)) "\u00a0"))

(defun romacs-agent-log-images--mark-overlay (mark)
  "An overlay showing MARK's link, (BEG END FILE NUMBER), as its number."
  (pcase-let* ((`(,beg ,end ,file ,number) mark)
               (overlay (make-overlay beg end nil t nil)))
    (overlay-put overlay 'evaporate t)
    (overlay-put overlay 'romacs-agent-log-image file)
    (overlay-put overlay 'romacs-agent-log-number number)
    (overlay-put overlay 'display (romacs-agent-log-images--mark-text number))
    (overlay-put overlay 'romacs-block (romacs-agent-log-images--mark-box nil))
    (overlay-put overlay 'help-echo file)
    overlay))

(defun romacs-agent-log-images--overlay-mark (overlay)
  "The mark OVERLAY stands for, as `romacs-agent-log-images--mark-overlay' took it."
  (list (overlay-start overlay) (overlay-end overlay)
        (overlay-get overlay 'romacs-agent-log-image) (overlay-get overlay 'romacs-agent-log-number)))

(defun romacs-agent-log-images-composer (marks)
  "Show the composer's image links as MARKS, (BEG END FILE NUMBER) each:
its number, the tray's chip of FILE having the same.  Overlays that say
so already stay."
  (unless (equal marks (mapcar #'romacs-agent-log-images--overlay-mark romacs-agent-log-images--composer))
    (mapc #'delete-overlay romacs-agent-log-images--composer)
    (setq romacs-agent-log-images--composer (mapcar #'romacs-agent-log-images--mark-overlay marks))))

(provide 'romacs-agent-log-images)
;;; romacs-agent-log-images.el ends here
