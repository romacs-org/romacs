;;; library.el --- What there is to open, and where it was left  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Opening an item, going on where it was left, and links to places in it.
;; library-store.el says what an item is, and has what is known of them.
;;
;; A place is a bookmark record.  What a buffer shows is asked with its
;; `bookmark-make-record-function' and shown again by the record's handler,
;; so a viewer that can be bookmarked resumes, and knows nothing of this.
;; In a record kept here, what begins with the item's path has a mark in
;; place of it (`library-scan-mark'), so an item that moved resumes.
;;
;; The session reads no disk an item is on before a worker has.

;;; Code:

(require 'cl-lib)
(require 'library-query)
(require 'bookmark)
(require 'isolate)
(require 'library-parts)
(require 'library-scan)
(require 'library-store)
(require 'romacs-truncate)
(require 'url-util)
(declare-function romacs-media-tell-again "romacs-media" ())
(declare-function org-link-make-string "ol" (link &optional description))

(defcustom library-save-interval 30
  "Seconds between saves of the places of items being read."
  :type 'natnum :group 'library)

(defcustom library-keep-visits t
  "Whether a document or a recording is an item once it is opened anywhere.
It is then listed and goes on where it was left.  Batch runs keep none."
  :type 'boolean :group 'library)

;;;; Places

(defvar-local library--item nil "(ID . PATH) of the item this buffer shows.")
(defvar-local library--saved nil "The place last saved from this buffer.")
(defvar-local library--playing nil
  "What the player here told last, (PART TIME DURATION AT), AT being when, or nil.")
(defvar-local library--begun nil
  "Whether what the player here plays is begun: `over' once it is done as well,
and nil if what the player tells next begins it.")
(defvar-local library--told nil "What the player here told and is not saved, (PLACE . AT), or nil.")
(defvar library--left nil
  "What is still to be saved, the oldest first: each a function that writes it
and its arguments.  It is empty but while another Romacs has the database
locked, so what this one saves is saved in its order.")
(defvar library--timer nil)

(defun library--told (record)
  "What the bookmark RECORD tells of a place, an alist.
When it was asked is no part of that, and a file's name is a whole one."
  (cl-loop for (field . value) in (seq-filter #'consp (cdr record))
           unless (memq field '(defaults last-modified))
           collect (cons field (if (and (eq field 'filename) (stringp value)) (expand-file-name value) value))))

(defun library--place (path)
  "Where the current buffer, which showed PATH, is in it, or nil if it left."
  (when-let* ((record (ignore-errors (bookmark-make-record)))
              (place (library-scan-swap (library--told record) path library-scan-mark)))
    ;; A page may have been left for another.  An item with no address, a
    ;; manual, is left when the file is not the one it was in before.
    (and (if (string-match-p "\\`/\\|://" path)
             (seq-some (lambda (cell) (and (stringp (cdr-safe cell)) (string-prefix-p library-scan-mark (cdr cell)))) place)
           (or (null library--saved) (equal (alist-get 'filename place) (alist-get 'filename library--saved))))
         place)))

(defun library--save-left ()
  "Save what is in `library--left', unless the database is still locked.
Return nil if something of it cannot be saved at all."
  (let ((fine t))
    (condition-case nil
        (while library--left
          ;; What is told that it is saved may save more.
          (let ((next (pop library--left)))
            (condition-case err (apply next)
              ((sqlite-locked-error quit) (push next library--left) (signal (car err) (cdr err)))
              (error (setq fine nil) (message "Library: %s" (error-message-string err))))))
      (sqlite-locked-error nil))
    fine))

(defun library--save-in-turn (function &rest arguments)
  "Save with FUNCTION and ARGUMENTS once all before that is saved.
Return nil if it cannot be saved."
  (setq library--left (append library--left (list (cons function arguments))))
  (library--save-left))

(defun library-save ()
  "Save the place of the item the current buffer shows, if it moved.
Where a player is, is what it told last, as of when it did."
  (pcase-let ((`(,id . ,path) library--item))
    (cond ((null id))
          ((derived-mode-p 'romacs-media-mode)
           (pcase library--told
             (`(,place . ,at) (when (library--save-in-turn #'library--write-place place at id) (setq library--told nil)))))
          (t (when-let* ((place (library--place path)) ((not (equal place library--saved))))
               (when (library--save-in-turn #'library--write-place place (library--now) id) (setq library--saved place)))))))

(defun library--leave ()
  "Save the place as its buffer goes, which nothing here keeps from going."
  (with-demoted-errors "Library: %S" (library-save)))

(defun library-save-all ()
  "Save the place of every item being read."
  (library--save-left)
  (dolist (buffer (buffer-list))
    (when (buffer-local-value 'library--item buffer) (with-current-buffer buffer (library--leave)))))

(defun library--write-opened (id at)
  "Save that the item ID, now kept, was opened AT a time."
  (library--do "UPDATE items SET opened = CASE WHEN opened BETWEEN ?1 AND ?2 THEN opened ELSE ?1 END, digest = ifnull(digest, '') WHERE id = ?3"
               at (1+ (float-time)) id))

(defun library--track (id path)
  "Keep the place of the item ID at PATH, which the current buffer shows."
  (unless (equal library--item (cons id path))
    ;; Where it opens is no place to keep.
    (setq library--item (cons id path) library--saved nil library--saved (library--place path)
          library--playing nil library--told nil))
  ;; The user started it, also if it plays.
  (setq library--begun nil)
  (library--save-in-turn #'library--write-opened id (library--now))
  (add-hook 'kill-buffer-hook #'library--closed -90 t)
  (add-hook 'romacs-media-report-functions #'library--reported nil t)
  (add-hook 'kill-emacs-hook #'library-save-all)
  (unless library--timer
    (setq library--timer (run-with-timer library-save-interval library-save-interval #'library-save-all))))

(defun library--closed ()
  "Save the place as its buffer goes, and tell that a player here plays no more."
  (library--leave)
  (when library--playing
    (setq library--playing nil library--begun nil)
    (library--tell-left (car library--item))))

(defvar library-playing-functions nil
  "Functions told the id of an item whenever a player says where in it it is
(`library-playing').  That is several times a second.")

(defun library--reported (time duration how)
  "Keep what the player here says: it is at TIME of DURATION, and HOW, as
`romacs-media-report-functions' have it.  Without a TIME it plays no more.
All that is known of what plays comes by here: where that is, that it began,
which is what is told of it first, and that it is over (`library-part-over-p')."
  (if (null time) (library--closed)
    (when-let* ((place (library--place (cdr library--item))))
      (let ((at (library--now)) (part (library--player-part place)) (id (car library--item))
            (begins (or (eq how 'first) (null library--begun))) (before (nth 1 library--playing)))
        (when begins (library--leave))
        (setq library--playing (list part time duration at) library--told (cons place at))
        (cond (begins (setq library--begun t library--told nil)
                      (library--save-in-turn #'library--write-place place at id 'begun))
              ((and part (eq library--begun t) (library-part-over-p before time duration (eq how 'paused)))
               (setq library--begun 'over)
               (library--save-in-turn #'library-part-done id (list part) nil at)))
        (with-demoted-errors "Library: %S" (run-hook-with-args 'library-playing-functions id))))))

(defun library-playing (id)
  "What plays of the item ID, as its player told last: (PART TIME DURATION AT).
Of more players it is what was told last, and nil if there is none."
  (let ((told nil))
    (dolist (buffer (buffer-list) told)
      (let ((playing (buffer-local-value 'library--playing buffer)))
        (when (and playing (equal id (car (buffer-local-value 'library--item buffer))) (or (null told) (> (nth 3 playing) (nth 3 told))))
          (setq told playing))))))

(defun library--clock (seconds)
  "SECONDS as 14:30 or 1:02:03."
  (let ((s (truncate seconds)))
    (if (< s 3600) (format "%d:%02d" (/ s 60) (% s 60)) (format "%d:%02d:%02d" (/ s 3600) (/ (% s 3600) 60) (% s 60)))))

(defun library-place-text (item)
  "Where ITEM was left, to read, or nil.
As \"p. 312\", \"14:30 of 52:00\" or, of many parts, \"S1 E4 · 14:30\"."
  (let-alist (plist-get item :place)
    (cond ((integerp .page) (format "p. %d" .page))
          (.info-node .info-node)
          (t (let ((part (library-part-text item))
                   (clock (and (numberp .time) (> .time 0) (library--clock .time))))
               (cond ((and part clock) (concat part " · " clock))
                     ((and clock (numberp .duration)) (format "%s of %s" clock (library--clock .duration)))
                     (t (or part clock))))))))

(defun library-progress (item)
  "How much of ITEM is behind where it was left, 0.0 to 1.0, or nil if not known.
Of an item of many files each counts the same."
  (let-alist (plist-get item :place)
    (cond ((and (integerp .page) (integerp .pages) (> .pages 0)) (min 1.0 (/ (float .page) .pages)))
          ((and (numberp .time) (> .time 0) (numberp .duration) (> .duration 0))
           (min 1.0 (/ (+ (or .part 0) (/ (float .time) .duration)) (or .parts-count 1)))))))

;;;; Opening

(cl-defstruct (library--request (:constructor library--request
                                              (id fields then wanted &aux (quiet inhibit-interaction))))
  "An item asked for: its ID, a link's FIELDS or nil, and THEN, called once.
WANTED, if a function, says before it is shown whether it still is to be, or
in which window.  QUIET preserves the caller's ban on prompts.
It is DONE when it is told, with the BUFFER that shows it or nil."
  id fields then wanted done buffer quiet)

(defvar library--awaited nil "The `library--request' made last.")
(defvar library--opening nil "Whether the Library itself opens what is visited.")

(defun library--awaited-p (request)
  "Whether REQUEST is the one made last and is not done."
  (and (eq request library--awaited) (not (library--request-done request))))

(defun library--finish (request buffer &optional error)
  "REQUEST is done: tell it, once, that BUFFER shows its item or nil and ERROR.
What it calls may open another or fail, and stops nothing here."
  (unless (library--request-done request)
    (setf (library--request-done request) t (library--request-buffer request) buffer)
    (when (library--request-then request)
      (condition-case err (funcall (library--request-then request) buffer error)
        ((error quit) (message "Library: %s" (error-message-string err)))))))

(defmacro library--going-on (request &rest body)
  "Evaluate BODY for REQUEST if it is awaited; if that fails REQUEST is done."
  (declare (indent 1) (debug t))
  `(when (library--awaited-p ,request)
     (condition-case err
         ;; The worker answers after the call that asked has returned.
         (let ((inhibit-interaction (or inhibit-interaction (library--request-quiet ,request)))) ,@body)
       ((error quit)
        (let ((why (if (eq (car err) 'inhibited-interaction) "Opening this item needs a prompt.  Ask the user to open it"
                     (error-message-string err))))
          (when (library--awaited-p ,request) (message "Cannot open it: %s" why))
          (library--finish ,request nil why))))))

(defun library--default-place (path)
  "Where to begin PATH, in which there is nothing to play."
  (cond ((string-match-p "\\`https?://" path) `((location . ,path) (handler . romacs-browser-bookmark-jump)))
        ;; A folder with nothing to play is shown as one.
        (t `((filename . ,path)))))

(defun library--linked-part (fields path parts)
  "The one of PARTS of the item at PATH that a link's FIELDS name, or nil."
  (car (member (library-part-named (alist-get "filename" (reverse fields) nil nil #'equal) path) parts)))

(defun library--linked-time (fields)
  "The seconds a link's FIELDS name, or nil."
  (when-let* ((time (alist-get "time" (reverse fields) nil nil #'equal)) ((string-match-p "\\`[0-9]+\\(?:\\.[0-9]*\\)?\\'" time)))
    (string-to-number time)))

(defun library--part-place (item part time parts)
  "Where to play PART of ITEM from TIME on, and after it the others of PARTS.
What is beside a film is no more of it."
  (let ((path (plist-get item :path)))
    `((parts . ,(mapcar (lambda (part) (concat path part)) (if (eq (plist-get item :type) 'film) (list part) parts)))
      (filename . ,(concat path part)) (time . ,time) (handler . romacs-media-bookmark-jump))))

(defun library--display (buffer request)
  "Show BUFFER, of REQUEST.  If its viewer opened another item, that stays."
  (unless (library--awaited-p request) (setq buffer (library--request-buffer library--awaited)))
  (when (buffer-live-p buffer) (pop-to-buffer-same-window buffer)))

(defun library--jump (request path place)
  "Show the item at PATH at PLACE for REQUEST, or refuse if nothing can.
`bookmark-jump' stays in the current buffer, silently, for a missing file."
  (let ((file (alist-get 'filename place)))
    (unless (or (alist-get 'handler place)
                (and (file-name-absolute-p path) (stringp file) (file-name-absolute-p file) (file-readable-p file)))
      (user-error "%s has no file or viewer to open" path)))
  (let ((library--opening t)) (bookmark-jump (cons path place) (lambda (buffer) (library--display buffer request)))))

(defun library--live (id path &optional parts)
  "The buffer that has the item ID, at PATH, open and is still in it, or nil.
Of an item that has PARTS it is in one of them."
  (seq-find (lambda (buffer)
              (when-let* (((equal (buffer-local-value 'library--item buffer) (cons id path)))
                          (place (with-current-buffer buffer (library--place path))))
                (or (null parts) (member (string-remove-prefix library-scan-mark (alist-get 'filename place "")) parts))))
            (buffer-list)))

(defun library--show-wanted (request parts)
  "Show what REQUEST asks for if it still is to be, and where (`library--show')."
  (let ((where (or (null (library--request-wanted request)) (funcall (library--request-wanted request)))))
    (if (null where) (library--finish request nil "Cancelled")
      (with-selected-window (if (window-live-p where) where (selected-window))
        (library--show request (library-parts-in-order parts))))))

(defun library--ended-p (buffer)
  "Whether BUFFER, a player, told last that it is at the end."
  (pcase (buffer-local-value 'library--playing buffer)
    (`(,_ ,time ,duration ,_) (> time (* 0.98 duration)))))

(defun library--show-part (request item fields parts)
  "Show what REQUEST asks for of ITEM: the one of PARTS that FIELDS name, at
their time, else where to go on, where that was left.
One that plays now goes on playing."
  (pcase-let* (((map :id :path) item) (asked (library--linked-part fields path parts)) (kept (library-parts-kept item))
               (part (or asked (library-part-to-go-on item parts kept (library-part-left item))))
               (time (and asked (library--linked-time fields))) (live (library--live id path (list part)))
               (place (library--part-place item part (or time (cadr (gethash part kept)) 0) parts)))
    (if (and live (null time) (not (library--ended-p live))) (library--display live request)
      (library--say-opening item place)
      (library--jump request path place))))

(defun library--show-whole (request item fields)
  "Show what REQUEST asks for of ITEM: where FIELDS say, else where it was left,
or its start."
  (pcase-let* (((map :id :path :place) item) (live (and (null fields) (library--live id path)))
               ;; What a folder was left in is there no more: it has no parts.
               (place (if (and place (not (directory-name-p path))) place (library--default-place path))))
    (unless live (library--say-opening item nil))
    (cond (live (library--display live request))
          ((alist-get 'handler place) (library--jump request path (library--with-fields place fields path)))
          (t (library--jump request path place)
             ;; Only the viewer can say how one never left anywhere goes to a place.
             (when (and fields (library--awaited-p request))
               (library--jump request path (library--with-fields (append (library-scan-swap (library--place path) library-scan-mark path) place)
                                                                 fields path)))))))

(defun library--show (request parts)
  "Show what REQUEST asks for, PARTS being what there is in it to play."
  ;; What plays now is where it is, not where it was last saved.
  (library-save-all)
  (let* ((item (library--item-or-lose (library--request-id request))) (id (plist-get item :id)) (path (plist-get item :path))
         (fields (library--read-fields (or (library--request-fields request) ""))) (before (window-buffer)))
    (if parts (library--show-part request item fields parts) (library--show-whole request item fields))
    ;; A viewer may wait, and another item be asked for.
    (when (library--awaited-p request)
      (library--track id path)
      (library--close-replaced before)
      (library--finish request (current-buffer)))))

(defun library--close-replaced (buffer)
  "Close BUFFER, which a window showed until now, if it is a player that no
window shows any more: it would play on, unseen, and have its parts be done."
  (when (and (buffer-live-p buffer) (not (eq buffer (current-buffer))) (not (get-buffer-window buffer t))
             (buffer-local-value 'library--item buffer) (with-current-buffer buffer (derived-mode-p 'romacs-media-mode)))
    (kill-buffer buffer)))

(defun library-open-cancel (&optional then)
  "Have the item asked for and not yet shown not be shown.
Of the one opened with THEN alone, unless nil.  Its THEN is called."
  (when (and library--awaited (or (null then) (eq then (library--request-then library--awaited))))
    (library--finish library--awaited nil "Cancelled")))

;;;###autoload
(defun library-open (id-or-path &optional fields then wanted)
  "Open the item ID-OR-PATH where it was left, or where a link's FIELDS say.
Of many parts it goes on with `library-part-to-go-on'.  A link's time is that
of the part it names, and without one that is there it is none.
A worker reads it first, so a disk that sleeps or is gone keeps nothing
waiting, and this returns at once.  THEN, if a function, is called once,
with the buffer that shows it, or nil and why not, a string.  WANTED, if a
function, is asked before it is shown whether it still is to be: nil if not,
or the window to show it in, which is not selected, or t for the selected one."
  (library--save-left)
  (let ((last library--awaited) (request (library--request id-or-path fields then wanted)))
    ;; The last is told when this one is in its place: it may open another.
    (setq library--awaited request)
    (when last (library--finish last nil "Cancelled"))
    (library--probe request)
    nil))

(defun library--say-opening (item place)
  "Say that ITEM is being opened, and at which episode if PLACE names one."
  (let* ((part (library-part-left (list :path (plist-get item :path) :place place)))
         (label (and part (library-parts-label (library-parts-named part) (eq (plist-get item :type) 'series)))))
    (message "Opening %s…" (romacs-mask-url-passwords
                            (string-join (delq nil (list (plist-get item :title) label)) " ")))))

(defun library--probe (request)
  "Read what REQUEST asks for where it is now, then show it."
  (library--going-on request
    (pcase-let* ((item (library--item-or-lose (library--request-id request))) ((map :id :path) item))
      ;; Asked for by its path it may be elsewhere by the next look.
      (setf (library--request-id request) id)
      (if (not (file-name-absolute-p path)) (library--show-wanted request nil)
        ;; Where one goes on without fields is known once its parts are.
        (unless (library--live id path) (library--say-opening item nil))
        (let ((job (isolate-spawn 'library-scan-probe path (library--extensions) (library--folders) :require '(library-scan))) (read (library--read id path)))
          (isolate-on-done job (lambda (job) (library--probed request read job))))))))

(defun library--probed (request read job)
  "Show what REQUEST asks for if JOB, its READ, tells of where it is now."
  (let ((probe (condition-case err (isolate-await job) ((error quit) (error-message-string err))))
        (holds (library--read-holds-p read)))
    (with-demoted-errors "Library: %S" (library--identified read (car-safe probe)))
    (library--going-on request
      (cond ((not holds) (library--probe request))
            ((stringp probe) (error "%s" probe))
            (t (library--show-wanted request (cdr probe)))))))

;;;; Files opened from elsewhere

(defun library--holding (file)
  "The path of the item FILE is or is in, or nil."
  (let ((paths (list file)) (up (file-name-directory file)))
    (while up
      (push up paths)
      (let ((next (file-name-directory (directory-file-name up)))) (setq up (unless (equal next up) next))))
    (caar (apply #'library--select (format "SELECT path FROM items WHERE path IN (%s) ORDER BY length(path) DESC LIMIT 1"
                                           (mapconcat (lambda (_) "?") paths ","))
                 paths))))

(defun library--found (file)
  "The path of the item FILE is or is in, made one now if there is none."
  (or (library--holding file)
      (let ((entry (or (seq-some (lambda (source) (library-scan-found source file)) (library--sources))
                       (pcase-let ((`(,title ,year ,author) (library-scan-parsed file)))
                         (library-scan-entry (list file title :year year :author author) (list nil :subjects library-subjects))))))
        (with-sqlite-transaction (library--database) (library--write-entry entry))
        (car entry))))

(defun library--visited ()
  "Make the file just visited an item, and show it where it was left."
  (when (and library-keep-visits (not noninteractive) buffer-file-name (not library--opening) (not (file-in-directory-p buffer-file-name temporary-file-directory)))
    ;; The file is visited whatever becomes of its item.  It may play already.
    (library-save-all)
    (with-demoted-errors "Library: %S"
      (let* ((path (library--found buffer-file-name)) (id (library-id path)))
        (library--identify id path)
        (if (not (directory-name-p path)) (library--resume id path (plist-get (library-item id) :place))
          ;; A folder is where what it plays was left; a document in it has its own place.
          (when (derived-mode-p 'romacs-media-mode) (library--visited-part id path)))))))

(defun library--resume (id path place)
  "Go to PLACE, or stay where that is nil, in the item ID, at PATH, just visited."
  (when place (save-window-excursion (save-current-buffer (bookmark-handle-bookmark (cons path place)))))
  (library--track id path))

(defun library--visited-part (id path)
  "Play the file just visited, a part of the item ID at PATH, from where that
was left."
  (let* ((item (library-item id)) (part (library-part-named buffer-file-name path)) (time (or (cadr (gethash part (library-parts-kept item))) 0))
         (place (assq-delete-all 'parts (library--part-place item part time nil))))
    (library--resume id path (and (> time 0) place))))

;;;###autoload
(defun library-track-visit ()
  "Have the file being visited in this buffer be read and resumed as an item.
For the hook of a mode whose files are items however they are opened."
  (add-hook 'find-file-hook #'library--visited nil t))

;;;###autoload
(add-hook 'documents-mode-hook #'library-track-visit)
;;;###autoload
(add-hook 'romacs-media-mode-hook #'library-track-visit)

;;;; Links: library:ID or library:ID::FIELD=VALUE&...

(defconst library--unlinked '(handler parts part parts-count duration pages front-context-string rear-context-string)
  "What of a place no link says: what to run, how far it is, and its text.")

(defun library--fields (place path)
  "What of PLACE in the item at PATH a link holds: its short fields."
  (mapconcat (pcase-lambda (`(,field . ,value))
               (format "%s=%s" field (url-hexify-string (if (stringp value) (string-replace library-scan-mark "./" value) (number-to-string value)))))
             (seq-filter (pcase-lambda (`(,field . ,value))
                           (and (not (memq field library--unlinked)) (not (equal value library-scan-mark))
                                ;; A part's name alone: a manual's is what Info calls it.
                                ;; It is never left out for its length: the time is that part's.
                                (or (numberp value) (and (stringp value) (or (eq field 'filename) (< (length value) 200))))
                                (or (not (eq field 'filename)) (string-prefix-p library-scan-mark value))))
                         (library-scan-swap place path library-scan-mark))
             "&"))

(defun library--read-fields (fields)
  "What a link's FIELDS say, in their order: ((NAME . TEXT)...), all strings.
What is no NAME=VALUE is passed over."
  (cl-loop for field in (split-string fields "&" t)
           when (string-match "\\`\\([a-z-]+\\)=\\(.*\\)" field)
           collect (cons (match-string 1 field)
                         (decode-coding-string (url-unhex-string (match-string 2 field) t) 'utf-8))))

(defun library--with-fields (place fields path)
  "PLACE of the item at PATH, with what a link's FIELDS name as they say.
A file is none of that: a part is asked for by `library--linked-part'."
  ;; The text about the place it was left is not about this one.
  (when fields (setq place (seq-remove (lambda (cell) (memq (car cell) '(front-context-string rear-context-string))) place)))
  (pcase-dolist (`(,name . ,text) fields place)
    (let ((name (intern name)))
      ;; A note names a place in the item, and nothing to run.
      (unless (or (memq name library--unlinked) (memq name '(filename location)))
        (setf (alist-get name place)
              (cond ((string-match-p "\\`-?[0-9.]+\\'" text) (string-to-number text))
                    ((string-prefix-p "./" text) (concat path (substring text 2)))
                    (t text)))))))

(declare-function documents-current-page "documents" ())
(defvar-local library-selected-item-function nil "Return the item this Library view shows.")

(defun library--citation (id fields)
  "Cite ID at FIELDS, or the whole item if empty."
  (concat "library:" id (unless (string-empty-p fields) "::") fields))

(defun library-open-existing-catalog ()
  "Open the catalog for an explicit lookup if it already exists."
  (when (library--available-p) (library--database)))

(defun library-link-here ()
  "Cite the selected item or the page being read, without keeping it."
  (let* ((reading (and buffer-file-name (derived-mode-p 'documents-mode)))
         (item (if reading
                   (and (equal (car library--connection) library-database) (sqlitep (cdr library--connection))
                        (library-item (or (car library--item) buffer-file-name)))
                 (and library-selected-item-function (funcall library-selected-item-function))))
         ;; Folder parts open in the media player, never at a document page.
         (id (unless (and reading item (directory-name-p (plist-get item :path)))
               (plist-get item :id)))
         (page (and reading id (documents-current-page))))
    (when id
      (cons (library--citation id (if page (format "page=%d" page)
                                    (library--fields (plist-get item :place) (plist-get item :path))))
            (concat (plist-get item :title) (and page (format ", p. %d" page)))))))

(defun library-keep-link (link)
  "Keep the item cited by LINK when its ID leaves the Library."
  (library--id (library-link-id (string-remove-prefix "library:" link))))

(defun library-link (&optional id-or-path whole)
  "An Org link to where the item ID-OR-PATH was left, or to the WHOLE item.
Without ID-OR-PATH it is to where the current buffer is in its item."
  (require 'ol)
  (pcase-let ((`(,link . ,title) (library-citation id-or-path whole)))
    (org-link-make-string link title)))

(defun library-citation (id-or-path whole)
  "Keep ID-OR-PATH and return (LINK . TITLE) as for `library-link' with WHOLE."
  (unless (or id-or-path library--item) (user-error "This buffer shows no item of the Library"))
  (pcase-let* ((id (library--id (or id-or-path (car library--item)))) ((map :path :title :place) (library-item id))
               (place (if id-or-path place (library-scan-swap (library--place path) library-scan-mark path)))
               (fields (if whole "" (library--fields place path))))
    (cons (library--citation id fields) title)))

(defun library-link-title (path)
  "Return the catalog title of citation PATH."
  (when-let* ((id (library-link-id path)))
    (plist-get (car (library--items "WHERE id = ?" id)) :title)))

(defun library-link-check (path)
  "Check citation PATH in the catalog without accessing the item."
  (when-let* ((id (library-link-id path)) ((library--available-p)))
    (if (library--select "SELECT 1 FROM items WHERE id = ?" id) 'found 'missing)))

(defun library-link-target (link)
  "What LINK, the part of a link after library:, leads to: (ITEM . FIELDS).
Nil if no item has its id, as when it was removed.  ITEM is as
`library-item' returns it, at the path it has now, which need not be there.
FIELDS are the link's own, ((NAME . TEXT)...) in its order, all strings: where
ITEM was left is in its :place alone, and what TEXT means is for who shows
it.  One that is not well formed is a user error, looked up or not.  This
opens, reads and keeps nothing."
  (pcase-let ((`(,id . ,fields) (library-link-parts link t)))
    (unless id
      (user-error "Not a link to an item of the Library: %s" link))
    (when-let* ((item (car (library--items "WHERE id = ?" id))))
      (cons item (library--read-fields (or fields ""))))))

;;;###autoload
(defun library-follow (link &optional _)
  "Open what LINK, the part of a link after library:, names."
  (pcase (library-link-parts link)
    (`(,id . ,fields) (library-open id fields))
    (_ (user-error "Not a link to an item of the Library: %s" link))))

(provide 'library)
;;; library.el ends here
