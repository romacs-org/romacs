;;; gnosis-lecture.el --- Lecture illustrations in explanations -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; Author: Thanos Apollo <public@thanosapollo.org>
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Attach a local raster or natively rendered physical document page to a
;; native draft's Parathema.  Only the extracted raster is managed; citations
;; retain the external original, which is never bundled or fetched.  A
;; Library item is cited by ID and page.  Other files retain their local
;; `gnosis-lecture:' path link.

;;; Code:

(require 'cl-lib)
(require 'isolate)
(require 'documents)
(require 'gnosis-image)
(require 'gnosis-org)
(require 'ol)
(require 'org-element)
(require 'url-util)

(declare-function gnosis--draft-check-owner "gnosis" ())
(declare-function gnosis-export-parse-themata "gnosis-export-import" (&optional separator))
(declare-function library-link-parts "library-query" (path &optional strict))
(declare-function library-link-title "library" (path))
(declare-function library-item "library-store" (id-or-path))
(declare-function library-id "library-store" (path))
(declare-function library-open "library" (id-or-path &optional fields then))
(declare-function library-open-cancel "library" (&optional then))
(declare-function pdf-view-goto-page "ext:pdf-view" (page &optional window))
(declare-function romacs-document-query "prims/document.rs" (path password query))

(define-error 'gnosis-lecture-error "Lecture media unavailable" 'user-error)

(defconst gnosis-lecture--max-edge 1800
  "Maximum pixel length of the longest edge of a rendered document page.")

(defconst gnosis-lecture--probe-width 64
  "Pixel width used to probe a document page's aspect ratio before rendering.")

(defvar-local gnosis-lecture--job nil
  "Current lecture attachment job, or nil.")

(defun gnosis-lecture--file (file)
  "Return readable local regular FILE, refusing remote sources."
  (when (file-remote-p file) (user-error "Lecture media must be local"))
  (let ((file (expand-file-name file)))
    (unless (and (file-regular-p file) (file-readable-p file))
      (user-error "Lecture source unavailable: %s" file))
    file))

(defun gnosis-lecture--digest (file &optional document)
  "Return the identity of local FILE: a DOCUMENT's or an image's.
A document's is `documents-store-identity', a digest of its size and its
first and last 64 KiB, so an atlas of hundreds of MiB is never read
whole; an image's the SHA256 of all its bytes, refused unread past
`gnosis-image-max-bytes'."
  (let ((file (gnosis-lecture--file file)))
    (if document
        (documents-store-identity file)
      (when (> (file-attribute-size (file-attributes (file-truename file))) gnosis-image-max-bytes)
        (user-error "Lecture image exceeds %d MiB" (/ gnosis-image-max-bytes 1048576)))
      (with-temp-buffer
        (set-buffer-multibyte nil)
        (insert-file-contents-literally file)
        (secure-hash 'sha256 (current-buffer))))))

(defun gnosis-lecture--path (file &optional page)
  "Return canonical lecture link path for local FILE and optional PAGE."
  (format "%d:%s" (or page 0) (url-hexify-string file)))

(defun gnosis-lecture--citation (file page)
  "Return an actionable local FILE citation, optionally to physical PAGE."
  (org-link-make-string
   (concat "gnosis-lecture:" (gnosis-lecture--path file page))
   (format "%s%s" (file-name-nondirectory file)
           (if page (format ", physical page %d" page) ""))))

(defun gnosis-lecture--source-citation (file page &optional preview)
  "Cite FILE by Library ID at physical PAGE, falling back to a path link.
For PREVIEW use the catalog ID without asking the Library to keep FILE."
  (require 'library)
  (if-let* ((item (library-item (expand-file-name file))))
      (org-link-make-string
       (concat "library:" (if preview (plist-get item :id) (library-id (plist-get item :path)))
               (and page (format "::page=%d" page)))
       (concat (plist-get item :title) (and page (format ", p. %d" page))))
    (gnosis-lecture--citation file page)))

(defun gnosis-lecture-keep-cited-file (file themata)
  "Mark FILE kept once if a Parathema in THEMATA cites its Library item."
  (require 'library)
  (when-let* ((item (library-item (expand-file-name file)))
              (id (plist-get item :id)))
    (when (seq-some (lambda (thema)
                      (member (romacs-link-key "library" id)
                              (gnosis-extract-id-links (nth 5 thema))))
                    themata)
      (library-id (plist-get item :path)))))

(defun gnosis-lecture--docview-target (path)
  "Decode a docview or pdfview link PATH as (FILE PAGE)."
  (unless (string-match "\\`\\(.+?\\)\\(?:::\\([0-9]+\\)\\(?:\\+\\+.*\\)?\\)?\\'" path)
    (user-error "Malformed document source link"))
  (let ((raw (match-string 1 path))
        (page-str (match-string 2 path)))
    (unless (and (file-name-absolute-p raw) (not (file-remote-p raw)))
      (user-error "Lecture source must be an absolute local file"))
    (let ((page (and page-str (string-to-number page-str))))
      (when (and page (<= page 0))
        (user-error "Physical page must be a positive integer"))
      (list (expand-file-name raw) page))))

