;;; library-ui-search.el --- The Library screen's search line  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A search as the Library screen shows it, in a box over what it finds, and
;; as it is typed: `library-ui-search-read' completes its fields and values
;; where the cursor is, over that line and drawn as it is.

;;; Code:

(require 'library)
(require 'library-ui-look)
(require 'romacs-key-hint)
(require 'romacs-list-select)
(require 'romacs-truncate)

(defvar romacs-complete-preselect)
(defvar romacs-complete-count-format)
(defvar romacs-complete-position)
(defvar library-ui-search-history nil "The searches typed.")

;;;; What may be typed

(defvar library-ui-search--asked nil
  "What the core said last of an input: ((TEXT . AT) . (BEG END CANDIDATES)).
What completes, draws and marks the same input asks once.")

(defun library-ui-search--ask (text at)
  "What may stand AT in the search TEXT, as `library-query-complete' says:
nothing where one of that stands already."
  (unless (equal (car library-ui-search--asked) (cons text at))
    (setq library-ui-search--asked
          (cons (cons text at)
                (pcase (library-query-complete text at)
                  ((and `(,beg ,end ,values) (guard (assoc-string (substring text beg end) values t)))
                   (list beg end nil))
                  (found found)))))
  (cdr library-ui-search--asked))

(defun library-ui-search--table (string _pred action)
  "A completion table of what may stand at the end of the search STRING.
What it offers starts there: where `library-ui-search--all' has nothing, other
styles ask this for all that may stand in the place of a value."
  (pcase action
    ('metadata '(metadata (category . library-query) (display-sort-function . identity)
                          (affixation-function . library-ui-search--affixes)))
    (`(boundaries . ,after)
     (let ((at (length string)))
       (pcase (library-ui-search--ask (concat string after) at)
         (`(,beg ,end ,(pred consp)) `(boundaries ,beg . ,(- end at)))
         (_ `(boundaries ,at . 0)))))
    ('t (pcase (library-ui-search--ask string (length string))
          (`(,(pred (= (length string))) ,_ ,values) (mapcar #'car values))))
    ('nil string)))

(defun library-ui-search--try (string _table _pred point)
  "Complete STRING at POINT if one value alone may stand there."
  (pcase (library-ui-search--ask string point)
    (`(,beg ,end (,(and `(,value . ,_) (let done (concat (substring string 0 beg) value)))))
     (cons (concat done (substring string end)) (length done)))
    (`(,_ ,_ ,(pred consp)) (cons string point))))

(defun library-ui-search--all (string _table _pred point)
  "What may stand at POINT in STRING, whatever comes after it."
  (pcase (library-ui-search--ask string point)
    (`(,beg ,_ ,(and candidates (pred consp))) (nconc (mapcar #'car candidates) beg))))

(add-to-list 'completion-styles-alist
             '(library-ui-search library-ui-search--try library-ui-search--all
                                 "A Library search, as its core reads it."))
(add-to-list 'completion-category-defaults '(library-query (styles library-ui-search)))

(defconst library-ui-search--examples
  '(("type:" . "book, paper, film") ("tag:" . "a subject") ("year:" . "2015, >2015, 2010..2015")
    ("is:" . "reading, done, new"))
  "What each field takes, as its name is listed; for \"in:\" see
`library-ui-search--sources'.")

(defvar library-ui-search--sources nil "Some sources there are, in words, once asked for in a read.")

(defun library-ui-search--sources ()
  "The sources with the most items, in words."
  (with-memoization library-ui-search--sources
    (let ((names (delq nil (mapcar #'car (library-count-by 'source nil 3)))))
      (if names (romacs-truncate (string-join names ", ") 40) "a source"))))

(defun library-ui-search--example (value)
  "What VALUE takes if it is a field's name, or nothing."
  (if (equal value "in:") (library-ui-search--sources)
    (alist-get value library-ui-search--examples "" nil #'equal)))

(defun library-ui-search--affixes (values)
  "VALUES as they are listed: an icon before, how many items have one after,
or after a field what it takes."
  (let* ((found (mapcar (lambda (value) (cdr (assoc value (nth 3 library-ui-search--asked))))
                        values))
         (counts (mapcar (lambda (candidate)
                           (if (car candidate) (library-ui--count (car candidate)) ""))
                         found))
         (width (seq-max (cons 0 (mapcar #'string-width values))))
         (room (seq-max (cons 0 (mapcar #'length counts)))))
    (cl-mapcar (lambda (value candidate count)
                 (let ((icon (library-ui--icon (cadr candidate)
                                               (if (eq (cadr candidate) 'tag) 'romacs-ui-info
                                                 'romacs-ui-accent))))
                   (list value (if (string-empty-p icon) "   " (concat " " icon " "))
                         (if (string-empty-p count)
                             (concat (make-string (+ 3 (- width (string-width value))) ?\s)
                                     (library-ui--muted (library-ui-search--example value)))
                           (concat (make-string (+ 3 (- width (string-width value))
                                                   (- room (length count)))
                                                ?\s)
                                   (library-ui--muted count))))))
               values found counts)))

;;;; What is shown

(defun library-ui-search--mark ()
  "What the search line begins with, and the input in its place."
  (concat (or (romacs-icon 'search 'romacs-ui-accent) "/") "  "))

(defvar-keymap library-ui-search-line-map
  :doc "Keys of the mouse on the search line, which library-ui.el adds to."
  "<down-mouse-1>" #'ignore)

(defun library-ui-search--typing-p (text span at)
  "Whether what is at SPAN in the search TEXT, unknown, is still typed AT it."
  (and at (<= (car span) at (cdr span))
       (let ((token (substring text (car span) (cdr span))))
         (or (string-match-p ":\\'\\|\\`-?year:[0-9.]*\\'" token)
             (nth 2 (library-ui-search--ask text at))))))

(defun library-ui-search--look (term)
  "The look of TERM's box, of a field and its values, or nil for a word."
  (when-let* ((field (plist-get term :field)))
    (if (plist-get term :not) 'warning
      (pcase field ("type" 'accent) ("tag" 'info) ("is" 'success) (_ 'muted)))))

(defun library-ui-search--parts (text query at)
  "The search TEXT, whose QUERY is parsed, part by part: (PARTS . IGNORED).
Each part is (BEG END LOOK), LOOK its box's or nil for one without.  IGNORED
are the spans nothing is known by, unless still typed AT it."
  (let* ((terms (seq-filter (lambda (term) (plist-get term :beg)) (plist-get query :terms)))
         (parts (mapcar (pcase-lambda ((and term (map :beg :end))) (list beg end (library-ui-search--look term)))
                        terms))
         (ignored nil))
    (pcase-dolist ((and span `(,beg . ,end)) (plist-get query :unknown))
      (let ((typing (library-ui-search--typing-p text span at)))
        (unless typing (push span ignored))
        ;; One of a term's values is drawn with the term.
        (unless (seq-some (lambda (term) (<= (plist-get term :beg) beg end (plist-get term :end))) terms)
          (push (list beg end (and typing 'muted)) parts))))
    (cons (sort parts :key #'car) (nreverse ignored))))

(defun library-ui-search--box (text look &optional side)
  "TEXT in LOOK's box, a blank at each side of it, which SIDE pixels are round."
  (romacs-ui-tag text :look look :bleed (cons (or side 0) (if side 0 -3))))

(defun library-ui-search--part (text part ignored)
  "PART of the search TEXT as it shows, with what is in the spans IGNORED said."
  (pcase-let* ((`(,beg ,end ,look) part)
               (words (substring text beg end))
               (drawn (if look (library-ui-search--box words look) words))
               (start (if look (1- beg) beg)))
    (pcase-dolist (`(,from . ,to) ignored drawn)
      (when (<= beg from to end)
        (add-face-text-property (- from start) (- to start) 'library-ui-ignored nil drawn)))))

(defun library-ui-search--drawn (text query at)
  "TEXT, whose QUERY is parsed, part by part: (DRAWN . IGNORED).
IGNORED is what nothing is known by, unless it is still typed AT it."
  (pcase-let ((`(,parts . ,ignored) (library-ui-search--parts text query at)))
    (cons (mapconcat (lambda (part) (library-ui-search--part text part ignored)) parts " ")
          (mapcar (pcase-lambda (`(,beg . ,end)) (substring-no-properties text beg end)) ignored))))

(defconst library-ui-search--side 16
  "The pixels between the search line's text and the sides of its box.")

(defun library-ui-search-line (width drawn &optional ignored count)
  "The search line, WIDTH columns wide: DRAWN, and at its right the words
IGNORED and COUNT, a text."
  (let* ((notes (delq nil
                      (list (and ignored (concat (string-join ignored ", ") " ignored")) count)))
         (right (if (and notes (>= width 44)) (library-ui--muted (string-join notes " · ")) ""))
         ;; Two columns at each side of the box, and its own room.
         (inner (- width 4 (ceiling (* 2 library-ui-search--side) (* (library-ui-scale) (frame-char-width)))))
         (room (- inner (if (string-empty-p right) 0 (+ 3 (string-width right)))))
         (left (romacs-truncate (concat (library-ui-search--mark) drawn) (max 10 room)))
         ;; Plain spaces, as in the rows (`library-ui-results--joined').
         (gap (make-string (max 1 (- inner (string-width right) (string-width left))) ?\s)))
    (propertize
     (romacs-ui-block
      (romacs-ui-block (library-ui--stop
                        (concat "  " left (if (string-empty-p right) "" (concat gap right)) "\n")
                        '(search) "Search the Library")
                       :id 'library-search :face 'romacs-ui-surface :edge t :radius 14
                       :left (library-ui-margin) :inset-right (library-ui-margin) :pad (cons library-ui-search--side 12))
      :id 'library-search-margin :pad '(0 16 0 16))
     'keymap library-ui-search-line-map)))

(defun library-ui-search-head (text query width &optional at count)
  "The search TEXT, whose QUERY is parsed, over what it finds, COUNT of them.
AT is where the cursor is in it while it is typed."
  (pcase-let ((`(,drawn . ,ignored) (library-ui-search--drawn text query at)))
    (library-ui-search-line width (if (string-empty-p text) (library-ui--muted "All") drawn)
                            ignored count)))

;; For a header line, which reads a % as the start of a construct, and which
;; is made for each redisplay.
(defun library-ui-search-brief (text count room)
  "The search TEXT and COUNT, a text, in ROOM columns; nil where they have none."
  (let* ((text (if (string-empty-p text) "All" text)) (width (string-width text))
         (count (if count (concat " · " count) ""))
         (left (- room (string-width count))))
    (when (>= left (min 8 width))
      (library-ui--muted
       (string-replace "%" "%%" (concat (if (> width left) (romacs-truncate text left) text)
                                        count))))))

;;;; Typing it

(defvar-local library-ui-search-reading nil
  "Where this screen's search is typed: (WINDOW . MINIBUFFER), WINDOW being
the one whose search line that is over; or nil.")

(defun library-ui-search--read-at (screen reading)
  "Have SCREEN, a buffer, show that its search is typed at READING, or no more."
  (when (buffer-live-p screen)
    (with-current-buffer screen
      (setq library-ui-search-reading reading)
      (romacs-list-highlight)
      (force-mode-line-update))))

(defun library-ui-search-keys ()
  "The keys of the search typed over the selected window, for its header line;
nil without one."
  (pcase library-ui-search-reading
    (`(,(pred (eq (selected-window))) . ,(and minibuffer (pred buffer-live-p)))
     (with-current-buffer minibuffer
       (romacs-key-hints-after " " '((romacs-complete-insert . "complete") (exit-minibuffer . "keep")
                                     (abort-minibuffers . "cancel") (minibuffer-keyboard-quit . "cancel"))
                               'library-ui-muted)))))

(defun library-ui-search-place (window)
  "Where the search line of the screen in WINDOW is, or nil if out of sight."
  (when (window-live-p window)
    (with-current-buffer (window-buffer window)
      (and (equal (get-text-property (point-min) 'library-ui-stop) '(search))
           (romacs-ui-box-place (point-min) window)))))

(defvar-local library-ui-search--overlays nil "What the input is drawn with.")

(defun library-ui-search--overlay (beg end &rest properties)
  "Show the input from BEG to END with PROPERTIES."
  (let ((overlay (make-overlay beg end)))
    (cl-loop for (key value) on properties by #'cddr do (overlay-put overlay key value))
    (push overlay library-ui-search--overlays)))

(defun library-ui-search--draw-part (start text part)
  "Draw the PART of the search TEXT that has a box, TEXT being at START.
The box is on the part alone, and reaches over the blanks beside it: over
the space before, where the first is, and the second.  With the cursor on
these it stays beside the text it is at."
  (pcase-let ((`(,beg ,end ,look) part) (blank (propertize " " 'cursor t)))
    (when look
      (let ((beg (+ start beg)) (end (+ start end))
            (box (library-ui-search--box (substring text beg end) look (frame-char-width))))
        (library-ui-search--overlay (1- beg) beg 'before-string blank)
        (apply #'library-ui-search--overlay beg end 'after-string blank (text-properties-at 1 box))))))

(defun library-ui-search--draw (hint)
  "Draw what is typed as the search line has it; HINT, called, says what
stands there while that is nothing."
  (mapc #'delete-overlay library-ui-search--overlays)
  (setq library-ui-search--overlays nil)
  (let ((text (minibuffer-contents-no-properties)) (start (minibuffer-prompt-end)))
    (if (string-empty-p text)
        (let ((hint (library-ui--muted (or (funcall hint) ""))))
          (put-text-property 0 (min 1 (length hint)) 'cursor t hint)
          (library-ui-search--overlay start start 'after-string hint))
      (pcase-let ((`(,parts . ,ignored)
                   (library-ui-search--parts text (library-query text) (- (point) start))))
        (dolist (part parts) (library-ui-search--draw-part start text part))
        (pcase-dolist (`(,beg . ,end) ignored)
          (library-ui-search--overlay (+ start beg) (+ start end) 'face 'library-ui-ignored 'priority 1))))))

(defun library-ui-search--follow (show hint)
  "Draw what is typed, and HINT as `library-ui-search--draw' does, now and as
it changes.  Then call SHOW with it and where its cursor is, once it is
painted.  Returns a function that ends this."
  (let ((shown nil) (timer nil))
    (library-ui-search--draw hint)
    (add-hook 'post-command-hook
              (lambda ()
                (let ((input (list (minibuffer-contents-no-properties)
                                   (- (point) (minibuffer-prompt-end)))))
                  (unless (equal input shown)
                    (when timer (cancel-timer timer))
                    (library-ui-search--draw hint)
                    (setq shown input
                          ;; One of no time at all runs before the paint.
                          timer (run-with-idle-timer 0.001 nil #'library-ui-search--tell
                                                     show input)))))
              nil t)
    (lambda () (when timer (cancel-timer timer)))))

(defun library-ui-search--tell (show input)
  "Call SHOW with INPUT; an error is told of and ends nothing."
  (with-demoted-errors "Library: %S" (apply show input)))

(defun library-ui-search-read (text show hint)
  "Read a search over the search line of the selected window, TEXT at first,
calling SHOW with it and where the cursor is in it, each time that changes.
HINT returns what the line says while there is none."
  (setq library-ui-search--asked nil library-ui-search--sources nil)
  (let ((end #'ignore) (window (selected-window)) (screen (current-buffer)) (romacs-complete-count-format nil))
    (unwind-protect
        (minibuffer-with-setup-hook
            (lambda ()
              (setq-local romacs-complete-preselect 'prompt
                          romacs-complete-position (lambda () (library-ui-search-place window)))
              ;; The magnifier as the field has it, not as a prompt's words.
              (overlay-put (make-overlay (point-min) (minibuffer-prompt-end))
                           'face '(:inherit romacs-ui-accent :weight normal))
              (library-ui-search--read-at screen (cons window (current-buffer)))
              (setq end (library-ui-search--follow show hint)))
          (completing-read (library-ui-search--mark) #'library-ui-search--table nil nil text
                           'library-ui-search-history))
      (funcall end)
      (library-ui-search--read-at screen nil))))

(provide 'library-ui-search)
;;; library-ui-search.el ends here
