;;; library-ui-parts.el --- The page of a show, or of a course  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; `library-ui-parts' shows an item that is a folder of things to play as a
;; page (romacs-page.el): what to go on with, its seasons or folders, and the
;; episodes of one of them.  What is done and where each was left is in the
;; database and shows at once.  A worker reads what there is of them
;; (library-parts.el), and the seasons and episodes come with that.

;;; Code:

(require 'cl-lib)
(require 'romacs-menu-registry)
(require 'library)
(require 'library-parts)
(require 'library-ui-look)
(require 'romacs-desktop-view)
(require 'romacs-key-hint)
(require 'romacs-mode-menu)
(require 'romacs-page)
(require 'romacs-quantity)
(require 'romacs-truncate)

(defvar library-ui-parts--chosen (make-hash-table :test #'equal)
  "The group last chosen of each item, by id: else that of what is next shows.")

(defvar-local library-ui-parts--id nil "The id of the item this page is of.")
(defvar-local library-ui-parts--known nil "That item as last drawn.")
(defvar-local library-ui-parts--groups nil "Its parts, `library-parts-grouped'', once they are read.")
(defvar-local library-ui-parts--group nil "The group that shows, as last drawn.")
(defvar-local library-ui-parts--told nil "Why its parts are not known as they are now, or nil.")
(defvar-local library-ui-parts--next nil "The part to go on with, as last drawn, or nil while that is not known.")
(defvar-local library-ui-parts--plays nil "What plays of it, `library-playing'', as last drawn, or nil.")
(defvar-local library-ui-parts--columns nil "The columns a row had as last drawn (`romacs-page-row-columns').")
(defvar-local library-ui-parts--reading nil "The read under way, an object of its own, or nil.")
(defvar-local library-ui-parts--playing nil "What was last asked to be played from here, an object of its own.")
(defvar-local library-ui-parts--from nil "What it was opened from, (BUFFER . SIZE), SIZE its text's (`romacs-ui-zoom').")

(defun library-ui-parts-p (item)
  "Whether ITEM opens on a page of its parts: a folder of a type that does."
  (and (directory-name-p (plist-get item :path)) (plist-get (alist-get (plist-get item :type) library-types) :page)))

(defun library-ui-parts-noun (item)
  "What the parts of ITEM are called, as \"episodes\"."
  (concat (cadr (library-ui-parts--words item)) "s"))

;;;; What is on it

(defun library-ui-parts--words (item)
  "What the folders in ITEM, and what is in those, are called: one of each."
  (or (library-type-parts (plist-get item :type)) '("folder" "part")))

(defun library-ui-parts--done (names kept)
  "How many of NAMES are done, as KEPT, `library-parts-kept''s, has them."
  (seq-count (lambda (name) (car (gethash (car name) kept))) names))

(defun library-ui-parts--time (kept)
  "Where the part that KEPT, `library-ui-parts--kept-now''s, tells of was left,
else how long it is, or nil when it was never played.  Of one that plays it is
where that is, also at its start."
  (pcase-let ((`(,_ ,time ,duration ,_ ,plays) kept))
    (cond (plays (format "%s of %s" (library--clock time) (library--clock duration)))
          ((and time (> time 0)) (library-place-text (list :place `((time . ,time) (duration . ,duration)))))
          (duration (library--clock duration)))))

