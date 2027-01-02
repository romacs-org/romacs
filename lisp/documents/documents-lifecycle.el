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
(declare-function romacs-document-release "prims/document.rs" (edition))
(declare-function romacs-surface-destroy "prims/surface.rs" (id))
(declare-function romacs-document--invert "prims/document.rs" (id flag))
(declare-function romacs-document--unselect "prims/document.rs" (id))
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

(defvar-local documents--title nil "The document's title, once known.")
(defvar-local documents--labels 'unknown "The pages' labels, or `unknown'.")
(defvar-local documents--outline 'unknown "The document's outline, or `unknown'.")
(defvar-local documents--saved-place nil "Last committed (ID FILE PAGE) for this view.")
(defvar-local documents--identity nil "The document's identity in the notes store.")
(defvar-local documents--notes nil "The notes on view: a cell of `documents--note-cells'.")
(defvar documents--note-cells (make-hash-table :test 'equal :weakness 'value)
  "One (KEY . NOTES) cell per edition.  KEY is (DATABASE . IDENTITY).
Views share the cell itself, so none can hold an older list.")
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
Its :edition is the engine's hold on the exact bytes: every answer comes
from them or is an error.  It is nil only until the first view or query
opens the file.")
(defvar documents--serial 0 "Generation order, assigned before the first wait.")

(defun documents-generation ()
  "The edition on view, or nil after close.
Keep the object across related queries.  Its :edition names the bytes
the renderer opened, even when the public file has since changed."
  documents--generation)

(defun documents--generation (file password)
  "A new generation of FILE with PASSWORD, naming no edition yet."
  (list :id (cl-incf documents--serial) :file file :password password :modtime nil
        :edition nil :doc nil :identity nil :private nil :users 0))

(defun documents--bind (generation opened)
  "Let GENERATION name the edition OPENED, as a query or the view reports it."
  (dolist (key '(:edition :doc :identity :private :file) generation)
    (setf (plist-get generation key) (plist-get opened key))))

(defun documents--acquire (generation operation &optional body)
  "Open GENERATION with OPERATION.  Release after BODY or transfer to a view.
The worker puts its answer in RECEIVER before Lisp resumes.  Even a quit
on return, before binding the handle, leaves the cleanup able to see it."
  (let ((receiver (list nil))
        (view (and (eq generation documents--generation) (current-buffer))))
    (unwind-protect
        (let ((opened (romacs-document-query (plist-get generation :file) (plist-get generation :password)
                                             (list operation receiver))))
          ;; The view can report or close while this waits. Its edition wins.
          (when view
            (unless (buffer-live-p view) (signal 'document-error '("The document was closed meanwhile")))
            (with-current-buffer view (documents--check generation)))
          (unless (plist-get generation :edition)
            (let ((inhibit-quit t))
              (documents--bind generation opened)
              (unless body (setcar receiver nil))))
          (if body (funcall body) generation))
      (when (car receiver) (romacs-document-release (plist-get (car receiver) :edition))))))

(defun documents--edition (generation)
  "GENERATION's edition, opened now if its view has not reported one."
  (or (plist-get generation :edition)
      (plist-get (documents--acquire generation 'edition) :edition)))

(defun documents--ask (generation query)
  "Ask QUERY of the exact bytes GENERATION names."
  (romacs-document-query (documents--edition generation) nil query))

(defun documents--check (generation)
  "Signal a document error unless this buffer still shows GENERATION."
  (unless (eq generation documents--generation)
    (signal 'document-error '("The document changed meanwhile, ask again"))))

(defun documents--drop (generation)
  "End one use of GENERATION, letting its private copy go with the last."
  (when-let* ((handle (plist-get generation :edition)))
    (if (> (plist-get generation :users) 1)
        (cl-decf (plist-get generation :users))
      (romacs-document-release handle))))

(cl-defun documents-make-generation (file &key password)
  "Capture and check PDF FILE, with PASSWORD if needed.
The returned generation holds its private copy until its last use."
  (let* ((source (expand-file-name file))
         (generation (documents--generation source password)))
    (setf (plist-get generation :modtime)
          (file-attribute-modification-time (file-attributes (file-truename source))))
    (documents--acquire generation 'snapshot)))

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
    (prog1 (documents--ask generation query)
      (documents--check generation))))

(defun documents--title ()
  "The document's title, or its file's name."
  ;; A header or place save should never start a replacement view.
  (unless documents--title
    (when-let* ((generation documents--generation)
                (info (ignore-errors (documents--ask generation '(info)))))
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

(defun documents--open (&optional password)
  "Show this buffer's document with PASSWORD where the reader was."
  (documents--close)
  (documents--accept (documents--generation buffer-file-name password) nil)
  (setq documents--requested (plist-get documents--generation :id))
  (setq-local documents--viewport-function #'documents--retarget)
  (setq-local bookmark-make-record-function #'documents-bookmark-record)
  (if (display-graphic-p)
      (documents--show)
    (documents--accept documents--generation nil :id nil
                       :problem "Documents are shown on a graphical display; the agent tools still read them")))

(defvar-local documents--inverted nil "Whether pages are shown inverted.")

(defun documents--show ()
  "Make this buffer's view, the size of its window."
  (let* ((size (documents--window-size (or (documents--window) (selected-window))))
         (id (romacs-document--create buffer-file-name (plist-get documents--generation :password) (car size) (cdr size))))
    (setq documents--size size documents--inverted documents-invert)
    (push (cons id (current-buffer)) documents--views)
    (documents--accept documents--generation nil :id id)
    (romacs-document--background id (documents--background))
    (romacs-document--fit id documents-fit)
    (when documents--inverted (romacs-document--invert id t))))

(defun documents--close ()
  "Let go of this buffer's view."
  (let ((generation documents--generation))
    (documents--destroy documents--id)
    (documents--accept nil nil :id nil)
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
  id generation notes title (revision 0))

(defvar-local documents--candidate nil "The only view allowed to replace this one.")
(defvar-local documents--retired nil "Views still possibly on screen.")
(defvar-local documents--requested 0 "Newest generation requested here, even if it failed.")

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
         (identity (plist-get generation :identity))
         notes)
    ;; Keep the live viewport, but never overwrite an unread saved place.
    (documents-store-page identity)
    ;; A bookmark or place save at close must not queue behind searches.
    (when (eq stage documents--candidate)
      (let ((info (documents--ask generation '(info))))
        (setf (documents--stage-title stage) (or (plist-get info :title) ""))))
    (when (eq stage documents--candidate)
      (setq notes (documents--read-notes identity)))
    (when (eq stage documents--candidate)
      (let ((id (romacs-document--create (plist-get generation :file) (plist-get generation :password)
                                         (car documents--size) (cdr documents--size))))
        (setf (documents--stage-id stage) id
              (documents--stage-notes stage) notes)
        (push (cons id (current-buffer)) documents--views)
        (documents--paint-stage notes)
        (documents--retarget)
        id))))

(defun documents--note-cell (identity)
  "Return the cell shared by views of IDENTITY in this database."
  (let ((key (cons documents-database identity)))
    (or (gethash key documents--note-cells)
        (puthash key (list key) documents--note-cells))))

(defun documents--read-notes (identity)
  "Read IDENTITY's notes into the one cell its views share, and return it."
  (let* ((notes (documents-store-notes identity))
         (cell (documents--note-cell identity)))
    (setcdr cell notes)
    cell))

(defun documents--paint-stage (cell)
  "Tint the staged view with the notes in CELL, if they are its edition's."
  (when-let* ((stage documents--candidate) (id (documents--stage-id stage))
              ((eq cell (documents--stage-notes stage))))
    (romacs-document--marks id (documents--note-marks (cdr cell)))))

(defun documents-show-generation (buffer generation)
  "Stage GENERATION in BUFFER and return the new surface id.
Use a checked plist from `documents-make-generation'.  Only the latest
request may replace the displayed view, after a complete offscreen draw."
  (with-current-buffer buffer
    (unless documents--id (user-error "No document view"))
    (let ((number (plist-get generation :id))
          (stage (documents--make-stage :generation generation))
          staged)
      (unless (and (plist-get generation :edition) (integerp number) (> number documents--requested))
        (user-error "Stale or unknown document generation"))
      (cl-incf (plist-get generation :users))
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

(cl-defun documents--accept (generation identity &key (id nil replace) place stage problem)
  "Bind GENERATION and IDENTITY.  Supplying ID, even nil, replaces the view.
Show STAGE drawn at PLACE, or display PROBLEM."
  (when replace
    (let ((old documents--id))
      (documents--accept-place id place)
      (when stage
        (push (cons old documents--generation) documents--retired)
        (setq documents--views (assq-delete-all old documents--views) documents--candidate nil)))
    (setq documents--notes (and stage (documents--stage-notes stage))
          documents--problem problem documents--title (and stage (documents--stage-title stage))
          documents--outline 'unknown documents--labels 'unknown documents--saved-place nil
          documents--selection nil documents--marks nil documents--seeking nil))
  (setq documents--generation generation documents--identity identity)
  (when (and replace (or id problem)) (documents--draw))
  (when identity (documents--leave-soon)))

(defun documents--publish (stage place)
  "Swap in STAGE at PLACE.  No file, database or display wait here."
  (let* ((id (documents--stage-id stage))
         (generation (documents--stage-generation stage))
         (inhibit-quit t))
    (romacs-document--publish id)
    (documents--accept generation (plist-get generation :identity) :id id :place place :stage stage)
    (set-visited-file-modtime (plist-get generation :modtime))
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
    ;; A hidden view owns its snapshot already.  A late ready after close
    ;; also has no consumer.  Neither must wait for GC to release its event.
    (when (and (eq type 'ready)
               (not (and (buffer-live-p buffer) (eql id (buffer-local-value 'documents--id buffer)))))
      (romacs-document-release (plist-get plist :edition)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (if (not (eql id documents--id))
            (documents--candidate-event id type plist)
          (pcase type
            ('presented (documents--retire))
            ('ready (documents--opened plist))
            ('failed (documents--draw-failed plist))
            ('moved (documents--moved plist))
            ('link (documents--follow plist))
            ('selected (setq documents--selection plist)
                       (message "%s" (substitute-command-keys "Selected: \\<documents-mode-map>\\[documents-copy] copies it")))))))))

(define-key special-event-map [romacs-document] #'documents--event)

(defun documents--draw-failed (plist)
  "Handle a failed open or page draw reported in PLIST."
  (condition-case err
      (cond ((not documents--pages) (documents--failed plist))
            ((documents--missing-p documents--generation) (documents--ensure-view))
            ((and (documents--pdf-p) (not (plist-get documents--generation :private))
                  (not documents--candidate))
             (documents--revert))
            ((not (plist-get documents--generation :private))
             (message "Could not draw this page (%s)" (plist-get plist :error)))
            (t (message "Could not draw a document page")))
    (error (message "Document reload failed (%s). Press g to retry." (error-message-string err)))))

(defun documents--opened (plist)
  "Bind this view to the edition PLIST says it opened.
Questions asked meanwhile may have opened another: their generation ends."
  (let* ((old documents--generation) (asked (plist-get old :doc)))
    (cond
     ((not asked) (documents--bind old plist))
     ((equal asked (plist-get plist :doc))
      (romacs-document-release (plist-get plist :edition)))
     (t
      (documents--accept (documents--bind (documents--generation buffer-file-name (plist-get old :password)) plist)
                         nil :id documents--id)
      (documents--drop old))))
  (documents--ready (plist-get plist :pages)))

(defun documents--ready (pages)
  "The document is open, with PAGES pages: go where it was left."
  (documents--set-pages pages)
  (setq documents--problem nil)
  (documents--identify t))

(defun documents--failed (plist)
  "The document could not be opened: say why PLIST does."
  (documents--close)
  (setq-local bookmark-make-record-function (lambda () (user-error "%s" documents--problem)))
  (documents--accept
   (documents--generation buffer-file-name nil) nil :id nil
   :problem (if (plist-get plist :password)
                (substitute-command-keys "It needs a password: \\<documents-mode-map>\\[documents-password]")
              (plist-get plist :error))))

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
  "This view's identity, after adopting any legacy records."
  (let* ((generation documents--generation)
         (edition (documents--edition generation)) (identity (plist-get generation :identity)))
    ;; Legacy identities used the link's length and the target's bytes.
    (when (file-symlink-p buffer-file-name)
      (let ((old (documents-store--digest (plist-get generation :file)
                                          (file-attribute-size (file-attributes buffer-file-name)))))
        (romacs-document-query edition nil '(info))
        (unless (equal old identity) (documents-store--move old identity))))
    identity))

(defun documents--identify (&optional opening)
  "Load notes and resume the stored place on OPENING or after a failed read.
Only an identified view may save its place.  Leave it unidentified until
both reads succeed and the requested page is known."
  (when (or opening (not documents--identity)
            (not (equal (car documents--notes) (cons documents-database documents--identity))))
    (unless documents--identity (documents--ensure-view))
    (let ((generation documents--generation)
          (identity documents--identity))
      (documents--accept generation nil)
      (unless identity (setq identity (documents--store-id)))
      (let ((notes (documents--read-notes identity))
            (stored (and documents--pages (documents-store-page identity))))
        (documents--check generation)
        (when documents--pages (documents--resume-place stored))
        (setq documents--notes notes)
        (documents--accept generation identity)
        (when documents--pages
          (documents--paint-marks)
          (force-mode-line-update))))))

(defun documents--leave (&optional buffers)
  "Save changed places in BUFFERS, defaulting to this document."
  (let (pending)
    (dolist (buffer (or buffers (list (current-buffer))))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (when (and documents--identity documents--pages (documents--place) buffer-file-name)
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
  "Save places and detach every native view."
  (unwind-protect
      (documents--leave-all)
    (dolist (buffer (delete-dups (mapcar #'cdr documents--views)))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer (documents--close))))))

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
     (append (documents--note-marks (cdr documents--notes))
             (cl-loop with color = (documents--color 'documents-mark)
                      for (page rect) in documents--marks collect (list page rect color))))))

(defun documents--refuse-save ()
  "Refuse to write this buffer over its document, whatever mode it is in."
  (user-error "A document is viewed, not saved"))

(defun documents--missing-p (generation)
  "Whether GENERATION lost its private file."
  (and (plist-get generation :private)
       (not (file-exists-p (plist-get generation :file)))))

(defun documents--recapture (old)
  "Recover OLD by staging the public file if its identity still matches."
  (let* ((buffer (current-buffer))
         (copy (documents-make-generation buffer-file-name :password (plist-get old :password))))
    (unless (and (buffer-live-p buffer) (eq old documents--generation)
                 (equal (plist-get old :identity) (plist-get copy :identity)))
      (documents--drop copy)
      (signal 'document-error '("The document changed during recovery")))
    (when (documents-show-generation buffer copy)
      ;; The same bytes can answer readers while the new surface draws.
      ;; Give the live view its own use until that frame is presented.
      (cl-incf (plist-get copy :users))
      (documents--accept copy documents--identity)
      (documents--drop old)
      t)))

(defun documents--ensure-view ()
  "Reopen after a refused kill, or recover a cleared cache.  Return the edition."
  (unless documents--generation
    (documents--open))
  (when (documents--missing-p documents--generation)
    (when documents--candidate (signal 'document-error '("The document is reloading, ask again")))
    (let ((old documents--generation))
      (unless (ignore-errors (documents--recapture old))
        (when (eq old documents--generation)
          (setq documents--problem "PDF cache cleared. Revert to read the current file.")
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
      ;; A timer could run while a later kill hook is still waiting.
      (when shown (add-hook 'pre-command-hook #'documents--resume nil t)))))

(defun documents--revert (&rest _)
  "Show the file as it is now.  See `documents--reload'."
  (documents--reload (plist-get documents--generation :password)))

(defun documents--reload (password)
  "Keep the PDF visible until its replacement opens with PASSWORD and draws.
Notes remain with the digest of the PDF on which they were made."
  (cond
   ((and documents--id (documents--pdf-p))
    (documents--discard)
    (setq documents--requested documents--serial)
    (let ((buffer (current-buffer))
          (view documents--id)
          (generation (documents-make-generation buffer-file-name :password password)))
      (unless (and (buffer-live-p buffer) (eql view documents--id))
        (documents--drop generation)
        (user-error "Document view closed during reload"))
      (when (<= (plist-get generation :id) documents--requested)
        (documents--drop generation)
        (user-error "A newer document reload superseded this one"))
      (documents-show-generation buffer generation)))
   (t
    (documents--open password)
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
  (unless (plist-get documents--generation :private)
    (documents--open (plist-get documents--generation :password))))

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
      (unless (plist-get generation :private) (documents--ask generation '(info)))
      (documents--check generation)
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
  (cdr documents--notes))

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

(provide 'documents-lifecycle)
;;; documents-lifecycle.el ends here
