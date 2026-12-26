;;; library-ui-search.el --- The Library screen's search line  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A search as the Library screen shows it, in a box over what it finds, and
;; as it is typed: `library-ui-search-read' completes its fields and values
;; where the cursor is.

;;; Code:

(require 'library)
(require 'library-ui-look)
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
  "What may stand AT in the search TEXT, as `library-query-complete' says."
  (unless (equal (car library-ui-search--asked) (cons text at))
    (setq library-ui-search--asked (cons (cons text at) (library-query-complete text at))))
  (cdr library-ui-search--asked))

(defun library-ui-search--table (string _pred action)
  "A completion table of what may stand at the end of the search STRING."
  (pcase action
    ('metadata '(metadata (category . library-query) (display-sort-function . identity)
                          (affixation-function . library-ui-search--affixes)))
    (`(boundaries . ,after)
     (let ((at (length string)))
       (pcase-let ((`(,beg ,end) (library-ui-search--ask (concat string after) at)))
         `(boundaries ,(or beg at) . ,(- (or end at) at)))))
    ('t (mapcar #'car (nth 2 (library-ui-search--ask string (length string)))))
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
    ("is:" . "reading, done, new") ("in:" . "a source"))
  "What each field takes, as its name is listed.")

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
                                     (library-ui--muted
                                      (alist-get value library-ui-search--examples "" nil #'equal)))
                           (concat (make-string (+ 3 (- width (string-width value))
                                                   (- room (length count)))
                                                ?\s)
                                   (library-ui--muted count))))))
               values found counts)))

(defun library-ui-search--follow (show)
  "Call SHOW with what the minibuffer has and where its cursor is, when that
changes, once it is painted.  Returns a function that ends this."
  (let ((shown nil) (timer nil))
    (add-hook 'post-command-hook
              (lambda ()
                (let ((input (list (minibuffer-contents-no-properties)
                                   (- (point) (minibuffer-prompt-end)))))
                  (unless (equal input shown)
                    (when timer (cancel-timer timer))
                    (setq shown input
                          ;; One of no time at all runs before the paint.
                          timer (run-with-idle-timer 0.001 nil #'library-ui-search--tell
                                                     show input)))))
              nil t)
    (lambda () (when timer (cancel-timer timer)))))

(defun library-ui-search--tell (show input)
  "Call SHOW with INPUT; an error is told of and ends nothing."
  (with-demoted-errors "Library: %S" (apply show input)))

(defun library-ui-search--mark ()
  "What the search line begins with, and the input in its place."
  (concat (or (romacs-icon 'search 'romacs-ui-accent) "/") "  "))

(defun library-ui-search--place (window)
  "Where the search line of the screen in WINDOW is, or nil if out of sight."
  (when (window-live-p window)
    (with-current-buffer (window-buffer window)
      (and (equal (get-text-property (point-min) 'library-ui-stop) '(search))
           (romacs-ui-box-place (point-min) window)))))

(defun library-ui-search-read (text show)
  "Read a search, TEXT at first, calling SHOW with it and where the cursor is
in it, each time that changes."
  (setq library-ui-search--asked nil)
  (let* ((end #'ignore) (window (selected-window)) (romacs-complete-count-format nil)
         (romacs-complete-position (lambda () (library-ui-search--place window))))
    (unwind-protect
        (minibuffer-with-setup-hook
            (lambda ()
              (setq-local romacs-complete-preselect 'prompt)
              ;; The magnifier as the field has it, not as a prompt's words.
              (overlay-put (make-overlay (point-min) (minibuffer-prompt-end))
                           'face '(:inherit romacs-ui-accent :weight normal))
              (setq end (library-ui-search--follow show)))
          (completing-read (library-ui-search--mark) #'library-ui-search--table nil nil text
                           'library-ui-search-history))
      (funcall end))))

;;;; What is shown

(defvar-keymap library-ui-search-line-map
  :doc "Keys of the mouse on the search line, which library-ui.el adds to."
  "<down-mouse-1>" #'ignore)

(defun library-ui-search--typing-p (text span at)
  "Whether what is at SPAN in the search TEXT, unknown, is still typed AT it."
  (and at (<= (car span) at (cdr span))
       (let ((token (substring text (car span) (cdr span))))
         (or (string-match-p ":\\'\\|\\`-?year:[0-9.]*\\'" token)
             (nth 2 (library-ui-search--ask text at))))))

(defun library-ui-search--box (text term ignored)
  "TEXT, TERM's of a search: a word as it is, a field and its values in a box.
IGNORED are the spans of the whole search that nothing is known by."
  (if-let* ((field (plist-get term :field)))
      (let ((box (romacs-ui-tag text :bleed '(0 . -3)
                                :look (if (plist-get term :not) 'warning
                                        (pcase field
                                          ("type" 'accent) ("tag" 'info) ("is" 'success)
                                          (_ 'muted)))))
            ;; A blank comes before TEXT.
            (start (1- (plist-get term :beg))))
        (pcase-dolist (`(,beg . ,end) ignored box)
          (when (<= (plist-get term :beg) beg end (plist-get term :end))
            (add-face-text-property (- beg start) (- end start) 'library-ui-ignored nil box))))
    text))

(defun library-ui-search--drawn (text query at)
  "TEXT, whose QUERY is parsed, term by term: (DRAWN . IGNORED).
IGNORED is what nothing is known by, unless it is still typed AT it."
  (let ((text (copy-sequence text))
        (terms (seq-filter (lambda (term) (plist-get term :beg)) (plist-get query :terms)))
        (parts nil) (ignored nil))
    (pcase-dolist ((and span `(,beg . ,end)) (plist-get query :unknown))
      (let ((typing (library-ui-search--typing-p text span at)))
        (unless typing
          (push span ignored)
          (add-face-text-property beg end 'library-ui-ignored nil text))
        ;; One of a term's values is drawn with the term.
        (unless (seq-some (lambda (term) (<= (plist-get term :beg) beg end (plist-get term :end)))
                          terms)
          (push (cons beg
                      (if typing
                          (romacs-ui-tag (substring text beg end) :look 'muted :bleed '(0 . -3))
                        (substring text beg end)))
                parts))))
    (pcase-dolist ((and term (map :beg :end)) terms)
      (push (cons beg (library-ui-search--box (substring text beg end) term ignored)) parts))
    (cons (mapconcat #'cdr (sort parts :key #'car) " ")
          (mapcar (pcase-lambda (`(,beg . ,end)) (substring-no-properties text beg end))
                  (nreverse ignored)))))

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

(provide 'library-ui-search)
;;; library-ui-search.el ends here
