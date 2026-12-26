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
(require 'bookmark)
(require 'isolate)
(require 'library-parts)
(require 'library-scan)
(require 'library-store)
(require 'url-util)
(declare-function org-link-set-parameters "ol" (type &rest parameters))
(declare-function org-link-make-string "ol" (link &optional description))
(declare-function org-export-data "ox" (data info))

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
(defvar library--left nil
  "What a lock kept from being saved, the newest first: each a function that
writes it and its arguments.")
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

(defun library--write-place (place opened id &optional late)
  "Save that the item ID, now kept, was left at PLACE at the time OPENED.
If that is LATE, not when it was opened again since."
  (with-sqlite-transaction (library--database)
    (library--do (concat "UPDATE items SET place = ?1, opened = ?2, digest = ifnull(digest, '') WHERE id = ?3"
                         (if late " AND (opened IS NULL OR opened < ?2)" ""))
                 (prin1-to-string (library--part-again id place)) opened id)
    (library--write-part id place opened)))

(defun library-save ()
  "Save the place of the item the current buffer shows, if it moved."
  (when library--item
    (let ((place (library--place (cdr library--item))))
      (when (and place (not (equal place library--saved)))
        (library--write-place place (float-time) (car library--item))
        (setq library--saved place)))))

(defun library--leave ()
  "Save the place as its buffer goes, which nothing here keeps from going.
If another Romacs has the database locked it is saved later."
  (with-demoted-errors "Library: %S"
    (condition-case nil (library-save)
      (sqlite-locked-error
       (push (list #'library--write-place (library--place (cdr library--item)) (float-time) (car library--item) 'late) library--left)))))

(defun library--save-left ()
  "Save what is in `library--left', unless the database is still locked."
  (with-demoted-errors "Library: %S"
    (while library--left
      (condition-case err (apply (car library--left))
        ((sqlite-locked-error quit) (signal (car err) (cdr err)))
        (error (message "Library: %s" (error-message-string err))))
      (pop library--left))))

(defun library-save-all ()
  "Save the place of every item being read."
  (library--save-left)
  (dolist (buffer (buffer-list))
    (when (buffer-local-value 'library--item buffer)
      ;; One that cannot be saved now is not counted as saved.
      (with-current-buffer buffer (with-demoted-errors "Library: %S" (library-save))))))

(defun library--track (id path)
  "Keep the place of the item ID at PATH, which the current buffer shows."
  (unless (equal library--item (cons id path))
    ;; What it says before it has loaded is no place to keep.
    (setq library--item (cons id path) library--saved nil library--saved (library--place path)))
  ;; Its places are saved though this cannot be.
  (with-demoted-errors "Library: %S"
    (library--do "UPDATE items SET opened = ?, digest = ifnull(digest, '') WHERE id = ?" (float-time) id))
  (add-hook 'kill-buffer-hook #'library--leave -90 t)
  (add-hook 'romacs-media-played-functions #'library--played nil t)
  (add-hook 'romacs-media-leave-hook #'library--leave nil t)
  (add-hook 'kill-emacs-hook #'library-save-all)
  (unless library--timer
    (setq library--timer (run-with-timer library-save-interval library-save-interval #'library-save-all))))

(defun library--played (file)
  "Note that the part FILE of the item this buffer plays is done."
  (pcase-let ((`(,id . ,path) library--item))
    (when (and (directory-name-p path) (string-prefix-p path file))
      (push (list #'library-part-done id (list (substring file (length path)))) library--left)
      (library--save-left))))

(defun library--clock (seconds)
  "SECONDS as 14:30 or 1:02:03."
  (let ((s (truncate seconds)))
    (if (< s 3600) (format "%d:%02d" (/ s 60) (% s 60)) (format "%d:%02d:%02d" (/ s 3600) (/ (% s 3600) 60) (% s 60)))))

(defun library-place-text (item)
  "Where ITEM was left, to read, or nil.
As \"p. 312\", \"14:30 of 52:00\" or, of many parts, \"part 3 · 14:30\"."
  (let-alist (plist-get item :place)
    (cond ((integerp .page) (format "p. %d" .page))
          (.info-node .info-node)
          (t (let ((part (and (integerp .part) (> (or .parts-count 1) 1) (format "part %d" (1+ .part))))
                   (clock (and (numberp .time) (> .time 0) (library--clock .time))))
               (cond ((and part clock) (concat part " · " clock))
                     ((and clock (numberp .duration)) (format "%s of %s" clock (library--clock .duration)))
                     (t (or part clock))))))))

(defun library-progress (item)
  "How much of ITEM is behind where it was left, 0.0 to 1.0, or nil if not known.
Of an item of many files each counts the same."
  (let-alist (plist-get item :place)
    (cond ((and (integerp .page) (integerp .pages) (> .pages 0)) (min 1.0 (/ (float .page) .pages)))
          ((and (numberp .time) (numberp .duration) (> .duration 0))
           (min 1.0 (/ (+ (or .part 0) (/ (float .time) .duration)) (or .parts-count 1)))))))

;;;; Opening

(cl-defstruct (library--request (:constructor library--request (id fields then)))
  "An item asked for: its ID, a link's FIELDS or nil, and THEN, called once.
It is DONE when it is told, with the BUFFER that shows it or nil."
  id fields then done buffer)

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
     (condition-case err (progn ,@body)
       ((error quit)
        (when (library--awaited-p ,request) (message "Cannot open it: %s" (error-message-string err)))
        (library--finish ,request nil (error-message-string err))))))

(defun library--default-place (path parts)
  "Where to begin PATH, whose PARTS a worker found if it is a folder to play."
  (cond ((string-match-p "\\`https?://" path) `((location . ,path) (handler . romacs-browser-bookmark-jump)))
        (parts `((filename . ,(concat path (car parts))) (handler . romacs-media-bookmark-jump)))
        ;; A folder with nothing to play is shown as one.
        (t `((filename . ,path)))))

(defun library--place-in (path place parts)
  "PLACE, where the item at PATH was left, as one there is among its PARTS."
  (let ((files (mapcar (lambda (part) (concat path part)) parts)))
    ;; What it was left in may be gone, or not be played.
    (unless (if parts (member (alist-get 'filename place) files) (and place (not (directory-name-p path))))
      (setq place (library--default-place path parts)))
    (if parts (cons (cons 'parts files) place) place)))

(defun library--display (buffer request)
  "Show BUFFER, of REQUEST.  If its viewer opened another item, that stays."
  (unless (library--awaited-p request) (setq buffer (library--request-buffer library--awaited)))
  (when (buffer-live-p buffer) (pop-to-buffer-same-window buffer)))

(defun library--jump (request path place)
  "Show the item at PATH at PLACE for REQUEST."
  (let ((library--opening t)) (bookmark-jump (cons path place) (lambda (buffer) (library--display buffer request)))))

(defun library--live (id path &optional parts)
  "The buffer that has the item ID, at PATH, open and is still in it, or nil.
Of an item that has PARTS it is in one of them."
  (seq-find (lambda (buffer)
              (when-let* (((equal (buffer-local-value 'library--item buffer) (cons id path)))
                          (place (with-current-buffer buffer (library--place path))))
                (or (null parts) (member (string-remove-prefix library-scan-mark (alist-get 'filename place "")) parts))))
            (buffer-list)))

(defun library--show (request parts)
  "Show what REQUEST asks for, where it was left, from its start or at its fields.
PARTS are what a worker found in it to play."
  (pcase-let* (((map :id :path :place) (library-item (library--request-id request)))
               (fields (library--request-fields request))
               (place (library--place-in path place parts))
               ;; Before anything is shown, for a link to a part that is not there.
               (linked (and fields (library--with-fields place fields path))))
    ;; What is still open is where it is, not where it was last saved.
    (if-let* (((null fields)) (live (library--live id path parts))) (library--display live request)
      (library--jump request path (if (alist-get 'handler place) (or linked place) place)))
    ;; Only the viewer can say how one never left anywhere goes to a place.
    (when (and fields (null (alist-get 'handler place)) (library--awaited-p request))
      (library--jump request path (library--with-fields (append (library-scan-swap (library--place path) library-scan-mark path) place) fields path)))
    ;; A viewer may wait, and another item be asked for.
    (when (library--awaited-p request)
      (library--track id path)
      (library--finish request (current-buffer)))))

(defun library-open-cancel (&optional then)
  "Have the item asked for and not yet shown not be shown.
Of the one opened with THEN alone, unless nil.  Its THEN is called."
  (when (and library--awaited (or (null then) (eq then (library--request-then library--awaited))))
    (library--finish library--awaited nil "Cancelled")))

;;;###autoload
(defun library-open (id-or-path &optional fields then)
  "Open the item ID-OR-PATH where it was left, or where a link's FIELDS say.
A worker reads it first, so a disk that sleeps or is gone keeps nothing
waiting, and this returns at once.  THEN, if a function, is called once,
with the buffer that shows it, or nil and why not, a string."
  (library--save-left)
  (let ((last library--awaited) (request (library--request id-or-path fields then)))
    ;; The last is told when this one is in its place: it may open another.
    (setq library--awaited request)
    (when last (library--finish last nil "Cancelled"))
    (library--probe request)
    nil))

(defun library--probe (request)
  "Read what REQUEST asks for where it is now, then show it."
  (library--going-on request
    (pcase-let (((map :id :path :title) (library--item-or-lose (library--request-id request))))
      ;; Asked for by its path it may be elsewhere by the next look.
      (setf (library--request-id request) id)
      (if (not (file-name-absolute-p path)) (library--show request nil)
        (message "Opening %s..." title)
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
            (t (library--show request (cdr probe)))))))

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
    ;; The file is visited whatever becomes of its item.
    (library--save-left)
    (with-demoted-errors "Library: %S"
      (let* ((path (library--found buffer-file-name)) (id (library-id path)) (place (plist-get (library-item id) :place)))
        (library--identify id path)
        ;; A folder is where what it plays was left; a document in it has its own place.
        (when (or (not (directory-name-p path)) (derived-mode-p 'romacs-media-mode))
          ;; It may be another part that was left.
          (when (equal (alist-get 'filename place) buffer-file-name)
            (save-window-excursion (save-current-buffer (bookmark-handle-bookmark (cons path place)))))
          (library--track id path))))))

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

(defconst library--fields-regexp
  (let ((field "[a-z-]+=\\(?:[^%&]\\|%[[:xdigit:]]\\{2\\}\\)*")) (format "\\`%s\\(?:&%s\\)*\\'" field field))
  "What the fields of a well formed link match, case and all.")

(defun library--fields (place path)
  "What of PLACE in the item at PATH a link holds: its short fields."
  (mapconcat (pcase-lambda (`(,field . ,value))
               (format "%s=%s" field (url-hexify-string (if (stringp value) (string-replace library-scan-mark "./" value) (number-to-string value)))))
             (seq-filter (pcase-lambda (`(,field . ,value))
                           (and (not (memq field library--unlinked)) (not (equal value library-scan-mark))
                                ;; A part's name alone: a manual's is what Info calls it.
                                (or (numberp value) (and (stringp value) (< (length value) 200)))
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
  "PLACE of the item at PATH, with those a link's FIELDS name as they say."
  ;; The text about the place it was left is not about this one.
  (setq place (seq-remove (lambda (cell) (memq (car cell) '(front-context-string rear-context-string))) place))
  (pcase-dolist (`(,name . ,text) (library--read-fields fields) place)
    (let* ((name (intern name))
           (value (cond ((string-match-p "\\`-?[0-9.]+\\'" text) (string-to-number text))
                        ((string-prefix-p "./" text) (concat path (substring text 2)))
                        (t text))))
      (when (and (eq name 'filename) (not (member value (alist-get 'parts place))))
        (user-error "It has no part %s" (file-name-nondirectory value)))
      ;; A note names a place in the item, and nothing to run.
      (unless (or (memq name library--unlinked) (eq name 'location))
        (setf (alist-get name place) value)))))

(defun library-link (&optional id-or-path whole)
  "An Org link to where the item ID-OR-PATH was left, or to the WHOLE item.
Without ID-OR-PATH it is to where the current buffer is in its item."
  (require 'ol)
  (unless (or id-or-path library--item) (user-error "This buffer shows no item of the Library"))
  (pcase-let* ((id (library--id (or id-or-path (car library--item)))) ((map :path :title :place) (library-item id))
               (place (if id-or-path place (library-scan-swap (library--place path) library-scan-mark path)))
               (fields (if whole "" (library--fields place path))))
    (org-link-make-string (concat "library:" id (if (equal fields "") "" "::") fields) title)))

(defun library-link-parts (link)
  "What LINK, the part of a link after library:, names: (ID . FIELDS), or nil.
FIELDS is nil when it names no place.  An empty id or place is no link."
  (when (string-match "\\`\\([^:]+\\)\\(?:::\\([^:]+\\)\\)?\\'" link)
    (cons (match-string 1 link) (match-string 2 link))))

(defun library-link-target (link)
  "What LINK, the part of a link after library:, leads to: (ITEM . FIELDS).
Nil if no item has its id, as when it was removed.  ITEM is as
`library-item' returns it, at the path it has now, which need not be there.
FIELDS are the link's own, ((NAME . TEXT)...) in its order, all strings: where
ITEM was left is in its :place alone, and what TEXT means is for who shows
it.  One that is not well formed is a user error, looked up or not.  This
opens, reads and keeps nothing."
  (pcase-let ((`(,id . ,fields) (library-link-parts link)) (case-fold-search nil))
    (unless (and id (not (string-match-p "[\n\r]" link)) (or (null fields) (string-match-p library--fields-regexp fields)))
      (user-error "Not a link to an item of the Library: %s" link))
    (when-let* ((item (car (library--items "WHERE id = ?" id))))
      (cons item (library--read-fields (or fields ""))))))

;;;###autoload
(defun library-follow (link &optional _)
  "Open what LINK, the part of a link after library:, names."
  (pcase (library-link-parts link)
    (`(,id . ,fields) (library-open id fields))
    (_ (user-error "Not a link to an item of the Library: %s" link))))

;;;###autoload
(defun library--export (link description _backend info)
  "What an exported LINK reads: DESCRIPTION, else the item's title.
INFO is what the exporter goes by."
  (or description
      (when-let* ((title (plist-get (and-let* ((parts (library-link-parts link))) (library-item (car parts))) :title))) (org-export-data title info))))

;;;###autoload
(with-eval-after-load 'ol
  (org-link-set-parameters "library" :follow #'library-follow :export #'library--export))

(provide 'library)
;;; library.el ends here
