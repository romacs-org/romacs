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
  "Places a lock kept from being saved as their buffers went, the newest first.
Each is as `library--write-place' takes it.")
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
    ;; A page may have been left for another; an item with no address cannot tell.
    (and (or (not (string-match-p "\\`/\\|://" path))
             (seq-some (lambda (cell) (and (stringp (cdr-safe cell)) (string-prefix-p library-scan-mark (cdr cell)))) place))
         place)))

(defun library--write-place (place opened id)
  "Save that the item ID was left at PLACE at the time OPENED."
  (library--do "UPDATE items SET place = ?, opened = ? WHERE id = ?" (prin1-to-string place) opened id))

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
       (push (list (library--place (cdr library--item)) (float-time) (car library--item)) library--left)))))

(defun library--save-left ()
  "Save the places in `library--left', unless the database is still locked."
  (with-demoted-errors "Library: %S"
    (while library--left
      (pcase-let ((`(,place ,opened ,id) (pop library--left)))
        (condition-case err
            ;; It may have been read again since.
            (unless (> (or (plist-get (library-item id) :opened) 0) opened) (library--write-place place opened id))
          (sqlite-locked-error (push (list place opened id) library--left) (signal (car err) (cdr err))))))))

(defun library-save-all ()
  "Save the place of every item being read."
  (library--save-left)
  (dolist (buffer (buffer-list))
    (when (buffer-local-value 'library--item buffer)
      ;; One that cannot be saved now is not counted as saved.
      (with-current-buffer buffer (with-demoted-errors "Library: %S" (library-save))))))

(defun library--track (id path)
  "Keep the place of the item ID at PATH, which the current buffer shows."
  (library--do "UPDATE items SET opened = ? WHERE id = ?" (float-time) id)
  ;; What it says before it has loaded is no place to keep.
  (setq library--item (cons id path) library--saved (library--place path))
  (add-hook 'kill-buffer-hook #'library--leave -90 t)
  (add-hook 'kill-emacs-hook #'library-save-all)
  (unless library--timer
    (setq library--timer (run-with-timer library-save-interval library-save-interval #'library-save-all))))

(defun library--clock (seconds)
  "SECONDS as 14:30 or 1:02:03."
  (let ((s (truncate seconds)))
    (if (< s 3600) (format "%d:%02d" (/ s 60) (% s 60)) (format "%d:%02d:%02d" (/ s 3600) (/ (% s 3600) 60) (% s 60)))))

(defun library-place-text (item)
  "Where ITEM was left, to read, as \"p. 312\" or \"Lesson 7 · 14:30\", or nil."
  (let-alist (plist-get item :place)
    (cond ((integerp .page) (format "p. %d" .page))
          (.info-node .info-node)
          (t (let ((part (and (stringp .filename) (not (equal .filename (plist-get item :path))) (car (library-scan-parsed .filename))))
                   (clock (and (numberp .time) (> .time 0) (library--clock .time))))
               (and (or part clock) (string-join (delq nil (list part clock)) " · ")))))))

(defun library-progress (item)
  "How much of ITEM is behind where it was left, 0.0 to 1.0, or nil if not known.
Of an item of many files each counts the same."
  (let-alist (plist-get item :place)
    (cond ((and (integerp .page) (integerp .pages) (> .pages 0)) (min 1.0 (/ (float .page) .pages)))
          ((and (numberp .time) (numberp .duration) (> .duration 0))
           (min 1.0 (/ (+ (or .part 0) (/ (float .time) .duration)) (or .parts-count 1)))))))

;;;; Opening

(cl-defstruct (library--request (:constructor library--request (id fields then)))
  "An item asked for: its ID, a link's FIELDS or nil, and THEN, called once."
  id fields then)

(defvar library--awaited nil "The `library--request' asked for last, until it is done with.")
(defvar library--opening nil "Whether the Library itself opens what is visited.")
(defun library--default-place (path parts)
  "Where to begin PATH, whose PARTS a worker found if it is a folder to play."
  (cond ((string-match-p "\\`https?://" path) `((location . ,path) (handler . romacs-browser-bookmark-jump)))
        (parts `((filename . ,(concat path (car parts))) (handler . romacs-media-bookmark-jump)))
        ;; A folder with nothing to play is shown as one.
        (t `((filename . ,path)))))

(defun library--place-in (path place parts)
  "PLACE, where the item at PATH was left, as one there is among its PARTS."
  (let ((place (or (and (or parts (not (directory-name-p path))) place) (library--default-place path parts))))
    (when parts
      (push (cons 'parts (mapcar (lambda (part) (concat path part)) parts)) place)
      ;; The part it was left in is gone.
      (unless (member (alist-get 'filename place) (alist-get 'parts place))
        (setf (alist-get 'filename place) (cadr (assq 'parts place)) (alist-get 'time place) 0)))
    place))

(defun library--show (item parts fields)
  "Show ITEM where it was left or from its start; its buffer.
PARTS are what a worker found in it to play.  FIELDS, a link's, name another
place."
  (pcase-let* (((map :id :path :place) item) (place (library--place-in path place parts))
               ;; Before anything is shown, for a link to a part that is not there.
               (linked (and fields (library--with-fields place fields path))))
    (library--jump path (if (alist-get 'handler place) (or linked place) place))
    ;; Only the viewer can say how one never left anywhere goes to a place.
    (when (and fields (null (alist-get 'handler place)))
      (library--jump path (library--with-fields (append (library-scan-swap (library--place path) library-scan-mark path) place) fields path)))
    (library--track id path)
    (current-buffer)))

(defun library--jump (path place)
  "Show the item at PATH at PLACE."
  (let ((library--opening t)) (bookmark-jump (cons path place) #'pop-to-buffer-same-window)))

(defun library--done-with (request buffer error)
  "Tell REQUEST that BUFFER shows its item, or nil and why not, ERROR."
  (when (eq request library--awaited) (setq library--awaited nil))
  (when-let* ((then (library--request-then request)))
    (setf (library--request-then request) nil)
    (funcall then buffer error)))

(defun library-open-cancel (&optional then)
  "Have the item asked for and not yet shown not be shown.
Of the one opened with THEN alone, unless nil.  Its THEN is called."
  (when-let* ((request library--awaited) ((or (null then) (eq then (library--request-then request)))))
    (library--done-with request nil "Cancelled")))

;;;###autoload
(defun library-open (id-or-path &optional fields then)
  "Open the item ID-OR-PATH where it was left, or where a link's FIELDS say.
A worker reads it first, so a disk that sleeps or is gone keeps nothing
waiting, and this returns at once.  THEN, if a function, is called once,
with the buffer that shows it, or nil and why not, a string."
  (library--save-left)
  (let ((last library--awaited) (request (library--request (library--id id-or-path) fields then)))
    ;; The last is told when this one is in its place: it may open another.
    (setq library--awaited request)
    (when last (library--done-with last nil "Cancelled"))
    (library--probe request)
    nil))

(defun library--probe (request)
  "Read what REQUEST asks for where it is now, then show it."
  (when (eq request library--awaited)
    (pcase-let (((map :id :path :title) (library-item (library--request-id request))))
      (cond ((null path) (library--done-with request nil "The Library has it no more"))
            ((not (file-name-absolute-p path)) (library--deliver request nil))
            (t (message "Opening %s..." title)
               (let ((read (library--read id path)))
                 (condition-case err
                     (isolate-on-done (isolate-spawn 'library-scan-probe path (library--extensions) :require '(library-scan))
                                      (lambda (job) (library--probed request read job)))
                   (error (library--identified read nil)
                          (library--done-with request nil (error-message-string err))))))))))

(defun library--probed (request read job)
  "Show what REQUEST asks for if JOB, its READ, tells of where it is now."
  (let ((probe (condition-case err (isolate-await job) ((error quit) (error-message-string err))))
        (current (eq request library--awaited)))
    (library--identified read (car-safe probe))
    (cond ((not current))
          ;; It moved meanwhile, and something else may be there.
          ((not (equal (cdr read) (plist-get (library-item (car read)) :path))) (library--probe request))
          ((stringp probe) (message "Cannot open %s: %s" (cdr read) probe) (library--done-with request nil probe))
          (t (library--deliver request (cdr probe))))))

(defun library--deliver (request parts)
  "Show what REQUEST asks for, with PARTS to play, and tell it."
  (let ((item (library-item (library--request-id request))))
    ;; What it runs may wait, and another be asked for.
    (setq library--awaited nil)
    (pcase-let ((`(,buffer . ,error)
                 (condition-case err (cons (library--show item parts (library--request-fields request)) nil)
                   ((error quit) (cons nil (error-message-string err))))))
      (when error (message "Cannot open %s: %s" (plist-get item :path) error))
      (library--done-with request buffer error))))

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
                         (library-scan-entry (list file title :year year :author author) '(nil))))))
        (with-sqlite-transaction (library--database) (library--write-entry entry))
        (car entry))))

(defun library--visited ()
  "Make the file just visited an item, and show it where it was left."
  (when (and library-keep-visits (not noninteractive) buffer-file-name (not library--opening) (not (file-in-directory-p buffer-file-name temporary-file-directory)))
    ;; The file is visited whatever becomes of its item.
    (library--save-left)
    (with-demoted-errors "Library: %S"
      (let* ((path (library--found buffer-file-name)) (id (library-id path)) (place (plist-get (library-item id) :place)))
        ;; Of a folder it may be another part that was left.
        (when (equal (alist-get 'filename place) buffer-file-name)
          (save-window-excursion (save-current-buffer (bookmark-handle-bookmark (cons path place)))))
        (library--identify id path)
        (library--track id path)))))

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
                                (or (numberp value) (and (stringp value) (< (length value) 200)))))
                         (library-scan-swap place path library-scan-mark))
             "&"))

(defun library--with-fields (place fields path)
  "PLACE of the item at PATH, with those a link's FIELDS name as they say."
  ;; The text about the place it was left is not about this one.
  (setq place (seq-remove (lambda (cell) (memq (car cell) '(front-context-string rear-context-string))) place))
  (dolist (field (split-string fields "&" t) place)
    (when (string-match "\\`\\([a-z-]+\\)=\\(.*\\)" field)
      (let* ((name (intern (match-string 1 field))) (text (decode-coding-string (url-unhex-string (match-string 2 field) t) 'utf-8))
             (value (cond ((string-match-p "\\`-?[0-9.]+\\'" text) (string-to-number text))
                          ((string-prefix-p "./" text) (concat path (substring text 2)))
                          (t text))))
        (when (and (eq name 'filename) (not (member value (alist-get 'parts place))))
          (user-error "It has no part %s" (file-name-nondirectory value)))
        ;; A note names a place in the item, and nothing to run.
        (unless (or (memq name library--unlinked) (eq name 'location))
          (setf (alist-get name place) value))))))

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
