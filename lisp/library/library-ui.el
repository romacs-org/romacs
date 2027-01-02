;;; library-ui.el --- The Romacs Library screen  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; `library-ui' shows the Library: Home (library-ui-home.el), or what a search
;; finds (library-ui-results.el) as it is typed (library-ui-search.el), and
;; more of the item selected (library-ui-preview.el).
;;
;; The screen is a list of a source's rows (romacs-list-rows.el), those of what
;; is searched for under a search line, its head.  While it shows Home it is a
;; page (romacs-page.el) and has no row.  What a screen shows is one record,
;; `library-ui--screen'; what is selected is the item, or what of Home, at point.  A command that takes an
;; item takes its id before it asks anything, and tells every screen what it
;; changed.
;;
;; A restart keeps what was searched and the id of the item selected
;; (romacs-desktop-view.el).  Until a window shows the screen it reads nothing,
;; and until that is drawn whatever draws it anew reads it by those.

;;; Code:

(autoload 'romacs-link-copy "romacs-link-commands" nil t)
(autoload 'romacs-link-backlinks "romacs-link-commands" nil t)
(require 'cl-lib)
(require 'library)
(require 'library-operations)
(require 'library-ui-home)
(require 'library-ui-look)
(require 'library-ui-parts)
(require 'library-ui-preview)
(require 'library-ui-results)
(require 'library-ui-search)
(require 'romacs-menu-registry)
(require 'romacs-desktop-view)
(require 'romacs-key-hint)
(require 'romacs-list-rows)
(require 'romacs-manual)
(require 'romacs-mode-menu)
(require 'romacs-page)

(declare-function romacs-tutorial "romacs-tutorial" (&optional restart))

;;;###autoload
(defcustom library-info-command 'library-ui
  "What `library-info-dispatch' (`C-h i') opens."
  :type '(choice (const :tag "Romacs Library" library-ui)
                 (const :tag "Romacs Manuals" romacs-manuals)
                 (const :tag "Classic GNU Info" info))
  :group 'library-ui)

(defcustom library-ui-filter-limit 1000
  "The most results shown."
  :type 'natnum
  :group 'library-ui)

(defcustom library-ui-inline-preview-max 12
  "The most results the selected one is told of under."
  :type 'natnum
  :group 'library-ui)

(defcustom library-ui-preview t
  "Whether results tell of the selected item, while they are few, at first.
\\<library-ui-mode-map>\\[library-ui-toggle-preview] hides that.
Over many results it shows it."
  :type 'boolean
  :group 'library-ui)

;;;; What a screen shows

(cl-defstruct (library-ui--screen (:constructor library-ui--screen) (:copier library-ui--copy))
  "What a Library screen shows: Home, or RESULTS of the search TEXT.
QUERY is TEXT parsed, SOURCE its rows and STORED the count if known or
`recent' for the picker's opening list.  FACTS are Home's until a change.
AT is where the cursor is in TEXT while that is typed.  PREVIEW is t to tell of
the selected item, `few' under a few results alone, or nil."
  results (text "") query source stored facts at (preview (and library-ui-preview 'few)))

(defvar-local library-ui--now nil "What this screen shows, a `library-ui--screen'.")
(defvar-local library-ui--hidden t "Whether no window shows it, or did since it was drawn last.")
(defvar-local library-ui--headed nil
  "How long the head over the results is, and what it was drawn of last; or nil.")
(defvar-local library-ui--most nil
  "The most results a search was known to have, (TEXT . COUNT): the list may
have fewer as text later, and the count does not go back.")
(defvar-local library-ui--told nil "What the preview was drawn of last, or nil for nothing.")
(defvar-local library-ui--telling nil "Whether the preview shows.")

(defun library-ui--results-p ()
  "Whether the screen shows what a search finds, and not Home."
  (library-ui--screen-results library-ui--now))

(defun library-ui--facts (&optional sorted)
  "Home's facts.  Its names stay in the order they have while a window shows it,
unless they are to be read again and SORTED, the most used first."
  (when sorted (setf (library-ui--screen-facts library-ui--now) (library-ui-home-read)))
  (with-memoization (library-ui--screen-facts library-ui--now)
    (let ((facts (library-ui-home-read)))
      (if (and romacs-page-mode (get-buffer-window nil t)) (library-ui-home-as-shown facts (romacs-page-items)) facts))))

(defun library-ui--empty-p ()
  "Whether the Library has no item."
  (= (plist-get (library-ui--facts) :total) 0))

(defun library-ui--places ()
  "Where each window is, for `library-ui--draw' to have it there."
  (if (library-ui--results-p) (romacs-list-rows-spots) 'here))

(defun library-ui--draw (&optional places)
  "Draw the screen, its windows at PLACES or, without any, at the start.
What a restart brought back is kept until then, and while a search is typed."
  (if (library-ui--results-p) (library-ui--draw-results places) (library-ui--draw-home places))
  (romacs-desktop-view-settle)
  (force-mode-line-update))

(defvar-local library-ui--uneven nil "Whether what is shown was drawn for uneven windows.")

(defun library-ui--enter-home ()
  "Have the screen be a page, its list without a row then.
Return nil if it is one already."
  (unless romacs-page-mode
    (romacs-list-rows-show (romacs-rows-sequence []))
    (romacs-list-rows-frame 'head nil)
    (setq-local line-spacing library-ui-home-spacing)
    (romacs-page-mode)
    t))

(defun library-ui--leave-home (keep)
  "Switch from Home to an empty list.  KEEP preserves pre-search views."
  (when romacs-page-mode
    (romacs-page-leave nil keep)
    (romacs-page-mode -1)
    (setq-local line-spacing library-ui--spacing)
    (let ((inhibit-read-only t)) (with-silent-modifications (erase-buffer)))))

(defun library-ui--draw-home (places)
  "Draw Home, its windows at PLACES: `here', as they are, `left', as they were
as it was left, or the start, or from there the card of an item, its id."
  (library-ui--tell nil)
  (library-ui-search-counted nil (library-ui-width) "")
  (let ((entered (library-ui--enter-home)) (put (library-ui-home-put)))
    (romacs-page-show (library-ui-home-page (library-ui--facts)))
    (when (get-buffer-window nil t) (setq library-ui--hidden nil))
    (cond ((eq places 'left) (romacs-page-return nil entered))
          ((eq places 'here) (mapc #'romacs-page-start put))
          (t (mapc #'romacs-page-start (or (get-buffer-window-list nil nil t) '(nil))))))
  (when (stringp places) (romacs-page-goto-from (romacs-page-places) 'continue (cons 'card places))))

(defun library-ui--draw-results (places)
  "Draw results at PLACES.  With `left', keep the views saved before the
search and show results from the start."
  (library-ui--leave-home (eq places 'left))
  (cl-symbol-macrolet ((text (library-ui--screen-text library-ui--now))
                       (query (library-ui--screen-query library-ui--now))
                       (source (library-ui--screen-source library-ui--now))
                       (stored (library-ui--screen-stored library-ui--now)))
    ;; None while it fails: what the query says is not what the rows before are of.
    (setf source nil query (library-query text))
    (setf source (library-ui-results-source query) stored (library-count-stored query))
    (setq library-ui--headed nil)
    (romacs-list-rows-show source nil (unless (eq places 'left) places))
    ;; No row was found yet, or the list would have said how many.
    (unless library-ui--headed (library-ui--draw-head nil))))

(defun library-ui--at-least (held text)
  "HELD (`romacs-list-rows-held'), or while that is not all the most there
were of TEXT's results."
  (pcase held
    (`(,n) (let ((most (if (equal (car library-ui--most) text) (max n (cdr library-ui--most)) n)))
             (setq library-ui--most (cons text most))
             (list most)))
    (_ held)))

(defun library-ui--draw-head (held)
  "Draw the search over its results, HELD of them (`romacs-list-rows-held')."
  (pcase-let* (((cl-struct library-ui--screen text query stored at) library-ui--now)
               (head (list text query (library-ui-width) at
                           (if (romacs-list-rows-dim-p) "searching…"
                             (library-ui-results-count stored (library-ui--at-least held text)))
                           (setq library-ui--uneven (and (library-ui-uneven-p) t)))))
    (unless (equal head (cdr library-ui--headed))
      (let ((drawn (apply #'library-ui-search-head head)))
        (setq library-ui--headed (cons (length drawn) head))
        (romacs-list-rows-frame 'head drawn)
        (library-ui-search-counted (nth 4 head) (nth 2 head) text)))))

(defun library-ui--held ()
  "Count the results anew: the list has more of them, or others."
  (when (library-ui--results-p) (library-ui--draw-head (romacs-list-rows-held))))

(defun library-ui--show (results &optional text places)
  "Show RESULTS of the search TEXT, or Home when nil, from the start or, of
Home, its windows at PLACES (`library-ui--draw-home')."
  (romacs-desktop-view-claim)
  (setf (library-ui--screen-results library-ui--now) results
        (library-ui--screen-text library-ui--now) (or text ""))
  (unless results (library-ui--facts t))
  (library-ui--draw places))

(defun library-ui--changed (&optional id)
  "Show on every screen what changed: the item ID alone, or anything."
  (dolist (buffer (buffer-list))
    (when (provided-mode-derived-p (buffer-local-value 'major-mode buffer) 'library-ui-mode)
      (with-current-buffer buffer
        (library-ui--update id)
        (library-ui-search-renew)))))

(defun library-ui--update (id)
  "Show what changed (`library-ui--changed') on this screen."
  (unless (romacs-desktop-view-refill)
    (pcase-let (((cl-struct library-ui--screen results text query source) library-ui--now))
      ;; That a part is done is no part of the item the preview tells of.
      (setf (library-ui--screen-facts library-ui--now) nil library-ui--told nil)
      (if (not (and id results source (equal query (library-query text))))
          (library-ui--draw (library-ui--places))
        (setf (library-ui--screen-stored library-ui--now) (library-count-stored query))
        (romacs-rows-changed source (list id))))))

(defun library-ui--heard (id)
  "Have each screen in sight tell where the item ID now is, as one plays on
beside it.  The others do once they are shown."
  (dolist (buffer (buffer-list))
    (when (and (provided-mode-derived-p (buffer-local-value 'major-mode buffer) 'library-ui-mode) (get-buffer-window buffer t))
      (with-current-buffer buffer (library-ui--update id)))))

(add-hook 'library-left-functions #'library-ui--heard)

(defun library-ui--fit (&rest _)
  "Draw results in the windows as they are now.  Home, a page, has the same text
in all."
  (when (library-ui--results-p) (library-ui--redraw)))

(defun library-ui--redraw (&optional anew)
  "Draw the screen in its windows as they are now, from facts read ANEW if so,
and sorted if that is `sorted'."
  (unless (romacs-desktop-view-refill)
    (when anew (setf (library-ui--screen-facts library-ui--now) nil))
    (when (and (eq anew 'sorted) (not (library-ui--results-p))) (library-ui--facts t))
    (library-ui--draw (library-ui--places))))

(defun library-ui--shown-again ()
  "Bring the screen up to date in a window that shows it again.  Home is opened
anew, unless another window has it: its text is for both."
  (let ((hidden (prog1 library-ui--hidden (setq library-ui--hidden nil))))
    (cond ((library-ui--results-p) (library-ui--redraw t))
          (hidden (library-ui--redraw 'sorted)))))

;;;; What is selected

(defun library-ui--item ()
  "The item selected, or nil."
  (if (library-ui--results-p) (library-ui-results-item)
    (pcase (romacs-page-selected-name) (`(continue (card . ,id)) (library-item id)))))

(defun library-ui--selected ()
  "The selected item, or an error."
  (or (library-ui--item)
      (user-error
       (cond ((eq romacs-list-pending t) "Still searching: no item is selected yet")
             ((romacs-list-pending-p) "Still looking for this window's item: none is selected yet")
             ("No item selected")))))

(defun library-ui--id ()
  "The id of the item selected, or an error."
  (plist-get (library-ui--selected) :id))

(defun library-ui--window ()
  "The window whose item is told of, or nil: the selected one, that a search
is typed from, or the first there is."
  (let ((from (minibuffer-selected-window)))
    (if (and from (eq (window-buffer from) (current-buffer))) from (get-buffer-window))))

(defun library-ui--item-in (window)
  "The result selected in WINDOW, or in none where point is."
  (save-excursion
    (when window (goto-char (window-point window)))
    (library-ui--item)))

(defun library-ui--sync ()
  "Show what is selected in each window, and the preview of the item at point."
  (when (and (library-ui--results-p) (romacs-list-rows-dim-p)) (library-ui--draw-head nil))
  ;; Whatever moved, the text or its size.
  (when-let* ((window (library-ui--window)) (at (window-point window)))
    (library-ui-preview-keep-clear window)
    ;; It moved point: the selection goes along, and this is not run again.
    (when (and (eq window (selected-window)) (/= at (window-point window)))
      (let ((romacs-list-highlight-hook nil)) (romacs-list-highlight))))
  ;; Home's cards say what they are themselves.
  (library-ui--tell (and (library-ui--screen-preview library-ui--now) (library-ui--results-p)
                         (library-ui--item-in (library-ui--window)))))

(defconst library-ui--air 80
  "The pixels no line has over and under a few results and their preview: the
room in the search line and round it, and in the card.")

(defun library-ui--leave-room-p (rows lines window)
  "Whether WINDOW shows ROWS results whole, and a card of LINES after them."
  (or (null window)
      (<= (+ (* (+ rows lines 3 (count-lines (point-min) (+ (point-min) (or (car library-ui--headed) 0))))
                (window-default-line-height window))
             (if (display-graphic-p) library-ui--air 0))
          (window-body-height window t))))

(defun library-ui--tell (item)
  "Tell of ITEM where a few rows, all there, leave room, else over the last
rows if the screen is to tell of any.  Of nil, not at all.
What is under the rows is text, the same in each window: only a window alone
has the card there, and among several it is over the one whose item it tells."
  (let* ((held (romacs-list-rows-held)) (window (library-ui--window))
         (alone (length< (get-buffer-window-list nil nil t) 2))
         (columns (and window (floor (window-body-width window) (library-ui-scale))))
         (size (and window (list columns (window-body-height window t) (window-default-line-height window))))
         (few (and (library-ui--results-p) (cdr held)
                   (<= (car held) library-ui-inline-preview-max)))
         (fits (and window (display-graphic-p) (library-ui-preview-fits-p window)))
         (told (and item (list item few alone (car held) (library-ui-width) size fits))))
    ;; Moving over what it tells already costs no more than this.
    (unless (and told (equal told library-ui--told))
      (setq library-ui--told told)
      (let* ((asked (eq (library-ui--screen-preview library-ui--now) t))
             ;; Without a right fringe the truncation mark takes a text cell.
             (inset (if (and window (display-graphic-p) (zerop (cadr (window-fringes window)))) 1 0))
             (lines (and few (library-ui--lines item (- (library-ui-width) inset))))
             (room (and lines (library-ui--leave-room-p
                               (car held) (if alone (length lines) library-ui-preview-whole) window)))
             (under (and alone room lines))
             (over (and item fits (not under) (or asked room)
                        (library-ui--lines item columns t))))
        (romacs-list-rows-frame
         'foot (and under (concat "\n" (library-ui-preview-card under) "\n")))
        (if over (library-ui-preview-float over window item) (library-ui-preview-hide))
        (setq library-ui--telling (and (or under over) t))))))

(defun library-ui--lines (item width &optional whole)
  "What to tell of ITEM on a card in a window WIDTH columns wide.
WHOLE is `library-ui-preview-lines''s."
  (when item
    (library-ui-preview-lines
     item (max 20 (library-ui-inner width))
     `(,@(and (directory-name-p (plist-get item :path))
                `((library-ui-episodes . ,(library-ui-parts-noun item))))
         (romacs-link-copy . "cite") (library-ui-done . "done") (library-ui-tag . "tag"))
     whole)))

;;;; Searching

(defun library-ui--typed (text at)
  "Show what TEXT finds, typed so far with the cursor AT its place in it."
  (let ((before (string-trim (library-ui--screen-text library-ui--now)))
        (search (string-trim text)))
    (setf (library-ui--screen-at library-ui--now) at)
    (cond ((or (romacs-desktop-view-recipe) (not (equal search before)))
           (setf (library-ui--screen-text library-ui--now) text)
           (setf (library-ui--screen-results library-ui--now)
                 (not (string-empty-p search)))
           (unless (library-ui--results-p) (library-ui--facts t))
           (library-ui--draw 'left))
          ((library-ui--results-p)
           (setf (library-ui--screen-text library-ui--now) text
                 (library-ui--screen-query library-ui--now) (library-query text))
           (library-ui--held)))))

(defun library-ui--reach-search ()
  "Bring the selected window to its start if its search line is out of sight."
  (unless (romacs-ui-field-place (selected-window))
    (if (library-ui--results-p) (romacs-list-rows-show-first) (romacs-page-first))))

(defun library-ui--placeholder ()
  "What the search line says while nothing is searched."
  (if (and (library-ui--results-p) (string-empty-p (library-ui--screen-text library-ui--now))) (library-ui--muted "All")
    (library-ui-home--example (library-ui--facts))))

(defun library-ui-filter (&optional text)
  "Search the Library, from TEXT or what is searched now: what is found
shows as it is typed, in the place of the search line.
Quitting, or searching for the same again, shows what was shown, each window
where it was, with what changed in the Library since.  While a search is still
typed over this screen in another window, that is what it shows."
  (interactive nil library-ui-mode)
  (library-ui--read-back)
  (when (and (not (library-ui--results-p)) (library-ui--empty-p)) (user-error "Your library is empty"))
  (let ((screen (current-buffer)) (before (library-ui--copy library-ui--now))
        (places (library-ui--places)) (done nil))
    (unless (library-ui--results-p) (setq places 'left) (romacs-page-leave))
    (cl-flet ((there (function)
                (lambda (&rest arguments)
                  (when (buffer-live-p screen) (with-current-buffer screen (apply function arguments))))))
      (unwind-protect
          (romacs-desktop-view-hold
           (romacs-desktop-view-current)
           (lambda ()
             (library-ui--reach-search)
             (let ((text (string-trim
                          (library-ui-search-read (or text (library-ui--screen-text before))
                                                  (there #'library-ui--typed) (there #'library-ui--placeholder)))))
               (unless (equal text (string-trim (library-ui--screen-text before))) (setq done text)))))
        (if done (funcall (there #'library-ui--typed) done nil) (funcall (there #'library-ui--back) before places))
        (funcall (there #'romacs-ui-field-tell-again))))))

(defun library-ui--back (before places)
  "Show BEFORE, a `library-ui--screen', again, the windows at PLACES; or what
a restart brought back, if that is still to be shown."
  (unless (romacs-desktop-view-refill)
    (setf (library-ui--screen-facts before) (library-ui--screen-facts library-ui--now)
          library-ui--now before)
    (library-ui--draw places)))

(defun library-ui-home ()
  "Show the Library's Home: from results each window as it was left, on the item
that was opened, and else from the start."
  (interactive nil library-ui-mode)
  (library-ui--show nil nil (and (library-ui--results-p) 'left)))

;;;; Acting

(defun library-ui--open-action (action)
  "Open what ACTION, of an item of Home, names, or show what it finds."
  (pcase action
    ('(search) (library-ui-filter))
    ('(type) (library-ui--show t))
    ('(tags) (library-ui-filter "tag:"))
    ('(sources) (library-ui-filter "in:"))
    (`(card . ,id) (library-open id))
    ('(manual . "Tutorial") (romacs-tutorial))
    (`(manual . ,title) (romacs-manual title))
    (`(,field . ,value)
     (library-ui--show t (library-query-term (if (eq field 'source) "in" (symbol-name field))
                                             (format "%s" value))))))

(defun library-ui-open ()
  "Open the item selected where it was left, or what is selected on Home.
A show, or another item of many parts, opens on the page of those."
  (interactive nil library-ui-mode)
  (if (not (library-ui--results-p)) (romacs-page-open)
    (let ((id (library-ui--id)))
      (if (library-ui-parts-p (library-ui--item)) (library-ui-parts id) (library-open id)))))

(defun library-ui-open-clicked (event)
  "Open what EVENT, a click, is on.  The search line takes no selection."
  (interactive "e" library-ui-mode)
  (let* ((start (event-start event)) (window (posn-window start)))
    (if (not (eq (get-text-property (posn-point start) 'keymap (window-buffer window))
                 library-ui-search-line-map))
        (progn (mouse-set-point event) (library-ui-open))
      (select-window window)
      (library-ui-filter))))

(defun library-ui-toggle-preview ()
  "Tell of the item selected, also over many results, or tell of it no more."
  (interactive nil library-ui-mode)
  (unless (library-ui--results-p) (user-error "Results have a preview, Home has none"))
  (setf (library-ui--screen-preview library-ui--now) (not library-ui--telling))
  (setq library-ui--told nil)
  (library-ui--sync)
  (when (and (eq (library-ui--screen-preview library-ui--now) t)
             (not library-ui--telling) (library-ui--item))
    (message "The window is too low for the preview")))

(defun library-ui-episodes (id)
  "Show the episodes, lessons or chapters of the item ID, the one selected."
  (interactive (list (library-ui--id)) library-ui-mode)
  (library-ui-parts id))

(defun library-ui-done (id &optional undo)
  "Note that the item ID, the one selected, is done or, to UNDO that, is not."
  (interactive (list (library-ui--id) current-prefix-arg) library-ui-mode)
  (library-done id undo)
  (library-ui--changed id))

(defun library-ui--check-tags (tags)
  "Require nonblank TAGS before changing any item."
  (when (or (null tags) (seq-some (lambda (tag) (string-empty-p (library-query-tag tag))) tags))
    (user-error "Give nonblank tags to add or remove")))

;;;###autoload
(defun library-ui-tag (id &optional add remove)
  "Add or remove personal tags on one item by ID or path.
Only tags added by hand can be removed."
  (declare (operation library (id string) (add strings) (remove strings) :name tag))
  (interactive (let* ((id (library-ui--id)) (own (library-own-tags id)))
                 (list id (split-string (read-string "Add tags (space-separated): ") nil t)
                       (and own (split-string (read-string (format "Remove tags (of %s): " (string-join own " "))) nil t))))
               library-ui-mode)
  (library-ui--check-tags (append add remove))
  (let ((id (library-tag id add remove)))
    (library-ui--changed id)
    (library-get id)))

;;;###autoload
(defun library-ui-add (path title &optional type tags year author)
  "Add an item with TITLE and optional TYPE. PATH is a full path, a URL or a name.
End a folder path with /. Use book, paper, course, series, audiobook, film,
music, manual, web, video or a type of your own."
  (declare (operation library (path string) (title string) (type symbol)
                      (tags strings) (year integer) (author string) :name add))
  (interactive (list (let ((text (library-check-path (read-string "File, folder, or URL: "))))
                       (if (string-match-p "\\`[[:alpha:]][[:alnum:]+.-]*:" text)
                           text (expand-file-name text)))
                     (read-string "Title: ")
                     (let ((type (completing-read "Type (optional): "
                                                  (mapcar (lambda (type) (symbol-name (car type)))
                                                          library-types))))
                       (unless (string-empty-p type) (intern type))))
               library-ui-mode)
  (when tags (library-ui--check-tags tags))
  (let ((id (library-add path title :type type :tags tags :year year :author author)))
    (library-ui--changed)
    (library-get id)))

(defun library-ui-refresh ()
  "Look for what is new in `library-sources', in the background."
  (interactive nil library-ui-mode)
  (library-ui--read-back)
  (unless (romacs-desktop-view-unseen-p)
    (library-refresh)
    (unless (library-ui--results-p) (library-ui--redraw 'sorted))
    (message "Looking for what is new...")))

;;;; The mode

(defvar-keymap library-ui-mode-map
  :doc "Keys of the Library screen."
  :parent romacs-list-rows-mode-map
  ;; A row is one thing: there is nowhere to go in it.
  "<remap> <forward-char>" #'ignore
  "<remap> <right-char>" #'ignore
  "<remap> <backward-char>" #'ignore
  "<remap> <left-char>" #'ignore
  "TAB" #'romacs-list-next
  "<backtab>" #'romacs-list-previous
  "RET" #'library-ui-open
  "<mouse-2>" #'library-ui-open-clicked
  "<follow-link>" 'mouse-face
  "/" #'library-ui-filter
  "^" #'library-ui-home
  "DEL" #'library-ui-home
  "v" #'library-ui-toggle-preview
  "e" #'library-ui-episodes
  "c" #'romacs-link-copy "C-x M-b" #'romacs-link-backlinks
  "d" #'library-ui-done
  "t" #'library-ui-tag
  "a" #'library-ui-add
  "g" #'library-ui-refresh
  "?" #'romacs-mode-menu)

;; Pressed there, the mouse leaves point, what is selected, where it is.
(keymap-set library-ui-search-line-map "<mouse-1>" #'library-ui-open-clicked)

(romacs-mode-menu-annotate-default library-ui-mode-map
  :description "Library"
  :exit-key "C-g"
  :group "Find & Browse"
  library-ui-filter "Filter & search"
  library-ui-open "Open item"
  library-ui-episodes "Episodes and parts"
  library-ui-home "Home view"
  library-ui-toggle-preview "Toggle preview"
  :group "Organize"
  romacs-link-copy "Copy link" romacs-link-backlinks "Backlinks"
  library-ui-done "Mark done"
  library-ui-tag "Edit tags"
  library-ui-add "Add item"
  :group "Session"
  library-ui-refresh "Refresh sources"
  quit-window "Close view")

(romacs-mode-menu-register-default 'library-ui-mode 'library-ui-mode-map)

(defconst library-ui--header-taken 10
  "The columns a pane's header takes beside its buffer's name and the header
line: the name's icon, lock and box, and the gaps between them.")

(defun library-ui--header-search (hints)
  "What is searched, once the window is scrolled past it, or nil: before HINTS."
  (pcase library-ui--headed
    ;; The blank line that ends the head is no more of it to see.
    ((and `(,long ,text ,_ ,_ ,_ ,count ,_)
          (guard (and (>= (window-start) long) (library-ui--results-p))))
     (library-ui-search-brief text count (- (window-width) (string-width hints)
                                            (string-width (buffer-name))
                                            library-ui--header-taken)))))

(defun library-ui--keys ()
  "The commands the header line gives the keys of, as `romacs-key-hints' has them."
  (cond ((romacs-desktop-view-recipe) '((library-ui-refresh . "refresh") (quit-window . "close view")))
        ((library-ui--results-p)
         `((library-ui-open . "open") (library-ui-filter . "search")
           (library-ui-home . "home") (library-ui-toggle-preview . ,(if library-ui--telling "hide preview" "preview"))
           (quit-window . "close view")))
        ((library-ui--empty-p)
         `((romacs-page-open . "open") (library-ui-add . "add")
           ,@(unless (library-refreshing-p) '((library-ui-refresh . "refresh")))
           (quit-window . "close view")))
        (t '((romacs-page-open . "open") (library-ui-filter . "search")
             (library-ui-refresh . "refresh") (quit-window . "close view")))))

(defun library-ui--header ()
  "The header line: the search once it is out of sight, and the keys to know,
which are the search's while that is typed."
  (let ((hints (or (romacs-ui-field-keys 'library-ui-muted)
                   (romacs-key-hints-after " " (library-ui--keys) 'library-ui-muted))))
    (if-let* ((search (library-ui--header-search hints)))
        (concat " " search "  " hints)
      hints)))

(defun library-ui--selection-box (row window)
  "The box of ROW selected in WINDOW, hidden during filtering."
  (unless (romacs-ui-field-typed-p window) (library-ui-results-box row)))

(defun library-ui--search-typed ()
  "Show that this screen's search is typed, or no more."
  ;; What only a search that has ended says (`library-ui--none').
  (setq buffer-invisibility-spec (if romacs-ui-field-readings '(t library-ui-search) '(t)))
  (romacs-list-highlight))

(defun library-ui--none ()
  "What the list says when it has no row, and no search is typed: its keys."
  (if (not (library-ui--results-p)) ""
    (concat "   " (library-ui--muted "No matching items.")
            (propertize (romacs-key-hint " Press \\[library-ui-filter] to edit or \\[library-ui-home] for Home."
                                         'library-ui-muted)
                        'invisible 'library-ui-search))))

(defun library-ui--resized (window)
  "See to what the size of WINDOW, showing the screen, changes without its
width in columns, for which the list is drawn anew (`romacs-list--resized')."
  (when (eq (window-buffer window) (current-buffer))
    (if (eq (not library-ui--uneven) (not (library-ui-uneven-p)))
        (library-ui--sync)
      (library-ui--fit))))

(defun library-ui--windows-changed (frame)
  "Leave nothing of a screen in FRAME's windows that show it no more, or are
closed."
  (dolist (buffer (seq-uniq (romacs-window-old-buffers frame)))
    (when (and (buffer-live-p buffer)
               (provided-mode-derived-p (buffer-local-value 'major-mode buffer) 'library-ui-mode))
      (with-current-buffer buffer (library-ui--unshown)))))

(defun library-ui--unshown ()
  "Leave nothing of this screen that its window, or any, shows no more."
  (cond ((not (get-buffer-window nil t)) (setq library-ui--hidden t) (library-ui--tell nil))
        ((when-let* ((window (library-ui-preview-over))) (not (and (window-live-p window) (eq (window-buffer window) (current-buffer)))))
         (setq library-ui--told nil)
         (library-ui-preview-hide))))

(define-derived-mode library-ui-mode romacs-list-rows-mode "Library"
  "What there is to read, watch and hear, found and opened where it was left.
\\{library-ui-mode-map}"
  :interactive nil
  (setq-local library-selected-item-function #'library-ui--selected
              line-spacing library-ui--spacing buffer-invisibility-spec '(t))
  (setq library-ui--now (library-ui--screen))
  (setq-local desktop-save-buffer #'romacs-desktop-view-save
              romacs-list-multiline t
              romacs-list-selection-box #'library-ui--selection-box
              romacs-list-rows-columns '(("Item" 1 nil))
              romacs-list-rows-limit library-ui-filter-limit
              romacs-list-rows-slice 10
              romacs-list-redraw-function #'library-ui--fit
              romacs-list-shown-function #'library-ui--shown-again
              romacs-list-empty-function #'library-ui--none
              romacs-list-filter-lighter-function #'ignore
              romacs-list-rows-filter-command #'library-ui-filter
              romacs-page-open-function #'library-ui--open-action
              romacs-page-draw-function #'library-ui--redraw
              header-line-format '((:eval (library-ui--header))))
  (romacs-set-page-default library-ui-measure)
  (add-hook 'romacs-list-rows-held-hook #'library-ui--held nil t)
  (add-hook 'romacs-ui-field-reading-hook #'library-ui--search-typed nil t)
  (add-hook 'romacs-list-highlight-hook #'library-ui--sync nil t)
  (add-hook 'post-command-hook #'library-ui--sync nil t)
  (add-hook 'text-scale-mode-hook #'library-ui--fit nil t)
  (add-hook 'window-size-change-functions #'library-ui--resized 10 t)
  (add-hook 'kill-buffer-hook #'library-ui-preview-hide nil t)
  (add-hook 'change-major-mode-hook #'library-ui-preview-hide nil t))

(add-hook 'library-refresh-hook #'library-ui--changed)
;; Not each screen's own: no such hook runs for a window that is closed.
(add-hook 'window-buffer-change-functions #'library-ui--windows-changed)

(defvar library-ui--looked nil "Whether a Library with sources was opened in this session.")

(defun library-ui--look-first ()
  "Look at `library-sources' by itself, once, when there is nothing yet."
  (when (and library-sources (not library-ui--looked) (not noninteractive))
    (setq library-ui--looked t)
    (when (library-ui--empty-p) (with-demoted-errors "Library: %S" (library-refresh)))))

;;;; Across a restart

(defun library-ui--recipe ()
  "What a restart keeps of the screen: (SEARCH . ID), SEARCH nil on Home, ID
the selected item's or nil."
  (if (library-ui--results-p)
      (cons (string-trim (library-ui--screen-text library-ui--now)) (plist-get (library-ui-results-item) :id))
    (cons nil (pcase (romacs-page-selected-name) (`(continue (card . ,id)) id)))))

(defun library-ui--fill (search id)
  "Show again what SEARCH finds, or Home when it is no text, each window on the
item ID, or on the first when that is not there any more."
  (let ((results (stringp search)) (id (and (stringp id) id)) (inhibit-read-only t))
    (setf (library-ui--screen-results library-ui--now) results
          (library-ui--screen-text library-ui--now) (if results search "")
          (library-ui--screen-at library-ui--now) nil
          (library-ui--screen-facts library-ui--now) nil)
    (with-silent-modifications (erase-buffer))
    (library-ui--draw
     (if (not results) id
       (when-let* ((id) (key (library-row-key (library-query search) id))) (list id key (/ (library-ui-height) 2) 0))))))

(defun library-ui--read-back ()
  "`romacs-desktop-view-refill', also for a window that has it already: what
tells it of that may have been stopped."
  (when (get-buffer-window nil t) (romacs-desktop-view-claim))
  (romacs-desktop-view-refill))

(romacs-desktop-view-define 'library-ui-mode
  :save #'library-ui--recipe :fill #'library-ui--fill :refresh #'library-ui-refresh)

;;;###autoload
(defun library-ui (&optional search)
  "Show the Library, or what SEARCH finds in it."
  (interactive)
  (pop-to-buffer-same-window (get-buffer-create "*Library*"))
  (unless (derived-mode-p 'library-ui-mode) (library-ui-mode))
  (let ((searched (and search (not (string-empty-p search)))))
    (unless (and (not searched) (library-ui--read-back))
      (setf (library-ui--screen-facts library-ui--now) nil)
      (library-ui--look-first)
      (library-ui--show searched search))))

;;;###autoload
(defun library-info-dispatch ()
  "Open the Library, Manuals, or GNU Info per `library-info-command'."
  (interactive)
  (call-interactively library-info-command))

(provide 'library-ui)
;;; library-ui.el ends here
