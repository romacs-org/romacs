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
`library-ui-search--all' alone says what: it knows where the cursor is."
  (pcase action
    ('metadata '(metadata (category . library-query) (display-sort-function . identity)
                          (affixation-function . library-ui-search--affixes)))
    (`(boundaries . ,after)
     (let ((at (length string)))
       (pcase (library-ui-search--ask (concat string after) at)
         (`(,beg ,end ,(pred consp)) `(boundaries ,beg . ,(- end at)))
         (_ `(boundaries ,at . 0)))))
    ('nil string)))

(defun library-ui-search--try (string _table _pred point)
  "Complete STRING at POINT if one value alone may stand there.
Else it stays, which is an answer too: no other style is asked."
  (pcase (library-ui-search--ask string point)
    (`(,beg ,end (,(and `(,value . ,_) (let done (concat (substring string 0 beg) value)))))
     (cons (concat done (substring string end)) (length done)))
    (_ (cons string point))))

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
or after a field, in the accent, what it takes."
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
                   (list (if (string-suffix-p ":" value) (library-ui-search-field value) value)
                         (if (string-empty-p icon) "   " (concat " " icon " "))
                         (if (string-empty-p count)
                             (concat (make-string (+ 3 (- width (string-width value))) ?\s)
                                     (library-ui--muted (library-ui-search--example value)))
                           (concat (make-string (+ 3 (- width (string-width value))
                                                   (- room (length count)))
                                                ?\s)
                                   (library-ui--muted count))))))
               values found counts)))

;;;; What is shown

(defun library-ui-search-field (text)
  "TEXT, an example of what may be typed: a field's name in the accent, and
what is after it muted."
  (let ((name (if (string-match "\\`[a-z]+:" text) (match-end 0) 0)))
    (concat (propertize (substring text 0 name) 'face 'romacs-ui-accent)
            (library-ui--muted (substring text name)))))

(defun library-ui-search--mark ()
  "What the search line begins with, and the input in its place."
  (concat (or (romacs-icon 'search 'romacs-ui-accent) "/") "  "))

(defun library-ui-search--prompt ()
  "The mark as a prompt: a minibuffer shows what `display' says in the strings
after its text only where its own text has some."
  (let ((mark (library-ui-search--mark)))
    (put-text-property (1- (length mark)) (length mark) 'display '(space :width 1) mark)
    mark))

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

(defun library-ui-search--typed-look (token)
  "The look of TOKEN's box, which finds nothing yet: its field's."
  (if (string-match "\\`\\(-\\)?\\([a-z]+\\):" token)
      (library-ui-search--look (list :field (match-string 2 token) :not (match-string 1 token)))
    'muted))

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
          (push (list beg end (and typing (library-ui-search--typed-look (substring text beg end)))) parts))))
    (cons (sort parts :key #'car) (nreverse ignored))))

(defconst library-ui-search--box-room 3
  "The pixels between a blank at the side of a part's text and its box's edge,
where the cursor stands clear of that.")

(defun library-ui-search--box (text look &optional side)
  "TEXT in LOOK's box, a blank at each side of it, which SIDE pixels are round."
  (romacs-ui-tag text :look look :bleed (cons (+ library-ui-search--box-room (or side 0)) (if side 0 -3))))

(defun library-ui-search--part (text part ignored)
  "PART of the search TEXT as it shows, with what is in the spans IGNORED said."
  (pcase-let* ((`(,beg ,end ,look) part)
               (words (substring text beg end))
               (drawn (if look (library-ui-search--box words look) words))
               (start (if look (1- beg) beg)))
    (pcase-dolist (`(,from . ,to) ignored drawn)
      (when (<= beg from to end)
        (add-face-text-property (- from start) (- to start) 'library-ui-ignored nil drawn)))))

(defun library-ui-search--words (text spans)
  "What is at SPANS in TEXT."
  (mapcar (pcase-lambda (`(,beg . ,end)) (substring-no-properties text beg end)) spans))

(defun library-ui-search--drawn (text query at)
  "TEXT, whose QUERY is parsed, part by part: (DRAWN . IGNORED).
IGNORED is what nothing is known by, unless it is still typed AT it."
  (pcase-let ((`(,parts . ,ignored) (library-ui-search--parts text query at)))
    (cons (mapconcat (lambda (part) (library-ui-search--part text part ignored)) parts " ")
          (library-ui-search--words text ignored))))

(defconst library-ui-search--side 16
  "The pixels between the search line's text and the sides of its box.")

(defun library-ui-search--inner (width)
  "The columns the search line has for text, WIDTH columns wide: without two
at each side of its box, and the box's own room."
  (- width 4 (ceiling (* 2 library-ui-search--side) (* (library-ui-scale) (frame-char-width)))))

(defun library-ui-search--notes (ignored count width)
  "What stands at the right of the search line, WIDTH columns wide: the words
IGNORED and COUNT, a text."
  (let ((notes (delq nil (list (and ignored (concat (string-join ignored ", ") " ignored")) count))))
    (if (and notes (>= width 44)) (library-ui--muted (string-join notes " · ")) "")))

(defun library-ui-search--at-right (note &optional margin)
  "NOTE, a text, as it ends a line a column and MARGIN pixels from the right."
  (let ((columns (1+ (string-width note)))
        (unit (if (= (library-ui-zoom) 0) 1 (list (default-font-width)))))
    (concat (propertize " " 'display `(space :align-to (- right (,columns . ,unit) (,(or margin 0))))) note)))

(defun library-ui-search-line (width drawn &optional ignored count uneven)
  "The search line, WIDTH columns wide: DRAWN, and at its right the words
IGNORED and COUNT, a text.  UNEVEN says that wider windows show it as well
\(`library-ui-uneven-p')."
  (let* ((right (library-ui-search--notes ignored count width))
         (inner (library-ui-search--inner width))
         (room (- inner (if (string-empty-p right) 0 (+ 3 (string-width right)))))
         (left (romacs-truncate (concat (library-ui-search--mark) drawn) (max 10 room)))
         ;; Plain spaces where they do, as in the rows (`library-ui-results--joined'):
         ;; a display property makes each paint of the page several times slower.
         (end (cond ((string-empty-p right) "")
                    (uneven (library-ui-search--at-right right (round (* (library-ui-margin) (frame-char-width)))))
                    (t (concat (make-string (max 1 (- inner (string-width right) (string-width left))) ?\s) right)))))
    (propertize
     (romacs-ui-block
      (romacs-ui-block (library-ui--stop
                        (concat "  " left end "\n")
                        '(search) "Search the Library")
                       :id 'library-search :face 'romacs-ui-surface :edge t :radius 14
                       :left (library-ui-margin) :inset-right (library-ui-margin) :pad (cons library-ui-search--side 12))
      :id 'library-search-margin :pad '(0 16 0 16))
     'keymap library-ui-search-line-map)))

(defun library-ui-search-head (text query width &optional at count uneven)
  "The search TEXT, whose QUERY is parsed, over what it finds, COUNT of them.
AT is where the cursor is in it while it is typed.  WIDTH and UNEVEN are
`library-ui-search-line''s."
  (pcase-let ((`(,drawn . ,ignored) (library-ui-search--drawn text query at)))
    (library-ui-search-line width (if (string-empty-p text) (library-ui--muted "All") drawn)
                            ignored count uneven)))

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
      (setq library-ui-search-reading reading
            ;; What only a search that has ended says (`library-ui--none').
            buffer-invisibility-spec (if reading '(t library-ui-search) '(t)))
      (romacs-list-highlight)
      (force-mode-line-update))))

(defun library-ui-search--typed-keys ()
  "The commands of this minibuffer to know where the cursor is, each with what
it does."
  (let ((offered (length (nth 2 (library-ui-search--ask (minibuffer-contents-no-properties)
                                                        (- (point) (minibuffer-prompt-end)))))))
    `(,@(and (> offered 0) '((romacs-complete-insert . "complete")))
      (exit-minibuffer . "keep") (abort-minibuffers . "cancel") (minibuffer-keyboard-quit . "cancel")
      ,@(and (> offered 1) '((next-line . "next") (previous-line . "previous"))))))

(defun library-ui-search-keys ()
  "The keys of the search typed over the selected window, for its header line;
nil without one, and while another prompt is over that."
  (pcase library-ui-search-reading
    ((and `(,(pred (eq (selected-window))) . ,minibuffer)
          (guard (when-let* ((active (active-minibuffer-window))) (eq minibuffer (window-buffer active)))))
     (with-current-buffer minibuffer
       (romacs-key-hints-after " " (library-ui-search--typed-keys) 'library-ui-muted)))))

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

(defvar-local library-ui-search--count nil
  "How many this screen's search finds, and so the input that is typed over it:
\(COUNT WIDTH TEXT END), COUNT a text or nil, WIDTH the columns of the search
line, TEXT what was searched and END the column of the input it all ends at, or
nil for the last in each window.")

(defvar-local library-ui-search--drawn-as nil
  "The columns the input takes as it is drawn, and its words that are ignored:
\(COLUMNS . IGNORED).")

(defvar-local library-ui-search--note nil "The overlay with what is at the input's right.")

(defun library-ui-search--clear-note ()
  "Say nothing at the input's right."
  (when library-ui-search--note (delete-overlay library-ui-search--note))
  (setq library-ui-search--note nil))

(defun library-ui-search--told-p ()
  "Whether a message is after the input, which with the note would not fit."
  (seq-some (lambda (overlay)
              (and (overlay-get overlay 'after-string)
                   (not (memq overlay (cons library-ui-search--note library-ui-search--overlays)))))
            (overlays-in (point-max) (point-max))))

(defun library-ui-search--note-margin (end)
  "The pixels after the column END in the minibuffer's window but for a column,
if there are any."
  (if (not end) 0
    (max 0 (- (window-body-width (minibuffer-window) t) (* (1+ end) (frame-char-width))))))

(defun library-ui-search--draw-note ()
  "Say at the input's right what the search line says there, while the input
is not near that and has nothing else after it, as a message.  How many are
found is only said of what was searched for."
  (library-ui-search--clear-note)
  (pcase-let ((`(,count ,width ,text ,end) library-ui-search--count) (`(,columns . ,ignored) library-ui-search--drawn-as))
    (when (and width (not (library-ui-search--told-p)))
      (let ((note (library-ui-search--notes
                   ignored (and (equal (string-trim text) (string-trim (minibuffer-contents-no-properties))) count)
                   width)))
        (when (and (not (string-empty-p note))
                   (> (- (window-body-width (minibuffer-window)) columns (string-width note)) 3))
          (setq library-ui-search--note (make-overlay (point-max) (point-max)))
          ;; After the blank of a box that ends there.
          (overlay-put library-ui-search--note 'priority -1)
          (overlay-put library-ui-search--note 'after-string
                       ;; The cursor stays at the input's end.
                       (concat (propertize " " 'cursor t) (library-ui-search--at-right
                                                           note (library-ui-search--note-margin end)))))))))

(defvar-local library-ui-search--again nil "The timer that draws the note again.")

(defun library-ui-search--draw-note-later ()
  "Draw the note once a message after the input is gone, which nothing tells of."
  (when library-ui-search--again (cancel-timer library-ui-search--again))
  (setq library-ui-search--again
        (when (library-ui-search--told-p)
          (run-with-timer (+ 0.1 (or minibuffer-message-timeout 0)) nil #'library-ui-search--draw-note-in
                          (current-buffer)))))

(defun library-ui-search--draw-note-in (minibuffer)
  "Draw the note in MINIBUFFER, a buffer, if that still is."
  (when (buffer-live-p minibuffer)
    (with-current-buffer minibuffer (library-ui-search--draw-note))))

(defun library-ui-search--refit-note ()
  "Have the note out of the way as this minibuffer gets another width, for
which it may be too long.  Returns a function that ends this."
  (let* ((minibuffer (current-buffer))
         (clear (lambda (_frame)
                  (when (buffer-live-p minibuffer)
                    (with-current-buffer minibuffer (library-ui-search--clear-note)))))
         (draw (lambda (_frame) (library-ui-search--draw-note-in minibuffer))))
    (add-hook 'window-size-change-functions clear -90)
    (add-hook 'window-size-change-functions draw 90)
    (lambda ()
      (remove-hook 'window-size-change-functions clear)
      (remove-hook 'window-size-change-functions draw))))

(defun library-ui-search-counted (count width text)
  "Say COUNT, a text or nil, how many TEXT finds, at the right of the search
typed over this screen, now or once one is, as the search line does, WIDTH
columns wide."
  (let ((counted (list count width text
                       ;; Where plain spaces have it at rest.
                       (unless (library-ui-uneven-p)
                         (floor (* (library-ui-search--inner width) (library-ui-scale)))))))
    (setq library-ui-search--count counted)
    (when-let* ((minibuffer (cdr library-ui-search-reading)) ((buffer-live-p minibuffer)))
      (with-current-buffer minibuffer
        (setq library-ui-search--count counted)
        (library-ui-search--draw-note)))))

(defun library-ui-search--draw-hint (hint)
  "Draw HINT, a text, where nothing is typed, all of it muted: it is not typed."
  (let ((hint (library-ui--muted (substring-no-properties hint))) (start (minibuffer-prompt-end)))
    (put-text-property 0 (min 1 (length hint)) 'cursor t hint)
    (library-ui-search--overlay start start 'after-string hint)
    (setq library-ui-search--drawn-as (list (+ (string-width (minibuffer-prompt)) (string-width hint))))))

(defun library-ui-search--draw-text (text)
  "Draw TEXT, the input."
  (pcase-let* ((start (minibuffer-prompt-end))
               (`(,parts . ,ignored) (library-ui-search--parts text (library-query text) (- (point) start))))
    (dolist (part parts) (library-ui-search--draw-part start text part))
    (pcase-dolist (`(,beg . ,end) ignored)
      (library-ui-search--overlay (+ start beg) (+ start end) 'face 'library-ui-ignored 'priority 1))
    (setq library-ui-search--drawn-as
          (cons (+ (string-width (minibuffer-prompt))
                   ;; As painted: a line that wraps would move what is under it.
                   (ceiling (string-pixel-width text) (frame-char-width))
                   ;; The blanks in each box.
                   (* 2 (seq-count (lambda (part) (nth 2 part)) parts)))
                (library-ui-search--words text ignored)))))

(defun library-ui-search--draw (hint)
  "Draw what is typed as the search line has it; HINT, called, says what
stands there while that is nothing."
  (mapc #'delete-overlay library-ui-search--overlays)
  (setq library-ui-search--overlays nil)
  (let ((text (minibuffer-contents-no-properties)))
    (if (string-empty-p text) (library-ui-search--draw-hint (or (funcall hint) ""))
      (library-ui-search--draw-text text)))
  (library-ui-search--draw-note))

(defun library-ui-search--new-keys (screen)
  "Have the header line of SCREEN, a buffer, say the keys of the search now."
  (when (buffer-live-p screen) (with-current-buffer screen (force-mode-line-update))))

(defun library-ui-search--follow (show hint screen)
  "Draw what is typed over SCREEN, and HINT as `library-ui-search--draw' does,
now and as it changes.  Then call SHOW with it and where its cursor is, once
it is painted.  Returns a function that ends this."
  (let ((shown nil) (keys nil) (timer nil) (refit (library-ui-search--refit-note)))
    (library-ui-search--draw hint)
    (add-hook 'post-command-hook
              (lambda ()
                (let ((input (list (minibuffer-contents-no-properties)
                                   (- (point) (minibuffer-prompt-end)))))
                  (when (or (not library-ui-search--note) (library-ui-search--told-p))
                    (library-ui-search--draw-note))
                  (library-ui-search--draw-note-later)
                  (unless (equal input shown)
                    (when timer (cancel-timer timer))
                    (library-ui-search--draw hint)
                    ;; A header line made anew has the whole page painted.
                    (unless (equal keys (setq keys (library-ui-search--typed-keys)))
                      (library-ui-search--new-keys screen))
                    (setq shown input
                          ;; One of no time at all runs before the paint.
                          timer (run-with-idle-timer 0.001 nil #'library-ui-search--tell
                                                     show input)))))
              nil t)
    (lambda ()
      (when timer (cancel-timer timer))
      (funcall refit))))

(defun library-ui-search--tell (show input)
  "Call SHOW with INPUT; an error is told of and ends nothing."
  (with-demoted-errors "Library: %S" (apply show input)))

(defun library-ui-search-read (text show hint)
  "Read a search over the search line of the selected window, TEXT at first,
calling SHOW with it and where the cursor is in it, each time that changes.
HINT returns what the line says while there is none."
  (setq library-ui-search--asked nil library-ui-search--sources nil)
  (let* ((end #'ignore) (window (selected-window)) (screen (current-buffer)) (romacs-complete-count-format nil)
         ;; Another prompt over this one has its own keys.
         (prompted (lambda (_frame) (library-ui-search--new-keys screen))))
    (add-hook 'window-buffer-change-functions prompted)
    (unwind-protect
        (minibuffer-with-setup-hook
            (lambda ()
              (setq-local completion-styles nil ; but the search's own
                          romacs-complete-preselect 'prompt
                          romacs-complete-position (lambda () (library-ui-search-place window)))
              ;; The magnifier as the field has it, not as a prompt's words.
              (overlay-put (make-overlay (point-min) (minibuffer-prompt-end))
                           'face '(:inherit romacs-ui-accent :weight normal))
              (library-ui-search--read-at screen (cons window (current-buffer)))
              (setq end (library-ui-search--follow show hint screen)
                    ;; Said once this prompt has its place, whose width it needs.
                    library-ui-search--count (buffer-local-value 'library-ui-search--count screen)))
          (completing-read (library-ui-search--prompt) #'library-ui-search--table nil nil text
                           'library-ui-search-history))
      (remove-hook 'window-buffer-change-functions prompted)
      (funcall end)
      (library-ui-search--read-at screen nil))))

(provide 'library-ui-search)
;;; library-ui-search.el ends here
