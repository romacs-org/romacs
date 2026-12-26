;;; library-ui.el --- The Romacs Library screen  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; `library-ui' shows the Library: Home (library-ui-home.el), or what a search
;; finds (library-ui-results.el) as it is typed (library-ui-search.el), and
;; more of the item selected (library-ui-preview.el).
;;
;; The screen is a list of a source's rows (romacs-list-rows.el).  Under a
;; search line, its head, are the rows of what it finds; Home is a head over
;; none.  What a screen shows is one record, `library-ui--screen'; what is
;; selected is the item, or the stop of Home, at point.  A command that takes an
;; item takes its id before it asks anything, and tells every screen what it
;; changed.
;;
;; A restart keeps what was searched and the id of the item selected
;; (romacs-desktop-view.el).  Until a window shows the screen it reads nothing,
;; and until that is drawn whatever draws it anew reads it by those.

;;; Code:

(require 'cl-lib)
(require 'library)
(require 'library-ui-home)
(require 'library-ui-look)
(require 'library-ui-parts)
(require 'library-ui-preview)
(require 'library-ui-results)
(require 'library-ui-search)
(require 'keymap-popup)
(require 'romacs-desktop-view)
(require 'romacs-key-hint)
(require 'romacs-list-rows)
(require 'romacs-manual)
(require 'romacs-mode-menu)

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
QUERY is TEXT parsed, SOURCE its rows and STORED how many there are, if that
is counted.  FACTS are Home's, read once until something changes.  AT is
where the cursor is in TEXT while that is typed.  PREVIEW is t to tell of the
selected item, `few' under a few results alone, or nil."
  results (text "") query source stored facts at (preview (and library-ui-preview 'few)))

(defvar-local library-ui--now nil "What this screen shows, a `library-ui--screen'.")
(defvar-local library-ui--headed nil
  "How long the head over the results is, and what it was drawn of last; or nil.")
(defvar-local library-ui--told nil "What the preview was drawn of last, or nil for nothing.")
(defvar-local library-ui--telling nil "Whether the preview shows.")
(defvar-local library-ui--typed-over nil
  "What it is typed over (`library-ui--recipe'), while a search is typed.")

(defun library-ui--results-p ()
  "Whether the screen shows what a search finds, and not Home."
  (library-ui--screen-results library-ui--now))

(defun library-ui--facts ()
  "Home's facts."
  (with-memoization (library-ui--screen-facts library-ui--now) (library-ui-home-read)))

(defun library-ui--empty-p ()
  "Whether the Library has no item."
  (= (plist-get (library-ui--facts) :total) 0))

(defun library-ui--places ()
  "Where each window is, for `library-ui--draw' to put it back."
  (if (library-ui--results-p) (romacs-list-rows-spots) (library-ui-home-places)))

(defun library-ui--draw (&optional places)
  "Draw the screen, its windows at PLACES or, without any, at the start.
What a restart brought back is kept until then, and while a search is typed."
  (if (library-ui--results-p) (library-ui--draw-results places) (library-ui--draw-home places))
  (unless library-ui--typed-over (romacs-desktop-view-settle))
  (force-mode-line-update))

(defvar-local library-ui--uneven nil "Whether what is shown was drawn for uneven windows.")

(defun library-ui--draw-home (places)
  "Draw Home, its windows at PLACES, or on the card of an item, its id."
  (library-ui--tell nil)
  (library-ui-search-counted nil (library-ui-width) "")
  (romacs-list-rows-show (romacs-rows-sequence []))
  (romacs-list-rows-frame
   'head (library-ui-home-text (library-ui--facts) (library-ui-width) (library-ui-height)
                               (setq library-ui--uneven (library-ui-uneven-p))))
  (library-ui-home-index)
  (library-ui-home-first-card)
  (dolist (window (romacs-list-windows (current-buffer))) (set-window-point window (point)))
  (if (stringp places) (library-ui-home-select places) (library-ui-home-go-back places))
  (library-ui--sync))

(defun library-ui--draw-results (places)
  "Draw what the search finds now, its windows at PLACES."
  (library-ui-home-leave)
  (cl-symbol-macrolet ((query (library-ui--screen-query library-ui--now))
                       (source (library-ui--screen-source library-ui--now)))
    ;; None while it fails: what the query says is not what the rows before are of.
    (setf source nil
          query (library-query (library-ui--screen-text library-ui--now))
          source (library-ui-results-source query)
          (library-ui--screen-stored library-ui--now) (library-count-stored query))
    (setq library-ui--headed nil)
    (romacs-list-rows-show source nil places)
    ;; No row was found yet, or the list would have said how many.
    (unless library-ui--headed (library-ui--draw-head nil))))

(defun library-ui--draw-head (held)
  "Draw the search over its results, HELD of them (`romacs-list-rows-held')."
  (pcase-let* (((cl-struct library-ui--screen text query stored at) library-ui--now)
               (head (list text query (library-ui-width) at
                           (if (romacs-list-rows-dim-p) "searching…"
                             (library-ui-results-count stored held))
                           (setq library-ui--uneven (and (library-ui-uneven-p) t)))))
    (unless (equal head (cdr library-ui--headed))
      (let ((drawn (apply #'library-ui-search-head head)))
        (setq library-ui--headed (cons (length drawn) head))
        (romacs-list-rows-frame 'head drawn)
        (library-ui-search-counted (nth 4 head) (nth 2 head) text)))))

(defun library-ui--held ()
  "Count the results anew: the list has more of them, or others."
  (when (library-ui--results-p) (library-ui--draw-head (romacs-list-rows-held))))

(defun library-ui--show (results &optional text)
  "Show RESULTS of the search TEXT, or Home when nil, from the start."
  (romacs-desktop-view-claim)
  (setf (library-ui--screen-results library-ui--now) results
        (library-ui--screen-text library-ui--now) (or text ""))
  (library-ui--draw))

(defun library-ui--changed (&optional id)
  "Show on every screen what changed: the item ID alone, or anything."
  (dolist (buffer (buffer-list))
    (when (provided-mode-derived-p (buffer-local-value 'major-mode buffer) 'library-ui-mode)
      (with-current-buffer buffer (library-ui--update id)))))

(defun library-ui--update (id)
  "Show what changed (`library-ui--changed') on this screen."
  (unless (library-ui--refill)
    (pcase-let (((cl-struct library-ui--screen results text query source) library-ui--now))
      (setf (library-ui--screen-facts library-ui--now) nil)
      (if (not (and id results source (equal query (library-query text))))
          (library-ui--draw (library-ui--places))
        (setf (library-ui--screen-stored library-ui--now) (library-count-stored query))
        (romacs-rows-changed source (list id))))))

(defun library-ui--redraw (&optional anew)
  "Draw the screen in its windows as they are now, from facts read ANEW if so."
  (unless (library-ui--refill)
    (when anew (setf (library-ui--screen-facts library-ui--now) nil))
    (library-ui--draw (library-ui--places))))

;;;; What is selected

(defun library-ui--item ()
  "The item selected, or nil."
  (if (library-ui--results-p) (library-ui-results-item)
    (pcase (library-ui-home-stop) (`(card . ,id) (library-item id)))))

(defun library-ui--id ()
  "The id of the item selected, or an error."
  (or (plist-get (library-ui--item) :id)
      (user-error
       (cond ((eq romacs-list-pending t) "Still searching: no item is selected yet")
             ((romacs-list-pending-p) "Still looking for this window's item: none is selected yet")
             ("No item selected")))))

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
  (cond ((not (library-ui--results-p))
         (library-ui-home-settle)
         (library-ui-home-highlight))
        ((romacs-list-rows-dim-p) (library-ui--draw-head nil)))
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
             (lines (and few (library-ui--lines item (library-ui-width))))
             (room (and lines (library-ui--leave-room-p
                               (car held) (if alone (length lines) library-ui-preview-whole) window)))
             (under (and alone room lines))
             (over (and item fits (not under) (or asked room)
                        (library-ui--lines item columns t))))
        (romacs-list-rows-frame
         'foot (and under (concat "\n" (library-ui-preview-card under) "\n")))
        (if over (library-ui-preview-float over window) (library-ui-preview-hide))
        (setq library-ui--telling (and (or under over) t))))))

(defun library-ui--lines (item width &optional whole)
  "What to tell of ITEM on a card in a window WIDTH columns wide.
WHOLE is `library-ui-preview-lines''s."
  (and item (library-ui-preview-lines item (max 20 (- width 8))
                                      `(,@(and (directory-name-p (plist-get item :path)) '((library-ui-episodes . "episodes")))
                                        (library-ui-cite . "cite") (library-ui-done . "done")
                                        (library-ui-tag . "tag"))
                                      whole)))

;;;; Searching

(defun library-ui--typed (text at)
  "Show what TEXT finds, typed so far with the cursor AT its place in it."
  (let ((before (string-trim (library-ui--screen-text library-ui--now)))
        (search (string-trim text)))
    (setf (library-ui--screen-at library-ui--now) at)
    (cond ((or (romacs-desktop-view-recipe) (not (equal search before)))
           (setf (library-ui--screen-text library-ui--now) text)
           (setf (library-ui--screen-results library-ui--now) (not (string-empty-p search)))
           (library-ui--draw))
          ((library-ui--results-p)
           (setf (library-ui--screen-text library-ui--now) text
                 (library-ui--screen-query library-ui--now) (library-query text))
           (library-ui--held)))))

(defun library-ui--reach-search ()
  "Bring the selected window to its start if its search line is out of sight."
  (unless (library-ui-search-place (selected-window))
    (if (library-ui--results-p) (romacs-list-rows-show-first) (library-ui-first))))

(defun library-ui--placeholder ()
  "What the search line says while nothing is searched."
  (if (and (library-ui--results-p) (string-empty-p (library-ui--screen-text library-ui--now))) (library-ui--muted "All")
    (library-ui-home--example (library-ui--facts))))

(defun library-ui-filter (&optional text)
  "Search the Library, from TEXT or what is searched now: what is found
shows as it is typed, in the place of the search line.
Quitting, or searching for the same again, shows what was shown, each window
where it was, with what changed in the Library since."
  (interactive nil library-ui-mode)
  (library-ui--read-back)
  (let ((screen (current-buffer)) (before (library-ui--copy library-ui--now))
        (places (library-ui--places)) (outer library-ui--typed-over) (done nil))
    (cl-flet ((there (function)
                (lambda (&rest arguments)
                  (when (buffer-live-p screen) (with-current-buffer screen (apply function arguments))))))
      (unwind-protect
          (progn
            (setq library-ui--typed-over (romacs-desktop-view-current))
            (library-ui--reach-search)
            (let ((text (string-trim
                         (library-ui-search-read (or text (library-ui--screen-text before))
                                                 (there #'library-ui--typed) (there #'library-ui--placeholder)))))
              (unless (equal text (string-trim (library-ui--screen-text before))) (setq done text))))
        ;; Within another search of this screen, that is still being typed.
        (funcall (there (lambda () (setq library-ui--typed-over outer))))
        (unless done (funcall (there #'library-ui--back) before places)))
      (when done (funcall (there #'library-ui--typed) done nil)))))

(defun library-ui--back (before places)
  "Show BEFORE, a `library-ui--screen', again, the windows at PLACES; or what
a restart brought back, if that is still to be shown."
  (unless (library-ui--refill)
    (setf (library-ui--screen-facts before) (library-ui--screen-facts library-ui--now)
          library-ui--now before)
    (library-ui--draw places)))

(defun library-ui-home ()
  "Show the Library's Home."
  (interactive nil library-ui-mode)
  (library-ui--show nil))

;;;; Moving

(defun library-ui-down (n)
  "Move N rows down, or lines of what Home shows."
  (interactive "p" library-ui-mode)
  (if (library-ui--results-p) (library-ui--next-row n) (library-ui-home-move n 0)))

(defun library-ui--next-row (n)
  "Move N rows down, which need not be text yet."
  (romacs-list-rows-reach (max n 0))
  (romacs-list-next n))

(defun library-ui-up (n)
  "Move N rows up, or lines of what Home shows."
  (interactive "p" library-ui-mode)
  (library-ui-down (- n)))

(defun library-ui-right (n)
  "Move over N things to the right on Home."
  (interactive "p" library-ui-mode)
  (unless (library-ui--results-p) (library-ui-home-move 0 n)))

(defun library-ui-left (n)
  "Move over N things to the left on Home."
  (interactive "p" library-ui-mode)
  (library-ui-right (- n)))

(defun library-ui-next (n)
  "Move N rows on, or over N things on Home, after its last to the first."
  (interactive "p" library-ui-mode)
  (if (library-ui--results-p) (library-ui--next-row n) (library-ui-home-step n)))

(defun library-ui-previous (n)
  "Move N rows, or things on Home, back."
  (interactive "p" library-ui-mode)
  (library-ui-next (- n)))

(defun library-ui-first ()
  "Move to the first row, or the first thing on Home."
  (interactive nil library-ui-mode)
  (if (library-ui--results-p) (romacs-list-rows-first)
    (library-ui-home-goto 0)
    (set-window-start nil (point-min))))

(defun library-ui-last ()
  "Move to the last row, or the last thing on Home."
  (interactive nil library-ui-mode)
  (if (library-ui--results-p) (romacs-list-rows-last) (library-ui-home-goto nil)))

;;;; Acting

(defun library-ui--open-stop (stop)
  "Open what STOP names, or show what it finds."
  (pcase stop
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
  "Open the item selected where it was left, or what is selected on Home."
  (interactive nil library-ui-mode)
  (if-let* ((stop (get-text-property (point) 'library-ui-stop)))
      (library-ui--open-stop stop)
    (library-open (library-ui--id))))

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
  "List the episodes, lessons or chapters of the item ID, the one selected."
  (interactive (list (library-ui--id)) library-ui-mode)
  (library-ui-parts id))

(defun library-ui-cite (id)
  "Copy a link to the item ID, the one selected."
  (interactive (list (library-ui--id)) library-ui-mode)
  (let ((link (library-link id)))
    (kill-new link)
    (message "Copied %s" link)))

(defun library-ui-done (id &optional undo)
  "Note that the item ID, the one selected, is done or, to UNDO that, is not."
  (interactive (list (library-ui--id) current-prefix-arg) library-ui-mode)
  (library-done id undo)
  (library-ui--changed id))

(defun library-ui-tag (id add remove)
  "Tag the item ID, the one selected, with ADD, and no more with REMOVE.
Only tags given by hand can go, and it asks for those if there are any."
  (interactive (let* ((id (library-ui--id)) (own (library-own-tags id)))
                 (list id (split-string (read-string "Add tags (space-separated): ") nil t)
                       (and own (split-string (read-string (format "Remove tags (of %s): " (string-join own " "))) nil t))))
               library-ui-mode)
  (library-tag id add remove)
  (library-ui--changed id))

(defun library-ui-add (path title &optional type)
  "Add PATH, a file, a folder, a URL or a name, called TITLE and of TYPE."
  (interactive (list (read-string "File, folder, or URL: ") (read-string "Title: ")
                     (let ((type (completing-read "Type (optional): "
                                                  (mapcar (lambda (type) (symbol-name (car type)))
                                                          library-types))))
                       (unless (string-empty-p type) (intern type))))
               library-ui-mode)
  (library-add (if (string-match-p "\\`[[:alpha:]][[:alnum:]+.-]*:" path) path
                 (expand-file-name path))
               title :type type)
  (library-ui--changed))

(defun library-ui-refresh ()
  "Look for what is new in `library-sources', in the background."
  (interactive nil library-ui-mode)
  (library-ui--read-back)
  (unless (romacs-desktop-view-unseen-p)
    (library-refresh)
    (unless (library-ui--results-p) (library-ui--redraw))
    (message "Looking for what is new...")))

;;;; The mode

(defvar-keymap library-ui-mode-map
  :doc "Keys of the Library screen."
  :parent romacs-list-rows-mode-map
  "n" #'library-ui-down
  "p" #'library-ui-up
  "<remap> <next-line>" #'library-ui-down
  "<remap> <previous-line>" #'library-ui-up
  "<remap> <forward-char>" #'library-ui-right
  "<remap> <right-char>" #'library-ui-right
  "<remap> <backward-char>" #'library-ui-left
  "<remap> <left-char>" #'library-ui-left
  "<remap> <beginning-of-buffer>" #'library-ui-first
  "<remap> <end-of-buffer>" #'library-ui-last
  "TAB" #'library-ui-next
  "<backtab>" #'library-ui-previous
  "RET" #'library-ui-open
  "<mouse-2>" #'library-ui-open-clicked
  "<follow-link>" 'mouse-face
  "/" #'library-ui-filter
  "^" #'library-ui-home
  "DEL" #'library-ui-home
  "v" #'library-ui-toggle-preview
  "e" #'library-ui-episodes
  "c" #'library-ui-cite
  "d" #'library-ui-done
  "t" #'library-ui-tag
  "a" #'library-ui-add
  "g" #'library-ui-refresh
  "?" #'romacs-mode-menu)

;; Pressed there, the mouse leaves point, what is selected, where it is.
(keymap-set library-ui-search-line-map "<mouse-1>" #'library-ui-open-clicked)

(keymap-popup-annotate library-ui-mode-map
  :description "Library"
  :exit-key "C-g"
  :group "Find & Browse"
  library-ui-filter "Filter & search"
  library-ui-open "Open item"
  library-ui-episodes "Episodes and parts"
  library-ui-home "Home view"
  library-ui-toggle-preview "Toggle preview"
  :group "Organize"
  library-ui-cite "Copy link"
  library-ui-done "Mark done"
  library-ui-tag "Edit tags"
  library-ui-add "Add item"
  :group "Session"
  library-ui-refresh "Refresh sources"
  quit-window "Quit")

(romacs-mode-menu-register 'library-ui-mode 'library-ui-mode-map)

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
  (cond ((romacs-desktop-view-recipe) '((library-ui-refresh . "refresh") (quit-window . "quit")))
        ((library-ui--results-p)
         `((library-ui-open . "open") (library-ui-filter . "search")
           (library-ui-home . "home") (library-ui-toggle-preview . ,(if library-ui--telling "hide preview" "preview"))
           (quit-window . "quit")))
        ((library-ui--empty-p)
         `((library-ui-open . "open") (library-ui-add . "add")
           ,@(unless (library-refreshing-p) '((library-ui-refresh . "refresh")))
           (quit-window . "quit")))
        (t '((library-ui-open . "open") (library-ui-filter . "search")
             (library-ui-refresh . "refresh") (quit-window . "quit")))))

(defun library-ui--header ()
  "The header line: the search once it is out of sight, and the keys to know,
which are the search's while that is typed."
  (let ((hints (or (library-ui-search-keys)
                   (romacs-key-hints-after " " (library-ui--keys) 'library-ui-muted))))
    (if-let* ((search (library-ui--header-search hints)))
        (concat " " search "  " hints)
      hints)))

(defun library-ui--selection-box (row window)
  "The box of ROW when selected in WINDOW, nil where a search is typed over
that: its keys are the search's."
  (unless (eq window (car library-ui-search-reading)) (library-ui-results-box row)))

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
      (library-ui--redraw))))

(defun library-ui--windows-changed (frame)
  "Leave nothing of a screen in FRAME's windows that show it no more, or are
closed."
  (dolist (buffer (seq-uniq (romacs-window-old-buffers frame)))
    (when (and (buffer-live-p buffer)
               (provided-mode-derived-p (buffer-local-value 'major-mode buffer) 'library-ui-mode))
      (with-current-buffer buffer (library-ui--unshown)))))

(defun library-ui--unshown ()
  "Leave nothing of this screen that its window, or any, shows no more."
  (library-ui-home-highlight)
  (cond ((not (get-buffer-window nil t)) (library-ui--tell nil))
        ((when-let* ((window (library-ui-preview-over))) (not (and (window-live-p window) (eq (window-buffer window) (current-buffer)))))
         (setq library-ui--told nil)
         (library-ui-preview-hide))))

(define-derived-mode library-ui-mode romacs-list-rows-mode "Library"
  "What there is to read, watch and hear, found and opened where it was left.
\\{library-ui-mode-map}"
  :interactive nil
  (setq-local line-spacing library-ui--spacing buffer-invisibility-spec '(t))
  (setq library-ui--now (library-ui--screen))
  (setq-local desktop-save-buffer #'romacs-desktop-view-save
              romacs-list-multiline t
              romacs-list-selection-box #'library-ui--selection-box
              romacs-list-rows-columns '(("Item" 1 nil))
              romacs-list-rows-limit library-ui-filter-limit
              romacs-list-rows-slice 10
              romacs-list-redraw-function #'library-ui--redraw
              romacs-list-shown-function (lambda () (library-ui--redraw t))
              romacs-list-empty-function #'library-ui--none
              romacs-list-filter-lighter-function #'ignore
              romacs-list-rows-filter-command #'library-ui-filter
              header-line-format '((:eval (library-ui--header))))
  (add-hook 'romacs-list-rows-held-hook #'library-ui--held nil t)
  (add-hook 'romacs-list-highlight-hook #'library-ui--sync nil t)
  (add-hook 'post-command-hook #'library-ui--sync nil t)
  (add-hook 'text-scale-mode-hook #'library-ui--redraw nil t)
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
the selected item's or nil.  While a search is typed, what it is typed over."
  (or library-ui--typed-over
      (if (library-ui--results-p)
          (cons (string-trim (library-ui--screen-text library-ui--now)) (plist-get (library-ui-results-item) :id))
        (cons nil (pcase (library-ui-home-stop) (`(card . ,id) id))))))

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

(defun library-ui--refill ()
  "Whether a restart brought this screen back and it is still to be shown,
which it is now if it waits for no window.  Not while a search is typed over it."
  (and (not library-ui--typed-over) (romacs-desktop-view-refill)))

(defun library-ui--read-back ()
  "`library-ui--refill', also for a window that has it already: what tells it
of that may have been stopped."
  (when (get-buffer-window nil t) (romacs-desktop-view-claim))
  (library-ui--refill))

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
