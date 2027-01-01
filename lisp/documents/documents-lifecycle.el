;;; documents-lifecycle.el --- Opening and closing document views  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; A document buffer owns its native views and routes their events by
;; surface id.  Closing the buffer detaches those views before releasing
;; them, so late replies cannot change what the buffer displays.

;;; Code:

(require 'cl-lib)
(require 'documents-store)
(require 'documents-viewport)

(declare-function romacs-document--create "prims/document.rs" (path password width height))
(declare-function romacs-document--marks "prims/document.rs" (id marks))
(declare-function romacs-document--resize "prims/document.rs" (id width height))
(declare-function romacs-document--background "prims/document.rs" (id color))
(declare-function romacs-document-query "prims/document.rs" (path password query))
(declare-function romacs-surface-destroy "prims/surface.rs" (id))
(declare-function romacs-document--invert "prims/document.rs" (id flag))
(declare-function romacs-document--unselect "prims/document.rs" (id))
(declare-function documents-cache-notes "documents-notes" (notes))
(declare-function documents-refresh-notes "documents-notes" (&optional identity))
(declare-function documents-bookmark-record "documents-places" ())

(defcustom documents-fit 'width
  "How large pages are shown at first: to the window's width, whole, or a scale."
  :type '(choice (const width) (const page) (number :tag "Logical pixels per point")))

(defcustom documents-invert nil
  "Whether pages are shown dark: each colour's lightness inverted, its hue kept."
  :type 'boolean)

(defface documents-mark '((t :background "#ffd75f"))
  "A passage a search or an agent points at: its background tints the page.")
(defface documents-note '((t :background "#87d7af"))
  "A passage with a note: its background tints the page.")
(defface documents-title '((t :inherit mode-line-buffer-id)) "The document's title.")
(defface documents-page '((t :inherit shadow)) "The page's number and label.")
(defface documents-problem '((t :inherit error)) "Why a document is not shown.")

(defvar-local documents--password nil "The document's password, or nil.")
(defvar-local documents--title nil "The document's title, once known.")
(defvar-local documents--labels 'unknown "The pages' labels, or `unknown'.")
(defvar-local documents--outline 'unknown "The document's outline, or `unknown'.")
(defvar-local documents--saved-place nil "Last committed (ID FILE PAGE) for this view.")
(defvar-local documents--identity nil "The document's identity in the notes store.")
(defvar-local documents--notes nil "The document's notes.")
(defvar-local documents--marks nil "Passages pointed at: each (PAGE RECT), in points.")
(defvar-local documents--selection nil "The text selected with the pointer: (:page :text :rects).")
(defvar-local documents--problem nil "Why the document is not shown, or nil.")
(defvar-local documents--size nil "The view's size, (WIDTH . HEIGHT).")
(defvar-local documents--sought nil "The text last searched for, or nil.")
(defvar-local documents--seeking nil "The search running, or nil.")

(defvar documents--views nil "Each live view's (ID . BUFFER).")

(defvar documents-moved-functions nil
  "Called with no argument in a document's buffer after its view moves.")

(defun documents--color (face)
  "FACE's background as (R G B A), A the alpha a tint is drawn with."
  (append (or (color-name-to-rgb (or (face-background face nil t) "yellow")) '(1.0 1.0 0.0)) '(0.4)))

(defun documents--background ()
  "The background pages are shown on: the default face's, as (R G B)."
  (or (color-name-to-rgb (or (face-background 'default nil t) "gray50")) '(0.5 0.5 0.5)))

;;;; Checked generations

(defvar-local documents--generation nil
  "The edition this buffer displays from opening until replacement.
While :revision is set, :file is the public name and :revision the proof
that it still holds this edition.  Once pinned, :file is private.")
(defvar documents--serial 0 "Generation order, assigned before the first wait.")
(defvar documents--leases (make-hash-table :test 'eq :weakness 'key)
  "Keep a worker lease while any consumer holds the generation's file.")

(defun documents-generation ()
  "The edition on view, or nil after close.
Keep the object across related queries.  Its :file can change once as
the renderer pins the same bytes in a private copy."
  documents--generation)

(defun documents--revision (file)
  "What changes when the public FILE does: its device, inode, size and times."
  (let ((attributes (file-attributes (file-truename file))))
    (list (file-attribute-device-number attributes) (file-attribute-inode-number attributes)
          (file-attribute-size attributes) (file-attribute-modification-time attributes)
          (file-attribute-status-change-time attributes))))

(defun documents--public (file)
  "Name the public edition of FILE before the renderer starts opening it."
  (list :id (cl-incf documents--serial) :paper nil :file file :sync nil
        :cwd (file-name-directory file) :inputs nil :origins nil :made (current-time)
        :revision (documents--revision file) :captured nil))

(defun documents--holds-p (generation &optional revision)
  "Whether GENERATION is pinned or its public file still has REVISION.
Use the revision at opening unless a reader supplied its own."
  (or (not (plist-get generation :revision))
      (equal (or revision (plist-get generation :revision))
             (documents--revision (plist-get generation :file)))))

(defun documents--ask (generation password query)
  "Ask QUERY of GENERATION with PASSWORD, following a first clone."
  (let* ((file (plist-get generation :file))
         (answer (condition-case err
                     (romacs-document-query file password query)
                   (document-error
                    (when (eq file (plist-get generation :file))
                      (when (documents--missing-p generation)
                        (signal 'document-error '("PDF cache cleared during the query. Try again.")))
                      (signal (car err) (cdr err)))))))
    (if (eq file (plist-get generation :file)) answer
      (romacs-document-query (plist-get generation :file) password query))))

(defun documents--check (generation)
  "Signal a document error unless this buffer still shows GENERATION."
  (unless (eq generation documents--generation)
    (signal 'document-error '("The document changed meanwhile, ask again"))))

(cl-defstruct (documents--lease (:constructor documents--lease-create))
  modtime release (users 0) finalizer)

(defun documents--lease (file id modtime)
  "Keep ID for FILE until the last view or accepted output releases it."
  (let* ((path (copy-sequence file))
         (release (lambda ()
                    (when id
                      (romacs-document-query path nil (list 'release id))
                      (setq id nil)))))
    ;; An unused producer result may be abandoned before staging.
    (puthash file (documents--lease-create
                   :modtime modtime :release release
                   :finalizer (make-finalizer (lambda () (when id (run-with-timer 0 nil release)))))
             documents--leases)))

(defun documents--drop (generation)
  "Release one use of GENERATION.  Initial clones belong to the renderer."
  (when-let* ((file (plist-get generation :file))
              (lease (gethash file documents--leases)))
    (when (<= (cl-decf (documents--lease-users lease)) 0)
      (remhash file documents--leases)
      (let ((inhibit-quit t)) (funcall (documents--lease-release lease))))))

(cl-defun documents-make-generation (file &key password paper sync cwd inputs origins)
  "Capture and check PDF FILE, with PASSWORD if needed.
PAPER is the canonical root or nil for a standalone PDF.  SYNC names
an optional private sidecar owned by the producer.  CWD resolves its
names.  INPUTS pairs paths with revisions and ORIGINS maps exported text.
The returned plist owns its private :file.  Keep it while reading."
  (pcase-let* ((number (cl-incf documents--serial))
               (source (expand-file-name file))
               (revision (documents--revision source))
               (modtime (nth 3 revision))
               (copy (romacs-document-query source password '(snapshot)))
               (path (plist-get copy :file))
               (id (plist-get copy :id)))
    (documents--lease path id modtime)
    (list :id number :paper paper :file path :revision nil :captured revision
          :sync sync :cwd (or cwd (file-name-directory source))
          :inputs inputs :origins origins :made (current-time))))

(put 'documents-make-generation 'romacs-lint-cost '(wait . "checks a PDF on a document worker"))

(defun documents--pdf-p ()
  "Whether the visited file is a PDF."
  (and buffer-file-name (equal (downcase (or (file-name-extension buffer-file-name) "")) "pdf")))

(defun documents--file ()
  "The file backing this view, independent of the name it visits."
  (or (plist-get documents--generation :file) buffer-file-name))

;;;; Asking the engine

(defun documents-query (query)
  "QUERY of this buffer's document, as `romacs-document-query' takes it."
  (let ((generation (documents--ensure-view)))
    (prog1 (documents--ask generation documents--password query)
      (documents--check generation))))

(defun documents--title ()
  "The document's title, or its file's name."
  ;; A header or place save should never start a replacement view.
  (unless documents--title
    (when-let* ((generation documents--generation)
                (info (ignore-errors (documents--ask generation documents--password '(info)))))
      (when (eq generation documents--generation)
        (setq documents--title (or (plist-get info :title) "")))))
  (if (string-blank-p (or documents--title "")) (file-name-base (or buffer-file-name (buffer-name))) documents--title))

;;;; The view

(defun documents--window ()
  "The window this buffer is shown in, or nil."
  (if (eq (window-buffer) (current-buffer)) (selected-window) (get-buffer-window nil t)))

(defun documents--window-size (window)
  "WINDOW's text area, (WIDTH . HEIGHT) in pixels.
The width leaves a column for the line's end, which would truncate it."
  (cons (max 32 (- (window-body-width window t) (frame-char-width (window-frame window))))
        (max 32 (window-body-height window t))))

(defun documents--draw ()
  "Show the view in the buffer, or why there is none."
  (let ((inhibit-read-only t))
    (with-silent-modifications
      (erase-buffer)
      (if (and documents--id (not documents--problem))
          (insert (propertize " " 'display `(surface :id ,documents--id :width ,(car documents--size)
                                                     :height ,(cdr documents--size))))
        (insert (propertize (or documents--problem "Opening...") 'face
                            (if documents--problem 'documents-problem 'documents-page))))
      (goto-char (point-min)))))

(defvar bookmark-make-record-function)

(defun documents--open (&optional place)
  "Show this buffer's document in a new view, resuming at PLACE if given."
  (documents--close)
  ;; The renderer's clone must fall between this stat and the ready event.
  (setq documents--generation (documents--public buffer-file-name)
        documents--requested (plist-get documents--generation :id))
  (setq-local documents--viewport-function #'documents--retarget)
  (documents--reset-viewport nil nil place)
  (setq-local bookmark-make-record-function #'documents-bookmark-record)
  (if (display-graphic-p)
      (documents--show)
    (setq documents--problem "Documents are shown on a graphical display; the agent tools still read them")
    (documents--draw)))

(defvar-local documents--inverted nil "Whether pages are shown inverted.")

(defun documents--show ()
  "Make this buffer's view, the size of its window."
  (let ((size (documents--window-size (or (documents--window) (selected-window)))))
    (setq documents--size size
          documents--problem nil)
    (documents--reset-viewport (romacs-document--create buffer-file-name documents--password (car size) (cdr size))
                               documents--pages documents--pending)
    (push (cons documents--id (current-buffer)) documents--views)
    (romacs-document--background documents--id (documents--background))
    (romacs-document--fit documents--id documents-fit)
    (setq documents--inverted documents-invert)
    (when documents--inverted (romacs-document--invert documents--id t))
    (documents--draw)))

(defun documents--close ()
  "Let go of this buffer's view."
  (let ((generation documents--generation))
    (documents--destroy documents--id)
    (documents--reset-viewport nil nil nil)
    (setq documents--saved-place nil documents--generation nil)
    (documents--discard)
    (documents--retire)
    (documents--drop generation)))

(defun documents--resized (window)
  "Fit the view displayed in WINDOW without changing focus."
  (with-current-buffer (window-buffer window)
    (when (and documents--id (eq window (documents--window)))
      (let ((size (documents--window-size window)))
        (unless (equal size documents--size)
          (setq documents--size size)
          (romacs-document--resize documents--id (car size) (cdr size))
          (documents--retarget)
          (documents--draw))))))

;;;; Staged replacement

(declare-function romacs-document--stage "prims/document.rs" (id source revision))
(declare-function romacs-document--publish "prims/document.rs" (id))

(cl-defstruct (documents--stage (:constructor documents--make-stage))
  id generation identity notes title modtime (revision 0))

(defvar-local documents--candidate nil "The only view allowed to replace this one.")
(defvar-local documents--retired nil "Views still possibly on screen.")
(defvar-local documents--requested 0 "Newest generation requested here, even if it failed.")
(defvar documents--accepted (make-hash-table :test 'equal)
  "Last accepted managed generation by canonical paper and output.")

(defun documents-accepted-generation (paper output)
  "Last managed generation shown for PAPER and OUTPUT in this session."
  (gethash (cons paper output) documents--accepted))

(defun documents--destroy (id)
  "Detach ID before releasing its pixels."
  (when id
    (setq documents--views (assq-delete-all id documents--views))
    (romacs-surface-destroy id)))

(defun documents--retire (&optional awaiting-frame)
  "Release displaced views, keeping the last frame while AWAITING-FRAME.
Without a presentation event the intervening views never reached the screen."
  (let ((retired documents--retired))
    (setq documents--retired (and awaiting-frame (last retired)))
    (pcase-dolist (`(,id . ,generation) (if awaiting-frame (butlast retired) retired))
      (documents--destroy id)
      (documents--drop generation))))

(defun documents--discard (&optional reason)
  "Let go of the staged view and explain REASON when given."
  (when-let* ((candidate documents--candidate))
    (setq documents--candidate nil)
    (documents--destroy (documents--stage-id candidate))
    (documents--drop (documents--stage-generation candidate))
    (when reason (message "Document reload failed: %s" reason))))

(defun documents--retarget ()
  "Require a fresh acknowledgment after a viewport request."
  (when-let* ((stage documents--candidate)
              (id (documents--stage-id stage)))
    (romacs-document--stage id documents--id (cl-incf (documents--stage-revision stage)))))

(defun documents--prepare (stage)
  "Read all needed state before allocating STAGE's hidden surface."
  (let* ((generation (documents--stage-generation stage))
         (file (plist-get generation :file))
         (identity (documents-store-identity file))
         (notes (documents-store-notes identity)))
    ;; Keep the live viewport, but never overwrite an unread saved place.
    (documents-store-page identity)
    ;; A bookmark or place save at close must not queue behind searches.
    (when (eq stage documents--candidate)
      (let ((info (romacs-document-query file documents--password '(info))))
        (setf (documents--stage-title stage) (or (plist-get info :title) ""))))
    (when (eq stage documents--candidate)
      (let ((id (romacs-document--create file documents--password (car documents--size) (cdr documents--size))))
        (setf (documents--stage-id stage) id
              (documents--stage-identity stage) identity
              (documents--stage-notes stage) notes)
        (push (cons id (current-buffer)) documents--views)
        (romacs-document--marks id (documents--note-marks notes))
        (documents--retarget)
        id))))

(defun documents-show-generation (buffer generation)
  "Stage GENERATION in BUFFER and return the new surface id.
Use a checked plist from `documents-make-generation'.  Only the latest
request may replace the displayed view, after a complete offscreen draw."
  (with-current-buffer buffer
    (documents--live)
    (let ((number (plist-get generation :id))
          (lease (gethash (plist-get generation :file) documents--leases))
          (stage (documents--make-stage :generation generation))
          staged)
      (unless (and lease (integerp number) (> number documents--requested))
        (user-error "Stale or unknown document generation"))
      (cl-incf (documents--lease-users lease))
      (setf (documents--stage-modtime stage) (documents--lease-modtime lease))
      (setq documents--requested number)
      (unwind-protect
          (progn
            (documents--discard)
            (if (and documents--id (= documents--requested number))
                (progn (setq documents--candidate stage)
                       (setq staged (documents--prepare stage)))
              (documents--drop generation)))
        (when (and (not staged) (eq stage documents--candidate))
          (documents--discard))))))

(defun documents--publish (stage place)
  "Swap in STAGE at PLACE.  No file, database or display wait here."
  (let* ((id (documents--stage-id stage))
         (generation (documents--stage-generation stage))
         (paper (plist-get generation :paper))
         (inhibit-read-only t)
         (inhibit-quit t))
    (romacs-document--publish id)
    (push (cons documents--id documents--generation) documents--retired)
    (setq documents--views (assq-delete-all documents--id documents--views)
          documents--generation generation documents--candidate nil
          documents--identity (documents--stage-identity stage)
          documents--saved-place nil documents--outline 'unknown documents--labels 'unknown
          documents--title (documents--stage-title stage)
          documents--selection nil documents--marks nil documents--seeking nil)
    (if documents--problem
        (progn (setq documents--problem nil) (documents--draw))
      (with-silent-modifications
        (put-text-property (point-min) (point-max) 'display
                           `(surface :id ,id :width ,(car documents--size) :height ,(cdr documents--size)))))
    (documents-cache-notes (documents--stage-notes stage))
    (documents--accept-place id place)
    (set-visited-file-modtime (documents--stage-modtime stage))
    (when paper
      (when-let* ((last (documents-accepted-generation paper buffer-file-name)))
        (push (cons nil last) documents--retired))
      (cl-incf (documents--lease-users (gethash (plist-get generation :file) documents--leases)))
      (puthash (cons paper buffer-file-name) generation documents--accepted))
    (force-mode-line-update)))

(defun documents--candidate-event (id type plist)
  "Handle the hidden view ID's TYPE and PLIST independently of live events."
  (when-let* ((stage documents--candidate))
    (when (eql id (documents--stage-id stage))
      (pcase type
        ('failed (documents--discard (plist-get plist :error)))
        ('staged
         (when (eql (plist-get plist :revision) (documents--stage-revision stage))
           (condition-case err
               (progn
                 (documents--publish stage plist)
                 (documents--retire (documents--window)))
             (error (documents--discard (error-message-string err))))))))))

;;;; Events

(defun documents--event (event)
  "Run EVENT, (romacs-document ID TYPE PLIST), in its view's buffer."
  (interactive "e")
  (pcase-let* ((`(,_ ,id ,type ,plist) event)
               (buffer (cdr (assq id documents--views))))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (if (not (eql id documents--id))
            (documents--candidate-event id type plist)
          (pcase type
            ('presented (documents--retire))
            ('ready (documents--opened plist))
            ('failed (cond ((not documents--pages) (documents--failed plist))
                           ((documents--missing-p documents--generation)
                            (condition-case err (documents--ensure-view)
                              (document-error (message "%s" (error-message-string err)))))
                           (t (message "Could not draw a document page"))))
            ('moved (documents--moved plist))
            ('link (documents--follow plist))
            ('selected (setq documents--selection plist)
                       (message "%s" (substitute-command-keys "Selected: \\<documents-mode-map>\\[documents-copy] copies it")))))))))

(define-key special-event-map [romacs-document] #'documents--event)

(defun documents--opened (plist)
  "Adopt the renderer's private file in PLIST if it made a clone.
Only an unchanged public revision lets us keep the opening edition."
  (let ((unchanged (documents--holds-p documents--generation)))
    (unless unchanged
      (setq documents--generation (documents--public buffer-file-name))
      (documents--clear-edition))
    (when-let* ((file (plist-get plist :file)))
      (setf (plist-get documents--generation :captured)
            (if unchanged (plist-get documents--generation :revision) 'unknown)
            (plist-get documents--generation :file) file
            (plist-get documents--generation :revision) nil)))
  (documents--ready (plist-get plist :pages)))

(defun documents--ready (pages)
  "The document is open, with PAGES pages: go where it was left."
  (documents--reset-viewport documents--id pages documents--pending)
  (setq documents--problem nil)
  (documents--identify t))

(defun documents--failed (plist)
  "The document could not be opened: say why PLIST does.
Where it was to open stays if a password can still open it there."
  (let ((place (and (plist-get plist :password) documents--pending)))
    (documents--close)
    (setq documents--generation (documents--public buffer-file-name))
    (documents--reset-viewport nil nil place))
  ;; A failed load has no place to save over the last good bookmark.
  (setq-local bookmark-make-record-function (lambda () (user-error "%s" documents--problem)))
  (setq documents--problem
        (if (plist-get plist :password)
            (substitute-command-keys "It needs a password: \\<documents-mode-map>\\[documents-password]")
          (plist-get plist :error)))
  (documents--draw))

(defun documents--moved (plist)
  "The view moved where PLIST says."
  (documents--report-place plist)
  (documents--leave-soon)
  (run-hooks 'documents-moved-functions)
  (force-mode-line-update))

(defun documents--follow (plist)
  "Follow the link PLIST names."
  (cond ((plist-get plist :uri) (browse-url (plist-get plist :uri)))
        ((plist-get plist :page) (documents--goto-page (plist-get plist :page) (plist-get plist :y)))))

;;;; Places and notes

(defvar documents--place-timer nil "The timer that records places, or nil.")

(defun documents--store-id ()
  "Find this view's identity and adopt any legacy records."
  (let ((identity (documents-store-identity (documents--file))))
    ;; Legacy identities used the link's length and the target's bytes.
    (if (and (not (plist-get documents--generation :revision)) (file-symlink-p buffer-file-name))
        (let* ((size (file-attribute-size (file-attributes buffer-file-name)))
               (old (documents-store--digest (documents--file) size)))
          (unless (equal old identity) (documents-store--move old identity)))
      (when (plist-get documents--generation :revision) (documents-store-adopt buffer-file-name identity)))
    identity))

(defun documents--identify (&optional opening)
  "Load notes and resume the stored place on OPENING or after a failed read.
Only an identified view may save its place.  Leave it unidentified until
both reads succeed and the requested page is known."
  (when (or opening (not documents--identity))
    (let ((generation documents--generation)
          (identity documents--identity))
      (setq documents--identity nil)
      (unless identity (setq identity (documents--store-id)))
      (let ((notes (documents-store-notes identity))
            (saved (and documents--pages (documents-store-page identity))))
        (documents--check generation)
        (when documents--pages
          (pcase (or documents--pending (cons saved 0))
            (`(,(and page (pred integerp)) . ,top)
             (documents--goto page (and (numberp top) (> top 0) top) nil))))
        (documents-cache-notes notes)
        (setq documents--identity identity)
        (when documents--pages
          (when (or opening notes) (documents--paint-marks))
          (force-mode-line-update))))))

(defun documents--leave (&optional buffers)
  "Save changed places in BUFFERS, defaulting to this document."
  (let (pending)
    (dolist (buffer (or buffers (list (current-buffer))))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (when (and documents--identity documents--pages buffer-file-name)
            (let ((place (list documents--identity buffer-file-name (documents-current-page))))
              (unless (equal place documents--saved-place)
                (push (list buffer place (documents--title) documents-database) pending)))))))
    (pcase-dolist (`(,documents-database . ,visits) (seq-group-by #'cadddr (nreverse pending)))
      (dolist (visit (documents-store--save-places visits))
        (when (buffer-live-p (car visit))
          (with-current-buffer (car visit) (setq documents--saved-place (cadr visit))))))))

(defun documents--leave-all ()
  "Record the page each document is at."
  (setq documents--place-timer nil)
  (documents--leave (buffer-list)))

(defun documents--leave-soon ()
  "Record the pages documents are at once Romacs is idle."
  (unless documents--place-timer
    (setq documents--place-timer (run-with-idle-timer 2 nil #'documents--leave-all))))

(defun documents--shutdown ()
  "Save places, detach every native view and release remaining producers."
  (unwind-protect
      (documents--leave-all)
    (dolist (buffer (delete-dups (mapcar #'cdr documents--views)))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer (documents--close))))
    (maphash (lambda (_file lease) (funcall (documents--lease-release lease))) documents--leases)
    (clrhash documents--leases)
    (clrhash documents--accepted)))

(add-hook 'kill-emacs-hook #'documents--shutdown)

(defun documents--note-marks (notes)
  "Return the tints for NOTES."
  (cl-loop with color = (documents--color 'documents-note)
           for note in notes
           append (cl-loop for rect in (plist-get note :areas)
                           collect (list (plist-get note :page) rect color))))

(defun documents--paint-marks ()
  "Tint the marks and the passages with notes."
  (when documents--id
    (romacs-document--marks
     documents--id
     (append (documents--note-marks documents--notes)
             (cl-loop with color = (documents--color 'documents-mark)
                      for (page rect) in documents--marks collect (list page rect color))))))

(defun documents--refuse-save ()
  "Refuse to write this buffer over its document, whatever mode it is in."
  (user-error "A document is viewed, not saved"))

(defun documents--clear-edition ()
  "Discard metadata and selections that belong to a previous edition."
  (documents-cache-notes nil)
  (setq documents--identity nil documents--title nil
        documents--outline 'unknown documents--labels 'unknown
        documents--selection nil documents--marks nil documents--seeking nil))

(defun documents--missing-p (generation)
  "Whether GENERATION lost its private file."
  (and (plist-get generation :captured)
       (not (file-exists-p (plist-get generation :file)))))

(defun documents--recapture (old)
  "Recover OLD only from the same public revision, through normal staging."
  (let* ((revision (plist-get old :captured)) (buffer (current-buffer))
         (copy (documents-make-generation buffer-file-name :password documents--password)))
    (unless (and (buffer-live-p buffer) (eq old documents--generation)
                 (equal revision (plist-get copy :captured))
                 (equal revision (documents--revision buffer-file-name)))
      (documents--drop copy)
      (signal 'document-error '("The document changed during recovery")))
    (when (documents-show-generation buffer copy)
      ;; The same bytes can answer readers while the new surface draws.
      ;; Give the live view its own lease until that frame is presented.
      (cl-incf (documents--lease-users (gethash (plist-get copy :file) documents--leases)))
      (setq documents--generation copy)
      (documents--drop old)
      t)))

(defun documents--ensure-view ()
  "Reopen after a refused kill, or recover a cleared cache.  Return the edition."
  (unless documents--generation
    (documents--open (documents--place)))
  (when (documents--missing-p documents--generation)
    (when documents--candidate (signal 'document-error '("The document is reloading, ask again")))
    (let* ((old documents--generation)
           (same (and (not (plist-get old :paper))
                      (equal (plist-get old :captured) (documents--revision buffer-file-name)))))
      (unless (and same (ignore-errors (documents--recapture old)))
        (when (eq old documents--generation)
          (setq documents--problem
                (if same "PDF cache cleared. Could not restore this edition. Try reverting."
                  "PDF cache cleared and source changed. Revert to read the current file."))
          (documents--draw))
        (signal 'document-error (list (or documents--problem "The document changed during recovery"))))))
  documents--generation)

(defun documents--resume ()
  "Reopen on the first command after a refused kill."
  (remove-hook 'pre-command-hook #'documents--resume t)
  (documents--ensure-view))

(defun documents--forget ()
  "Save and release the view.  A kill may still be refused after this hook."
  (let ((shown documents--id))
    (unwind-protect (documents--leave)
      (documents--close)
      (documents--clear-edition)
      ;; A timer could run while a later kill hook is still waiting.
      (when shown (add-hook 'pre-command-hook #'documents--resume nil t)))))

(defun documents--revert (&rest _)
  "Keep the last good PDF visible until a checked replacement is drawn.
Notes remain with the digest of the PDF on which they were made."
  (cond
   ((plist-get documents--generation :paper)
    (user-error "This PDF belongs to a managed build"))
   ((and documents--id (documents--pdf-p))
    (documents--discard)
    (setq documents--requested documents--serial)
    (let ((buffer (current-buffer))
          (view documents--id)
          (generation (documents-make-generation buffer-file-name :password documents--password)))
      (unless (and (buffer-live-p buffer) (eql view documents--id))
        (documents--drop generation)
        (user-error "Document view closed during reload"))
      (when (< (plist-get generation :id) documents--requested)
        (documents--drop generation)
        (user-error "A newer document reload superseded this one"))
      (documents-show-generation buffer generation)))
   (t
    (documents--clear-edition)
    (documents--open (documents--place))
    (unless documents--problem (set-visited-file-modtime)))))

(defun documents--guard ()
  "Keep this buffer from being written over its document, or read into."
  (setq buffer-read-only t)
  (auto-save-mode -1)
  (setq-local revert-buffer-function #'documents--revert)
  (add-hook 'write-file-functions #'documents--refuse-save nil t)
  (add-hook 'write-contents-functions #'documents--refuse-save nil t))

(defun documents--renamed ()
  "Go on viewing the document under the name it has now."
  (documents--guard)
  (set-buffer-modified-p nil)
  (when (plist-get documents--generation :revision) (documents--open (documents--place))))

(defun documents-labels ()
  "The pages' labels, read once."
  (when (eq documents--labels 'unknown)
    (setq documents--labels (documents-query '(labels))))
  documents--labels)

(defun documents-outline ()
  "The document's headings, read once: each (:level :title :page)."
  (when (eq documents--outline 'unknown)
    (setq documents--outline (documents-query '(outline))))
  documents--outline)

(defun documents-label (page)
  "PAGE's label, or nil."
  (nth (1- page) (documents-labels)))

(defun documents-mark (hits)
  "Point at HITS, each (PAGE RECT), going to the first."
  (setq documents--marks hits)
  (documents--paint-marks)
  (when hits
    (documents--goto-page (caar hits) (nth 1 (cadar hits)) t)))

(defun documents-note-target (page)
  "Identify PAGE and its edition before asking the user for a note.
Pass the result to `documents-keep-note' even if a rebuild intervenes."
  (let ((generation (documents--ensure-view)))
    (documents--identify)
    (let ((identity documents--identity) (label (documents-label page)) (title (documents--title)))
      (documents--check generation)
      (unless (documents--holds-p generation)
        (signal 'document-error '("The document changed on disk, reload before saving a note")))
      (documents-store-know identity buffer-file-name title)
      (list (current-buffer) documents-database identity page label))))

(defun documents--note-saved (buffer identity)
  "Refresh all views of IDENTITY and report if BUFFER no longer shows it."
  (documents-refresh-notes identity)
  (cond
   ((not (buffer-live-p buffer))
    (message "The viewer was closed. Your note was saved."))
   ((not (buffer-local-value 'documents--identity buffer))
    (message "Your note was saved on the original PDF."))
   ((not (equal identity (buffer-local-value 'documents--identity buffer)))
    (message "The PDF was rebuilt. Your note stays with the earlier version."))))

(defun documents--note-error (err text)
  "Preserve typed TEXT when ERR prevented saving a note."
  (unless text (signal (car err) (cdr err)))
  (kill-new text)
  (user-error "Note not saved (%s). Text is in the kill ring" (error-message-string err)))

(defun documents-keep-note (page &rest note)
  "Keep NOTE on PAGE, returning its id.
PAGE is a physical page number or the result of `documents-note-target'
taken before a prompt.  NOTE takes `documents-store-add-note' keywords."
  (pcase-let* ((`(,buffer ,documents-database ,identity ,number ,label)
                (if (integerp page) (documents-note-target page) page))
               (id (condition-case err
                       (or (apply #'documents-store-add-note identity number :label label note)
                           (user-error "The database refused the note and returned no ID"))
                     ((error quit)
                      (documents--note-error err (unless (plist-get note :author)
                                                   (plist-get note :note)))))))
    (documents--note-saved buffer identity)
    id))

(defun documents-kept-notes ()
  "The document's notes, read once.
Each is (:id :page :label :quote :note :areas :author :version)."
  (documents--identify)
  documents--notes)

(defun documents-toggle-invert ()
  "Show pages dark, their colours' lightness inverted and hues kept, or not."
  (interactive)
  (romacs-document--invert (documents--live) (setq documents--inverted (not documents--inverted)))
  (documents--retarget))

;;;; Dropping marks and the selection

(defun documents-cancel ()
  "Stop the search, and drop the marks and the selection."
  (interactive)
  (documents--discard "cancelled")
  (documents--clear-marks))

(defun documents--clear-marks ()
  "Clear the search and selection without cancelling a staged reload."
  (setq documents--seeking nil documents--marks nil documents--selection nil)
  (when documents--id (romacs-document--unselect documents--id))
  (documents--paint-marks))

(defun documents--password (password)
  "Open this document with PASSWORD."
  (setq documents--password password)
  (documents--open documents--pending))

(provide 'documents-lifecycle)
;;; documents-lifecycle.el ends here