(defun library-ui-parts--titled (name item)
  "The title of NAME, `library-parts-named'', or its number where it says none."
  (pcase-let ((`(,_ ,number ,title) name))
    (if (equal title "") (format "%s %s" (capitalize (cadr (library-ui-parts--words item))) number) title)))

(defun library-ui-parts--about (item groups kept told)
  "The title of ITEM, and what there is of it: GROUPS, or else TOLD why not."
  (let* ((names (apply #'append (mapcar #'cdr groups))) (words (library-ui-parts--words item))
         (seasons (seq-count (lambda (group) (not (memq (car group) '(0 other)))) groups))
         (done (library-ui-parts--done names kept)))
    (romacs-page-section
     'about (plist-get item :title) 'chips
     (list (romacs-page-item
            'about
            (library-ui--muted
             (string-join
              (delq nil (list (and (plist-get item :year) (number-to-string (plist-get item :year)))
                              (and (cdr groups) (> seasons 0) (romacs-counted seasons (car words)))
                              (and groups (romacs-counted (length names) (cadr words)))
                              (and (> done 0) (if (= done (length names)) "all done" (format "%d done" done)))
                              (unless groups (or told "reading the folder…"))))
              " · "))
            :action nil))
     :main t)))

(defun library-ui-parts--next-name (part item groups)
  "What to call PART of ITEM, which has GROUPS, where no season is told.
Of a show of one season it is by its number alone."
  (let* ((group (seq-find (lambda (group) (assoc part (cdr group))) groups))
         (name (or (cdr (assoc part (cdr group))) (library-parts-named part)))
         (label (library-parts-label (if (and groups (null (cdr groups))) (cons nil (cdr name)) name) (eq (plist-get item :type) 'series)))
         (title (library-ui-parts--titled name item)))
    (cond ((null label) (if (cdr groups) (concat (library-parts-group-name (car group)) " · " title) title))
          ((equal (caddr name) "") label)
          (t (concat label "  " title)))))

(defconst library-ui-parts--mark-columns 3 "The columns the mark before a name takes.")

(defun library-ui-parts--marked (icon face)
  "What stands before a name, of one width: the ICON, a role or nil, in FACE."
  (romacs-truncate (if icon (library-ui--icon icon face) "") (1- library-ui-parts--mark-columns) ?\s))

(defun library-ui-parts--fitting (name face time columns)
  "NAME in FACE, cut to what of a line of COLUMNS its mark and TIME, a text or
nil, leave it."
  ;; Three part the time from it.
  (let* ((room (max 12 (- columns library-ui-parts--mark-columns (if time (+ 3 (string-width time)) 0))))
         (pixels (string-pixel-width (make-string room ?0))) (name (propertize name 'face face)) (cut (romacs-truncate-words name room)))
    ;; Bold may be wider than the columns say.
    (while (and (> room 12) (> (string-pixel-width cut) pixels))
      (setq room (1- room) cut (romacs-truncate-words name room)))
    cut))

(defun library-ui-parts--continue (part item groups kept columns)
  "What to go on with: PART of ITEM, or, while that is nil, what it will be.
GROUPS are the parts there are and KEPT what is known of them, and a row has
COLUMNS.  Which it is is asked again when it is opened, as it may have been
played on since."
  (let* ((facts (gethash part kept)) (time (library-ui-parts--time facts)) (name (and part (library-ui-parts--next-name part item groups)))
         (icon (library-ui-parts--marked 'library-current 'romacs-ui-accent)))
    (romacs-page-section
     'next (cond ((nth 4 facts) "Playing")
                 ((if part (and (equal part (caadar groups)) (zerop (or (cadr facts) 0))) (hash-table-empty-p kept)) "Start")
                 (t "Continue"))
     'rows
     (list (if part (romacs-page-item 'next (library-ui-parts--fitting name '(bold romacs-ui-accent) time columns) :action '(go-on)
                                      :note time :icon icon :help (concat "Play " name))
             (romacs-page-item 'next (library-ui--muted "Reading the folder…") :action '(go-on) :icon icon :help "Play"))))))

(defun library-ui-parts--group (group kept shown current)
  "GROUP, (NAME . PARTS), as a chip that says how far it is, marked if SHOWN.
How far is marked if it is the CURRENT one, which has what to go on with."
  (pcase-let* ((`(,id . ,parts) group) (name (library-parts-group-name id))
               (count (length parts)) (done (library-ui-parts--done parts kept)))
    (romacs-page-item id (if (and (integerp id) (> id 0)) (format "S%d" id) name)
                      :action (cons 'group id) :tone (and shown 'accent)
                      :note (cond ((= done count) (library-ui--icon 'library-done 'romacs-ui-success))
                                  ((> done 0) (propertize (format "%d/%d" done count) 'face (if current 'romacs-ui-accent 'romacs-ui-muted))))
                      :help (format "Show %s" name))))

(defun library-ui-parts--part (name item kept current digits columns)
  "NAME, (PART . `library-parts-named''), as a row, marked if done or CURRENT.
Its number takes DIGITS columns, and all of it COLUMNS at most."
  (pcase-let* ((`(,part ,_ ,number ,title) name) (facts (gethash part kept)) (done (car facts))
               (lead (if (or (= digits 0) (equal title "")) "" (concat (string-pad (or number "") digits nil t) "  ")))
               (whole (library-ui-parts--titled (cdr name) item)) (time (library-ui-parts--time facts)))
    (romacs-page-item part
                      (concat (library-ui--muted lead)
                              (library-ui-parts--fitting whole (if (and done (not current)) 'library-ui-muted 'default)
                                                         time (- columns (string-width lead))))
                      :action (cons 'play part) :note time :help (concat "Play " whole)
                      :icon (library-ui-parts--marked (cond (done 'library-done) (current 'library-current))
                                                      (if done 'romacs-ui-success 'romacs-ui-accent)))))

(defun library-ui-parts--digits (groups)
  "The columns the longest number in GROUPS takes, for the names in each to
begin at one place."
  (seq-max (cons 0 (mapcar (lambda (name) (length (caddr name))) (apply #'append (mapcar #'cdr groups))))))

(defun library-ui-parts--parts (group item kept next told digits columns)
  "The parts of ITEM in GROUP, (NAME . PARTS), or nil if there are none.
NEXT is the one to go on with, and NAME nil if there are no others.
Without any it is TOLD why, or that they are still to come.  A row has
COLUMNS, and its number DIGITS of them."
  (romacs-page-section 'parts (or (car group) (capitalize (library-ui-parts-noun item))) 'rows
                       (mapcar (lambda (name) (library-ui-parts--part name item kept (equal (car name) next) digits columns)) (cdr group))
                       :note (and (car group) (cdr group) (romacs-counted (length (cdr group)) (cadr (library-ui-parts--words item))))
                       :empty (or told t)))

(defun library-ui-parts--page (item groups kept next shown told columns)
  "The page of ITEM: GROUPS, `library-parts-grouped'', or nil while they are
still to come or as TOLD why.  KEPT is `library-ui-parts--kept-now''s, NEXT the part to
go on with and SHOWN the group that shows.  A row has COLUMNS."
  (let ((group (assoc shown groups)))
    (list (library-ui-parts--about item groups kept told)
          (when (or next (not told)) (library-ui-parts--continue next item groups kept columns))
          (when (cdr groups)
            (romacs-page-section 'groups (concat (capitalize (car (library-ui-parts--words item))) "s") 'chips
                                 (mapcar (lambda (each) (library-ui-parts--group each kept (eq each group) (assoc next (cdr each)))) groups)))
          (library-ui-parts--parts (cons (and (cdr groups) (library-parts-group-name shown)) (cdr group)) item kept next told
                                   (library-ui-parts--digits groups) columns))))

;;;; Drawing it

(defun library-ui-parts--kept (part)
  "What is kept of PART, (DONE TIME DURATION), or an error if the item is gone."
  (gethash part (library-parts-kept (library--item-or-lose library-ui-parts--id))))

(defun library-ui-parts--kept-now (item playing)
  "What is kept of the parts of ITEM, `library-parts-kept', but of the one PLAYING,
`library-playing''s, that it plays and where: (DONE TIME DURATION AGAIN PLAYS)."
  (let ((kept (library-parts-kept item)))
    (pcase playing
      (`(,part ,time ,duration ,_)
       (pcase-let ((`(,done ,_ ,_ ,again) (gethash part kept))) (puthash part (list done time duration again t) kept))))
    kept))

(defun library-ui-parts--in (part)
  "The group PART is in."
  (car (seq-find (lambda (group) (assoc part (cdr group))) library-ui-parts--groups)))

(defun library-ui-parts--shown ()
  "The group that shows: the one chosen, else the one that did, else that of
what is next."
  (seq-find (lambda (group) (assoc group library-ui-parts--groups))
            (list (gethash library-ui-parts--id library-ui-parts--chosen) library-ui-parts--group (library-ui-parts--in library-ui-parts--next))))

(defun library-ui-parts--draw ()
  "Draw the page as the Library now knows its item."
  (setq library-ui-parts--plays (library-playing library-ui-parts--id))
  (if-let* ((item (library-item library-ui-parts--id))) (library-ui-parts--draw-item item)
    (setq library-ui-parts--groups nil library-ui-parts--next nil library-ui-parts--told "no longer in the Library")
    (romacs-page-show (list (library-ui-parts--about (or library-ui-parts--known '(:title "Gone")) nil (make-hash-table) library-ui-parts--told))))
  (force-mode-line-update))

(defun library-ui-parts--draw-item (item)
  "Draw the page of ITEM."
  (let* ((playing library-ui-parts--plays) (kept (library-ui-parts--kept-now item playing))
         (left (library-part-left item)) (groups library-ui-parts--groups))
    ;; What was left is what is next, also before there is more to choose from,
    ;; and what plays, also once it is done.
    (setq library-ui-parts--next (or (car playing) (library-part-to-go-on item (if groups (library-parts-order groups) (and left (not (library-parts-finished-p (gethash left kept))) (list left)))
                                                        kept left))
          library-ui-parts--group (library-ui-parts--shown) library-ui-parts--known item library-ui-parts--columns (romacs-page-row-columns)
          mode-name (capitalize (library-ui-parts-noun item)))
    (romacs-page-show (library-ui-parts--page item groups kept library-ui-parts--next library-ui-parts--group (unless groups library-ui-parts--told)
                                              library-ui-parts--columns))))

(defun library-ui-parts--fit (&optional _)
  "Draw the page anew if its rows have another length now."
  (when (and (get-buffer-window nil t) (not (romacs-desktop-view-recipe)) (not (eql library-ui-parts--columns (romacs-page-row-columns))))
    (library-ui-parts--draw)))

(defun library-ui-parts--went-on (before)
  "Show where the item now is, if that is not the part BEFORE any more.
The group last chosen gives way when one of the two is in it."
  (unless (equal before library-ui-parts--next)
    (let ((name (romacs-page-selected-name)))
      (when (member (library-ui-parts--shown) (mapcar #'library-ui-parts--in (list before library-ui-parts--next)))
        (remhash library-ui-parts--id library-ui-parts--chosen)
        (setq library-ui-parts--group nil))
      (library-ui-parts--draw)
      (when (eq (car name) 'parts) (romacs-page-goto 'parts library-ui-parts--next)))))

(defun library-ui-parts--seen (window)
  "Draw the page as WINDOW shows it again, with what was played meanwhile."
  (when (and (eq (window-buffer window) (current-buffer)) (not (romacs-desktop-view-recipe)))
    (let ((before library-ui-parts--next))
      (library-save-all)
      (library-ui-parts--draw)
      (when before (library-ui-parts--went-on before)))))

(defun library-ui-parts--entered (window)
  "Have the page tell where what plays beside it now is, once WINDOW is selected."
  (when (and (eq window (selected-window)) (eq (window-buffer window) (current-buffer)) (library-playing library-ui-parts--id))
    (library-ui-parts--draw)))

(defun library-ui-parts--heard (id)
  "Have the page of the item ID, if a window shows it, tell where that now is.
Its rows and what is selected stay: it plays beside them."
  (when-let* ((buffer (library-ui-parts--live id)) ((get-buffer-window buffer t)))
    (with-current-buffer buffer (unless (romacs-desktop-view-recipe) (library-ui-parts--draw)))))

(add-hook 'library-left-functions #'library-ui-parts--heard)

(defun library-ui-parts--moved (id)
  "Have the page of the item ID, if a window shows it, tell where what plays is.
That is once it says nothing plays, or a time ten seconds or more from there."
  (when-let* ((buffer (library-ui-parts--live id)))
    (pcase-let ((`(,part ,time) (take 2 (library-playing id))) (`(,shown ,told) (take 2 (buffer-local-value 'library-ui-parts--plays buffer))))
      (when (or (null told) (and (equal part shown) (>= (abs (- (truncate time) (truncate told))) 10)))
        (library-ui-parts--heard id)))))

(add-hook 'library-playing-functions #'library-ui-parts--moved)

(defun library-ui-parts--read (&optional then)
  "Read what parts there are and show them, then call THEN if that went well."
  (when (library-item library-ui-parts--id)
    (let ((buffer (current-buffer)) (reading (setq library-ui-parts--reading (list library-ui-parts--id))))
      (library-parts-read
       library-ui-parts--id
       (lambda (parts why)
         ;; The buffer may be gone, be another thing now or have asked again.
         (when (and (buffer-live-p buffer) (eq reading (buffer-local-value 'library-ui-parts--reading buffer)))
           (with-current-buffer buffer
             (setq library-ui-parts--reading nil)
             (library-ui-parts--arrived parts why)
             (when (and then (null why)) (funcall then)))))))))

(defun library-ui-parts--arrived (parts why)
  "Show PARTS as they were read, or WHY they were not."
  (if why (message "Library: %s" why)
    (setq library-ui-parts--groups (library-parts-grouped (library-parts-all-named parts))))
  (setq library-ui-parts--told (or why (unless library-ui-parts--groups "Nothing here to play")))
  (library-ui-parts--draw))

;;;; Acting

(defun library-ui-parts--selected ()
  "The part selected, or an error."
  (pcase (romacs-page-selected-name)
    ((and `(next ,_) (guard library-ui-parts--next)) library-ui-parts--next)
    (`(parts ,(and (pred stringp) part)) part)
    (_ (user-error "No %s here" (cadr (library-ui-parts--words library-ui-parts--known))))))

(defun library-ui-parts--beside (window)
  "The window beside WINDOW that shows a player of the Library, or nil: the one
that plays this item, if there are more."
  (let ((id library-ui-parts--id) (players nil))
    (dolist (other (delq window (window-list (window-frame window))))
      (with-current-buffer (window-buffer other)
        (when (and library--item (derived-mode-p 'romacs-media-mode)) (push (cons (car library--item) other) players))))
    (cdr (or (assoc id players) (car players)))))

(defun library-ui-parts--play (&optional fields)
  "Play this item at FIELDS, a link's, or where to go on, for this window.
It comes beside a player there is on its frame, and else here, whatever is
selected then, unless this window shows the page no more."
  (let* ((buffer (current-buffer)) (window (selected-window)) (id library-ui-parts--id) (playing (setq library-ui-parts--playing (list id))))
    (library-open id fields
                  ;; For this page beside it to tell of it at once, but selected again.
                  (lambda (&rest _) (run-with-timer 0 nil #'library--tell-left id))
                  (lambda ()
                    (and (window-live-p window) (eq (window-buffer window) buffer)
                         (eq playing (buffer-local-value 'library-ui-parts--playing buffer))
                         (with-current-buffer buffer (or (library-ui-parts--beside window) window)))))))

(defun library-ui-parts-play (part)
  "Play PART, the one selected, from where it was left, and those after it.
Beside a player it plays there, and else in place of the page."
  (interactive (list (library-ui-parts--selected)) library-ui-parts-mode)
  (library-ui-parts--play (concat "filename=" (url-hexify-string (concat "./" part)))))

(defun library-ui-parts--choose (group)
  "Show the parts in GROUP, each selection staying in its section."
  (let ((name (romacs-page-selected-name)))
    (puthash library-ui-parts--id group library-ui-parts--chosen)
    (library-ui-parts--draw)
    (pcase (car name)
      ('groups (romacs-page-goto 'groups group))
      ('parts (let ((parts (mapcar #'car (cdr (assoc group library-ui-parts--groups)))))
                (romacs-page-goto 'parts (or (car (member library-ui-parts--next parts)) (car parts))))))
    (library-ui-parts--reach-groups)))

(defun library-ui-parts--reach-groups ()
  "Have the selected window show which group its parts are of, if it is past that."
  (when-let* ((at (text-property-any (point-min) (point-max) 'romacs-page-section 'groups)))
    (when (and (eq (window-buffer) (current-buffer)) (> (window-start) at)) (set-window-start nil at))))

(defun library-ui-parts--open (action)
  "Do ACTION, an item's of the page."
  (pcase action
    (`(play . ,part) (library-ui-parts-play part))
    (`(group . ,group) (library-ui-parts--choose group))
    ;; One that plays may be done by now, and is still what this is.
    ('(go-on) (pcase (library-playing library-ui-parts--id)
                (`(,part . ,_) (library-ui-parts-play part))
                (_ (library-ui-parts--play))))))

(defun library-ui-parts-next-group (n)
  "Show the season, or folder, N after the one that shows."
  (interactive "p" library-ui-parts-mode)
  (let* ((groups (mapcar #'car library-ui-parts--groups)) (at (+ n (or (seq-position groups (library-ui-parts--shown)) 0))))
    (unless (and (cdr groups) (<= 0 at (1- (length groups))))
      (user-error "No %s %s" (if (< n 0) "earlier" "later") (car (library-ui-parts--words library-ui-parts--known))))
    (library-ui-parts--choose (nth at groups))))

(defun library-ui-parts-previous-group (n)
  "Show the season, or folder, N before the one that shows."
  (interactive "p" library-ui-parts-mode)
  (library-ui-parts-next-group (- n)))

(defun library-ui-parts--mark (parts undo)
  "Note that PARTS are done or, to UNDO, are not, wherever they now play."
  ;; Saved after this, where one plays now would begin it again.
  (library-save-all)
  (library-part-done library-ui-parts--id parts undo)
  (library-ui-parts--draw))

(defun library-ui-parts--mark-to (part undo)
  "Note that all parts up to PART are done or, to UNDO, are not."
  (let* ((parts (library-parts-order library-ui-parts--groups)) (at (seq-position parts part)))
    (unless at (user-error "%s is no longer there" (file-name-nondirectory part)))
    (library-ui-parts--mark (take (1+ at) parts) undo)))

(defun library-ui-parts-done (part)
  "Note that PART, the one selected, is done, or if it is that it is not."
  (interactive (list (library-ui-parts--selected)) library-ui-parts-mode)
  (library-ui-parts--mark (list part) (car (library-ui-parts--kept part))))

(defun library-ui-parts-done-to-here (part &optional undo)
  "Note that all parts up to PART, the one selected, are done or, to UNDO, are not.
What those are the folder says: not while it is read."
  (interactive (list (library-ui-parts--selected) current-prefix-arg) library-ui-parts-mode)
  (cond (library-ui-parts--reading (user-error "The folder is still being read.  Nothing was marked"))
        (library-ui-parts--told (user-error "What is before this is not known: %s" library-ui-parts--told))
        (t (library-ui-parts--mark-to part undo))))

(defun library-ui-parts-quit (&optional kill)
  "Go back to what it was opened from, the results, which take the size the
text was given here.  With KILL, a prefix, this page goes."
  (interactive "P" library-ui-parts-mode)
  (pcase-let ((window (selected-window)) (size (romacs-ui-zoom)) (`(,buffer . ,opened) library-ui-parts--from))
    (quit-window kill)
    ;; A window split off the one it was opened in never showed them.
    (when (and (buffer-live-p buffer) (eq window (selected-window)) (not (eq (window-buffer) buffer)))
      (switch-to-buffer buffer nil t))
    (when (and buffer (eq (window-buffer) buffer) (/= size opened))
      (with-current-buffer buffer (text-scale-set size)))))

(defun library-ui-parts-refresh ()
  "Look again at what there is."
  (interactive nil library-ui-parts-mode)
  ;; What tells it that a window shows it may have been stopped.
  (when (get-buffer-window nil t) (romacs-desktop-view-claim))
  (unless (romacs-desktop-view-refill)
    (library-ui-parts--draw)
    (library-ui-parts--read)))

;;;; The mode

(defvar-keymap library-ui-parts-mode-map
  :doc "Keys of the page of a show; `romacs-page-mode' has those that move."
  :parent special-mode-map
  "]" #'library-ui-parts-next-group
  "[" #'library-ui-parts-previous-group
  "d" #'library-ui-parts-done
  "D" #'library-ui-parts-done-to-here
  "g" #'library-ui-parts-refresh
  "q" #'library-ui-parts-quit
  "?" #'romacs-mode-menu)

(romacs-mode-menu-annotate-default library-ui-parts-mode-map
  :description "Episodes and parts"
  :exit-key "C-g"
  :group "Parts"
  library-ui-parts-next-group "Next season or folder"
  library-ui-parts-previous-group "Previous season or folder"
  library-ui-parts-done "Done or not"
  library-ui-parts-done-to-here "Done up to here"
  library-ui-parts-refresh "Look again"
  library-ui-parts-quit "Back")

(romacs-mode-menu-register-default 'library-ui-parts-mode 'library-ui-parts-mode-map)

(defun library-ui-parts--header ()
  "The header line: the keys to know."
  (romacs-key-hints-after
   " " `(,@(unless (romacs-desktop-view-recipe) '((romacs-page-open . "play")))
         ,@(and (cdr library-ui-parts--groups)
                `(((library-ui-parts-previous-group library-ui-parts-next-group) . ,(car (library-ui-parts--words library-ui-parts--known)))))
         ;; The last, as the one to do without in half a frame.
         (library-ui-parts-done . "done") (library-ui-parts-done-to-here . "to here") (library-ui-parts-quit . "back"))
   'library-ui-muted))

(define-derived-mode library-ui-parts-mode special-mode "Parts"
  "The page of an item of the Library that has episodes, lessons or chapters.
\\{library-ui-parts-mode-map}"
  :interactive nil
  (setq-local desktop-save-buffer #'romacs-desktop-view-save
              romacs-page-open-function #'library-ui-parts--open
              romacs-page-draw-function #'library-ui-parts--draw
              revert-buffer-function (lambda (&rest _) (library-ui-parts-refresh))
              header-line-format '((:eval (library-ui-parts--header))))
  (romacs-set-page-default 96)
  (romacs-page-mode)
  (add-hook 'window-buffer-change-functions #'library-ui-parts--seen nil t)
  (add-hook 'window-selection-change-functions #'library-ui-parts--entered nil t)
  (add-hook 'window-size-change-functions #'library-ui-parts--fit nil t))

;;;; Across a restart

(defun library-ui-parts--recipe ()
  "What a restart keeps of the page: (ID GROUP . SELECTED), GROUP the one chosen
or nil (`library-parts-group') and SELECTED what names the item selected."
  (cons library-ui-parts--id (cons (gethash library-ui-parts--id library-ui-parts--chosen) (romacs-page-selected-name))))

(defun library-ui-parts--fill (id how)
  "Show the page of the item ID again as HOW has it, `library-ui-parts--recipe''s."
  (pcase-let ((`(,group . ,name) how))
    (setq library-ui-parts--id id)
    (when group (puthash id group library-ui-parts--chosen))
    (library-ui-parts--draw)
    (let ((places (romacs-page-places)))
      (library-ui-parts--read
       (lambda ()
         (when name (apply #'romacs-page-goto-from places name))
         (romacs-desktop-view-settle))))))

(romacs-desktop-view-define 'library-ui-parts-mode
  :save #'library-ui-parts--recipe :fill #'library-ui-parts--fill :refresh #'library-ui-parts-refresh)

(defun library-ui-parts--live (id)
  "The buffer of the page of the item ID, or nil.
One that a restart brought back knows it by its recipe until it is shown."
  (seq-find (lambda (buffer)
              (and (eq (buffer-local-value 'major-mode buffer) 'library-ui-parts-mode)
                   (equal id (or (buffer-local-value 'library-ui-parts--id buffer)
                                 (car (with-current-buffer buffer (romacs-desktop-view-recipe)))))))
            (buffer-list)))

(defun library-ui-parts--buffer (item)
  "The buffer of the page of ITEM, a new one if there is none."
  (or (library-ui-parts--live (plist-get item :id))
      (with-current-buffer (generate-new-buffer (format "*Library: %s*" (plist-get item :title)))
        (library-ui-parts-mode)
        (current-buffer))))

(defun library-ui-parts--open-anew (id from)
  "Have this page be of the item ID as it is opened FROM (BUFFER . SIZE).
What was asked for when it was open before is given up."
  (pcase (romacs-desktop-view-recipe) (`(,_ ,(and group (pred identity)) . ,_) (puthash id group library-ui-parts--chosen)))
  (romacs-desktop-view-claim)
  (romacs-desktop-view-settle)
  (setq library-ui-parts--id id library-ui-parts--group nil library-ui-parts--from from
        library-ui-parts--playing nil)
  ;; It is drawn once, after that.
  (unless (= (cdr from) (romacs-ui-zoom)) (let ((romacs-page-draw-function nil)) (text-scale-set (cdr from))))
  (library-ui-parts--draw))

(defun library-ui-parts (id)
  "Show the page of the item ID, a folder: its episodes, lessons or chapters.
What to go on with is selected, and its text is as large as here."
  (let ((item (library--item-or-lose id)) (from (cons (current-buffer) (romacs-ui-zoom))))
    (unless (directory-name-p (plist-get item :path)) (user-error "%s has no parts" (plist-get item :title)))
    (with-current-buffer (library-ui-parts--buffer item)
      (library-ui-parts--open-anew (plist-get item :id) from)
      (pop-to-buffer-same-window (current-buffer))
      (romacs-page-first)
      (library-ui-parts--read))))

(provide 'library-ui-parts)
;;; library-ui-parts.el ends here