(defun gnosis-lecture--target (path)
  "Decode lecture PATH as (FILE PAGE), nil for raster pages."
  (or (romacs-link-lecture path) (user-error "Malformed lecture source link")))

(defun gnosis-lecture--check-page (file page)
  "Require physical PAGE to exist in local document FILE."
  (unless (fboundp 'romacs-document-query)
    (user-error "Native document engine is unavailable"))
  (unless (and (integerp page) (> page 0))
    (user-error "Physical page must be a positive integer"))
  (let ((pages (condition-case nil
                   (plist-get (documents-query-file file '(info)) :pages)
                 (document-error nil))))
    (unless (and (integerp pages) (<= page pages))
      (user-error "Original document page unavailable; verify the physical page and source"))))

(defun gnosis-lecture--render-width (width height max-edge &optional pad)
  "Return pixel width to fit WIDTH x HEIGHT within MAX-EDGE.
When PAD is non-nil, add half a pixel to HEIGHT for probe rounding."
  (let ((effective-height (+ (float height) (if pad 0.5 0.0))))
    (if (and (> width 0) (> effective-height width))
        (max 16 (min max-edge (floor (* (float max-edge) width) effective-height)))
      max-edge)))

(defun gnosis-lecture--picture (file page width output)
  "Render PAGE of FILE at pixel WIDTH into PNG OUTPUT."
  (condition-case err
      (documents-query-file file (list 'picture page width output))
    (document-error
     (user-error "Document page unavailable: %s" (error-message-string err)))))

(defun gnosis-lecture--render-page (file page directory)
  "Render physical PAGE of local document FILE into DIRECTORY as PNG.
Return the PNG path, fitting its longest edge within
`gnosis-lecture--max-edge'."
  (gnosis-lecture--check-page file page)
  (let* ((probe (expand-file-name "probe.png" directory))
         (output (expand-file-name "page.png" directory))
         (sample (gnosis-lecture--picture file page gnosis-lecture--probe-width probe))
         (width (gnosis-lecture--render-width (or (plist-get sample :width) 0)
                                              (or (plist-get sample :height) 0)
                                              gnosis-lecture--max-edge t))
         (size (gnosis-lecture--picture file page width output)))
    (when (file-exists-p probe) (delete-file probe))
    (let ((rw (or (plist-get size :width) 0))
          (rh (or (plist-get size :height) 0)))
      (when (> rh gnosis-lecture--max-edge)
        (let ((narrow (gnosis-lecture--render-width rw rh gnosis-lecture--max-edge)))
          (when (< narrow rw)
            (gnosis-lecture--picture file page narrow output)))))
    output))

(defvar-local gnosis-lecture--original nil
  "Original file of a visited lecture.")

(defun gnosis-lecture-here ()
  "Cite a visited lecture at its current page or its original image."
  (when (and buffer-file-name (equal buffer-file-name gnosis-lecture--original))
    (let ((page (and (derived-mode-p 'documents-mode) (documents-current-page))))
      (cons (concat "gnosis-lecture:" (gnosis-lecture--path buffer-file-name page))
            (concat (file-name-nondirectory buffer-file-name) (and page (format ", p. %d" page)))))))

(defun gnosis-lecture-open (path &optional _argument validate)
  "Open original lecture or document link PATH at its physical page.
Missing external originals are media errors; managed illustrations remain
usable.  Native `documents-mode' or an already configured pdf-tools handles
documents.  Call optional VALIDATE through navigation before changing the page."
  (pcase-let ((`(,file ,page) (gnosis-lecture--target path)))
    (condition-case err
        (progn
          (gnosis-lecture--file file)
          (when page (gnosis-lecture--check-page file page)))
      (error (signal 'gnosis-lecture-error (list (error-message-string err)))))
    (when validate (funcall validate))
    (let ((enable-local-variables nil) (enable-local-eval nil))
      (find-file file))
    (when validate (funcall validate))
    (unless (and buffer-file-name (file-equal-p file buffer-file-name))
      (signal 'gnosis-lecture-error '("Source buffer changed during navigation")))
    (when page
      (cond ((derived-mode-p 'pdf-view-mode) (pdf-view-goto-page page))
            ((derived-mode-p 'documents-mode) (documents-goto-page page))
            (t (signal 'gnosis-lecture-error
                       '("Document source requires the document viewer or pdf-tools")))))
    (when validate (funcall validate))
    (setq gnosis-lecture--original buffer-file-name)))

(defun gnosis-lecture-open-item (id fields validate)
  "Visit Library ID at FIELDS for a review guarded by VALIDATE.
Yield until the source can own the return key.  Cancel on quit or stale review."
  (require 'library)
  (let* ((origin (current-buffer))
         (hooks '(kill-buffer-hook change-major-mode-hook))
         result
         (then (lambda (buffer error) (setq result (cons buffer error))))
         (cancel (lambda () (unless result (library-open-cancel then)))))
    (unwind-protect
        (progn
          (dolist (hook hooks) (add-hook hook cancel nil t))
          (library-open id fields then)
          (while (not result)
            (accept-process-output nil 0.05)
            (when validate (funcall validate))
            (isolate-poll))
          (when (cdr result) (user-error "%s" (cdr result)))
          (unless (buffer-live-p (car result)) (user-error "Source buffer closed"))
          (when validate (funcall validate))
          (unless (eq (current-buffer) (car result))
            (pop-to-buffer (car result))))
      (funcall cancel)
      (when (buffer-live-p origin)
        (with-current-buffer origin
          (dolist (hook hooks) (remove-hook hook cancel t)))))))

(defun gnosis-lecture--source-candidate (link)
  "Return a source choice retaining the authored place of LINK."
  (pcase (romacs-link-split link)
    (`("library" . ,path)
     (when-let* ((parts (library-link-parts path t))
                 (id (car parts)) (title (or (org-string-nw-p (library-link-title path)) id)))
       (list (concat "Source: " title (and (cdr parts) (concat " · " (cdr parts))))
             'library id (cdr parts))))
    (`("gnosis-model" . ,path)
     (when (romacs-link-model path) (cons (concat "Model: " path) (cons 'model path))))
    (`(,(and type (or "gnosis-lecture" "docview" "pdfview")) . ,path)
     (if (equal type "gnosis-lecture")
         (when-let* ((target (romacs-link-lecture path)))
           (gnosis-lecture--choice target path))
       (when-let* ((target (ignore-errors (gnosis-lecture--docview-target path))))
         (gnosis-lecture--choice target nil))))
    (`(,type . ,path)
     (when (and (not (equal type "id")) (romacs-link-operation type :open))
       (let ((title (romacs-link-operation type :title)))
         (list (or (and title (org-string-nw-p (funcall title path))) link) 'link type path))))))

(defun gnosis-lecture--choice (target path)
  "Label TARGET, keeping PATH for navigation."
  (pcase-let ((`(,file ,page) target))
    (cons (format "Lecture: %s%s" file (if page (format " (page %d)" page) ""))
          (cons 'lecture (or path (gnosis-lecture--path file page))))))

(declare-function gnosis-linked-node-ids "gnosis-links" (themata))
(declare-function gnosis-study-topic-candidates "gnosis-study" (&optional ids))
(declare-function gnosis-nodes-goto-id "gnosis-nodes" (&optional id))

(defun gnosis-study-sources (id &optional notes-only)
  "Return sources for thema ID, omitting external links if NOTES-ONLY."
  (let* ((text (unless notes-only
                 (concat (gnosis-get 'keimenon 'themata `(= id ,id)) "\n"
                         (gnosis-get 'parathema 'extras `(= id ,id)))))
         (ids (gnosis-linked-node-ids (list id)))
         (sources (delete-dups (append (and ids (gnosis-study-topic-candidates ids))
                                      (and text (gnosis-lecture-sources text)))))
         (labels (mapcar #'car sources)))
    (if (= (length labels) (length (delete-dups labels))) sources
      (cl-loop for (label . target) in sources for index from 1
               collect (cons (format "[%d] %s" index label) target)))))

(defun gnosis-study-visit-source (target validate)
  "Visit source TARGET at its authored place.
Pass VALIDATE to the document navigation."
  (pcase target
    (`(link ,type ,path) (funcall (romacs-link-operation type :open) path))
    (`(model . ,path) (funcall (romacs-link-operation "gnosis-model" :open) path))
    (`(lecture . ,path) (gnosis-lecture-open path nil validate))
    (`(library ,id ,fields) (gnosis-lecture-open-item id fields validate))
    (_ (gnosis-nodes-goto-id target))))

(defun gnosis-lecture-sources (text)
  "Return external source choices from authored TEXT."
  (delq nil (mapcar #'gnosis-lecture--source-candidate (gnosis-org-bracket-links text))))

(defun gnosis-lecture--document-buffer-p (buffer)
  "Return non-nil when BUFFER is a live `documents-mode' buffer on a local file."
  (and (buffer-live-p buffer)
       (with-current-buffer buffer
         (and (derived-mode-p 'documents-mode)
              buffer-file-name
              (not (file-remote-p buffer-file-name))))))

(defun gnosis-lecture--visible-document-buffers ()
  "Return live local `documents-mode' buffers shown in windows, deduplicated."
  (delete-dups
   (cl-loop for window in (window-list nil 'no-minibuffer)
            for buffer = (window-buffer window)
            when (gnosis-lecture--document-buffer-p buffer)
            collect buffer)))

(defun gnosis-lecture--document-buffers ()
  "Return live local `documents-mode' buffers, visible windows first."
  (let* ((visible (gnosis-lecture--visible-document-buffers))
         (others (cl-loop for buffer in (buffer-list)
                          when (and (gnosis-lecture--document-buffer-p buffer)
                                    (not (memq buffer visible)))
                          collect buffer)))
    (append visible others)))

(defun gnosis-lecture--document-place (buffer)
  "Return (FILE . PAGE) for `documents-mode' BUFFER."
  (with-current-buffer buffer
    (cons (expand-file-name buffer-file-name) (documents-current-page))))

(defun gnosis-lecture--visible-document ()
  "Return (FILE . PAGE) for the first visible `documents-mode' buffer, or nil."
  (when-let* ((buffer (car (gnosis-lecture--visible-document-buffers))))
    (gnosis-lecture--document-place buffer)))

(defun gnosis-lecture--draft-position ()
  "Return insertion point at the end of this single draft's Parathema section."
  (save-restriction
    (widen)
    (let* ((document (org-element-parse-buffer))
           (sections (org-element-map document 'headline
                       (lambda (h)
                         (when (and (= (org-element-property :level h) 2)
                                    (equal (org-element-property :raw-value h) "Parathema"))
                           h)))))
      (unless (and (= (length (gnosis-export-parse-themata)) 1)
                   (= (length sections) 1))
        (user-error "Attach in a single thema draft with a Parathema section"))
      (org-element-property :end (car sections)))))

(defun gnosis-lecture--check (job)
  "Require JOB to retain its original draft and database."
  (let ((buffer (plist-get job :buffer)))
    (unless (and (buffer-live-p buffer)
                 (with-current-buffer buffer
                   (and (eq gnosis-lecture--job job)
                        (derived-mode-p 'gnosis-edit-mode)
                        (not buffer-file-name)
                        (= (buffer-chars-modified-tick) (plist-get job :tick)))))
      (user-error "Lecture draft changed; attach again"))
    (gnosis-assets-root (plist-get job :database))
    (with-current-buffer buffer (gnosis--draft-check-owner))))

(defun gnosis-lecture--cleanup (job)
  "Retire JOB and delete its private staging directory."
  (let ((buffer (plist-get job :buffer)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (when (eq gnosis-lecture--job job)
          (setq gnosis-lecture--job nil)
          (remove-hook 'kill-buffer-hook #'gnosis-lecture-cancel t)
          (remove-hook 'change-major-mode-hook #'gnosis-lecture-cancel t)
          (remove-hook 'after-set-visited-file-name-hook #'gnosis-lecture-cancel t)))))
  (when-let* ((directory (plist-get job :directory)))
    (when (file-directory-p directory) (delete-directory directory t))))

;;;###autoload
(defun gnosis-lecture-cancel ()
  "Cancel this draft's pending lecture attachment without changing its text."
  (interactive nil gnosis-edit-mode)
  (when gnosis-lecture--job
    (gnosis-lecture--cleanup gnosis-lecture--job)
    (message "Lecture attachment cancelled")))

(defun gnosis-lecture--publish (job image)
  "Publish IMAGE and append it to JOB's original Parathema."
  (gnosis-lecture--check job)
  (when-let* ((reader (plist-get job :reader))) (documents-check-reader reader))
  (unless (equal (plist-get job :digest)
                 (gnosis-lecture--digest (if-let* ((reader (plist-get job :reader)))
                                             (documents-reader-file reader)
                                           (plist-get job :file)) (plist-get job :document)))
    (user-error "Lecture source changed; attach again"))
  (let* ((citation (gnosis-lecture--source-citation (plist-get job :file) (plist-get job :page)))
         (reference (gnosis-image-import image nil citation)))
    (gnosis-lecture--check job)
    (when-let* ((reader (plist-get job :reader))) (documents-check-reader reader))
    (with-current-buffer (plist-get job :buffer)
      (save-excursion
        (save-restriction
          (widen)
          (goto-char (plist-get job :position))
          (atomic-change-group
            (insert (format "\n[[gnosis-image:%s]]\n%s\n" reference citation))))))
    reference))

(defun gnosis-lecture--read-source (file page)
  "Resolve local FILE and optional physical PAGE, prompting when nil.
Return (FILE PAGE DOCUMENT-P)."
  (let* ((visible (gnosis-lecture--visible-document))
         (chosen (or file
                     (if visible
                         (read-file-name
                          (format "Lecture image or document (default %s): "
                                  (file-name-nondirectory (car visible)))
                          (file-name-directory (car visible))
                          (car visible) t)
                       (read-file-name "Lecture image or document: " nil nil t))))
         (resolved (gnosis-lecture--file chosen))
         (document (documents-viewable-p resolved))
         (default-page (if (and visible (file-exists-p (car visible))
                                (file-equal-p resolved (car visible)))
                           (cdr visible)
                         1))
         (resolved-page (and document
                             (or page (read-number "Physical page (1-based): " default-page)))))
    (list resolved resolved-page document)))

(defun gnosis-lecture--stage-image (job)
  "Copy raster FILE of JOB into its staging directory and verify its digest."
  (let ((image (expand-file-name "image" (plist-get job :directory))))
    (copy-file (plist-get job :file) image)
    (unless (equal (plist-get job :digest) (gnosis-lecture--digest image))
      (user-error "Lecture image changed while copying; attach again"))
    image))

(defun gnosis-lecture--begin-job ()
  "Initialize and register a lecture attachment job for the current draft."
  (unless (derived-mode-p 'gnosis-edit-mode) (user-error "Open a Gnosis draft first"))
  (gnosis--draft-check-owner)
  (when gnosis-lecture--job (user-error "Lecture attachment pending; cancel it first"))
  (let ((job (list :buffer (current-buffer)
                   :database (gnosis--ensure-db)
                   :tick (buffer-chars-modified-tick)
                   :position (gnosis-lecture--draft-position)
                   :directory nil :file nil :page nil :document nil :reader nil :digest nil)))
    (setq gnosis-lecture--job job)
    (add-hook 'kill-buffer-hook #'gnosis-lecture-cancel nil t)
    (add-hook 'change-major-mode-hook #'gnosis-lecture-cancel nil t)
    (add-hook 'after-set-visited-file-name-hook #'gnosis-lecture-cancel nil t)
    job))

;;;###autoload
(defun gnosis-lecture-attach (&optional file page)
  "Attach local image FILE or physical document PAGE to this draft's Parathema.
Prompt for FILE and a 1-based physical PAGE when interactive, defaulting to a
visible `documents-mode' buffer when one is shown.  PNG and JPEG are copied to
managed storage.  Supported documents (PDF, EPUB, XPS, CBZ, etc.) are rendered
natively through `romacs-document-query'.  Only the illustration is bundled by
content export, never the original document."
  (interactive nil gnosis-edit-mode)
  (let ((job (gnosis-lecture--begin-job)))
    (unwind-protect
        (pcase-let ((`(,resolved ,resolved-page ,document) (gnosis-lecture--read-source file page)))
          (documents-call-with-reader
           (and document resolved)
           (lambda (reader)
             (gnosis-lecture--check job)
             (when (and document (not (and (integerp resolved-page) (> resolved-page 0))))
               (user-error "Physical page must be a positive integer"))
             (setf (plist-get job :file) resolved
                   (plist-get job :page) resolved-page
                   (plist-get job :document) document
                   (plist-get job :reader) reader
                   (plist-get job :digest) (gnosis-lecture--digest (if reader (documents-reader-file reader) resolved)
                                                                  document)
                   (plist-get job :directory) (make-temp-file "gnosis-lecture-" t))
             (let ((image (if document
                              (gnosis-lecture--render-page reader resolved-page
                                                           (plist-get job :directory))
                            (gnosis-lecture--stage-image job))))
               (gnosis-lecture--publish job image)
               (message (if document "Lecture page attached to Parathema"
                          "Lecture image attached to Parathema")))
             job)))
      (gnosis-lecture--cleanup job))))

(defun gnosis-lecture--pick-document (&optional prompt)
  "Return (FILE . PAGE) for an open document, asking with PROMPT if needed."
  (let ((pool (or (gnosis-lecture--visible-document-buffers)
                  (gnosis-lecture--document-buffers))))
    (unless pool (user-error "No open document buffer"))
    (if (null (cdr pool))
        (gnosis-lecture--document-place (car pool))
      (let* ((choices (cl-loop for buf in pool for index from 1
                               for place = (gnosis-lecture--document-place buf)
                               collect (cons (format "[%d] %s (page %d)"
                                                     index (buffer-name buf) (cdr place))
                                             place)))
             (picked (completing-read (or prompt "Attach page from document: ") choices nil t)))
        (or (cdr (assoc picked choices)) (user-error "No document selected"))))))

;;;###autoload
(defun gnosis-lecture-insert-citation ()
  "Cite the page being read in a visible or open document."
  (interactive nil org-mode)
  (pcase-let ((`(,file . ,page) (gnosis-lecture--pick-document "Cite page from document: ")))
    (insert (gnosis-lecture--source-citation file page))))

;;;###autoload
(defun gnosis-lecture-attach-from-document ()
  "Attach the current page of a visible or open `documents-mode' buffer.
When a single document buffer is visible, attach its current page without
prompting; otherwise choose among open document buffers."
  (interactive nil gnosis-edit-mode)
  (unless (derived-mode-p 'gnosis-edit-mode) (user-error "Open a Gnosis draft first"))
  (gnosis--draft-check-owner)
  (when gnosis-lecture--job (user-error "Lecture attachment pending; cancel it first"))
  (let* ((buffer (current-buffer))
         (tick (buffer-chars-modified-tick))
         (place (gnosis-lecture--pick-document)))
    (unless (and (eq buffer (current-buffer))
                 (derived-mode-p 'gnosis-edit-mode)
                 (= (buffer-chars-modified-tick) tick))
      (user-error "Lecture draft changed; attach again"))
    (gnosis-lecture-attach (car place) (cdr place))))

(provide 'gnosis-lecture)
;;; gnosis-lecture.el ends here
