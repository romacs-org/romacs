;;; gnosis-test-lecture.el --- Lecture attachments and portability -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; Native draft, native MuPDF document rendering, `documents-mode' citation
;; bridging, and immutable media exchange regressions.

;;; Code:

(require 'ert)
(require 'documents)
(require 'gnosis-test-helpers)
(require 'gnosis-lecture)
(require 'gnosis-export-import)
(require 'gnosis-review)

(defun gnosis-test-lecture--png ()
  "Return a tiny original RGB PNG in the disposable test directory."
  (let ((file (expand-file-name "Διάλεξη [image] #51.png" gnosis-dir))
        (coding-system-for-write 'no-conversion))
    (with-temp-file file
      (set-buffer-multibyte nil)
      (insert (base64-decode-string
               "iVBORw0KGgoAAAANSUhEUgAAAAgAAAAGCAIAAABxZ0isAAAAEUlEQVR4nGP4UKGBFTEMpAQAIGBLAbAg65EAAAAASUVORK5CYII=")))
    file))

(defun gnosis-test-lecture--pdf (&optional name)
  "Write a three-page PDF fixture in `gnosis-dir' and return its path.
Page 1 is portrait (600x800), page 2 is landscape (800x500), and page 3 is
tall portrait (200x1200)."
  (let* ((file (expand-file-name (or name "lecture.pdf") gnosis-dir))
         (page (lambda (text)
                 (let ((content (format "BT /F1 24 Tf 36 300 Td (%s) Tj ET" text)))
                   (format "<< /Length %d >>\nstream\n%s\nendstream" (length content) content))))
         (objects
          (list "<< /Type /Catalog /Pages 2 0 R >>"
                "<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R] /Count 3 >>"
                "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 800] /Contents 6 0 R /Resources << /Font << /F1 9 0 R >> >> >>"
                "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 800 500] /Contents 7 0 R /Resources << /Font << /F1 9 0 R >> >> >>"
                "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 1200] /Contents 8 0 R /Resources << /Font << /F1 9 0 R >> >> >>"
                (funcall page "Portrait page")
                (funcall page "Landscape page")
                (funcall page "Tall page")
                "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"))
         (offsets nil)
         (coding-system-for-write 'binary))
    (with-temp-file file
      (set-buffer-multibyte nil)
      (insert "%PDF-1.4\n")
      (cl-loop for object in objects for n from 1
               do (push (1- (point)) offsets)
               (insert (format "%d 0 obj\n%s\nendobj\n" n object)))
      (let ((xref (1- (point))))
        (insert (format "xref\n0 %d\n0000000000 65535 f \n" (1+ (length offsets))))
        (dolist (offset (nreverse offsets))
          (insert (format "%010d 00000 n \n" offset)))
        (insert (format "trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n"
                        (1+ (length offsets)) xref))))
    file))

(defmacro gnosis-test-lecture--draft (&rest body)
  "Run BODY in an owned native draft."
  (declare (indent 0) (debug t))
  `(with-temp-buffer
     (gnosis-edit-mode)
     (setq gnosis--draft-db gnosis-db)
     (gnosis-export--insert-thema "NEW" "basic" "Question" "Hint" "Answer" "Explanation")
     ,@body))

(defun gnosis-test-lecture--retired (job)
  "Assert that JOB owns no live attachment resources in the current draft."
  (should-not gnosis-lecture--job)
  (when-let* ((directory (plist-get job :directory)))
    (should-not (file-exists-p directory))))

(defun gnosis-test-lecture--attached ()
  "Return the draft's one attached (REFERENCE FILE PAGE)."
  (let* ((text (nth 5 (car (gnosis-export-parse-themata))))
         (references (gnosis-image-references text))
         (sources (gnosis-lecture-sources text)))
    (should (= 1 (length references) (length sources)))
    (cons (car references) (gnosis-lecture--target (cddar sources)))))

;;; Attaching

(ert-deftest gnosis-lecture-image-save-reopen ()
  "An image, or a link to one, survives saving and reopening its thema."
  (dolist (name '(nil "linked.png"))
    (gnosis-test-with-db
     (let ((file (gnosis-test-lecture--png)))
       (when name
         ;; Relative, so the link's own size (its target's name) is not the image's.
         (setq name (expand-file-name name gnosis-dir))
         (make-symbolic-link (file-name-nondirectory file) name)
         (setq file name))
       (gnosis-test-lecture--draft
        (goto-char (point-max))
        (insert "** Accepted aliases\n- Other\n")
        (narrow-to-region (point-min) (1+ (point-min)))
        (should (eq (key-binding (kbd "C-c C-l")) #'gnosis-lecture-attach))
        (gnosis-test-lecture--retired (gnosis-lecture-attach file))
        (widen)
        (let* ((thema (car (gnosis-export-parse-themata)))
               (attached (gnosis-test-lecture--attached)))
          (should (equal (cdr attached) (list file nil)))
          (should (equal (alist-get 'source (gnosis-image-resolve (car attached)))
                         (gnosis-lecture--citation file nil)))
          (should (equal (list "Question" '("Answer") '("Other"))
                         (list (nth 2 thema) (nth 4 thema) (nth 8 thema))))
          (should (string-prefix-p "Explanation" (nth 5 thema)))
          (gnosis-save-thema thema)
          (let ((inhibit-read-only t)) (erase-buffer))
          (gnosis-export--insert-themata (gnosis-select 'id 'themata nil t))
          (should (equal (nthcdr 2 thema)
                         (nthcdr 2 (car (gnosis-export-parse-themata)))))))))))

(ert-deftest gnosis-lecture-attaches-document-pages ()
  "Portrait, landscape, tall and non-PDF pages fit the image bound."
  (gnosis-test-with-db
   (let ((pdf (gnosis-test-lecture--pdf "Διάλεξη [slides].pdf"))
         (fb2 (expand-file-name "notes.fb2" gnosis-dir)))
     (with-temp-file fb2
       (insert "<?xml version=\"1.0\" encoding=\"utf-8\"?>"
               "<FictionBook xmlns=\"http://www.gribuser.ru/xml/fictionbook/2.0\">"
               "<body><section><p>Renal physiology</p></section></body></FictionBook>"))
     (pcase-dolist (`(,file ,page) `((,pdf 1) (,pdf 2) (,pdf 3) (,fb2 1)))
       (ert-info ((format "%s page %d" file page))
         (gnosis-test-lecture--draft
          (gnosis-test-lecture--retired (gnosis-lecture-attach file page))
          (let* ((attached (gnosis-test-lecture--attached))
                 (scene (gnosis-image-resolve (car attached))))
            (should (equal (cdr attached) (list file page)))
            (should (equal (alist-get 'source scene) (gnosis-lecture--citation file page)))
            (should (<= 1700 (max (alist-get 'width scene) (alist-get 'height scene))
                        gnosis-lecture--max-edge))))))))
  (should (= 16 (gnosis-lecture--render-width 64 20000 1800 t))))

(ert-deftest gnosis-lecture-attach-from-open-documents ()
  "The visible document, its page and its password are the defaults."
  (gnosis-test-with-db
   (let* ((documents-database (expand-file-name "documents.sqlite" gnosis-dir))
          (first (gnosis-test-lecture--pdf "first.pdf"))
          (second (gnosis-test-lecture--pdf "second.pdf"))
          (buffers (list (find-file-noselect first) (find-file-noselect second)))
          (query (symbol-function 'romacs-document-query))
          visible defaults)
     (unwind-protect
         (cl-letf (((symbol-function 'gnosis-lecture--visible-document-buffers)
                    (lambda () visible))
                   ((symbol-function 'romacs-document-query)
                    (lambda (path password request)
                      (when (and (equal path second) (not (equal password "secret-pass")))
                        (signal 'document-error '("document requires a password")))
                      (funcall query path nil request)))
                   ((symbol-function 'completing-read)
                    (lambda (_prompt choices &rest _) (caar (last choices))))
                   ((symbol-function 'read-file-name)
                    (lambda (_prompt _dir default _mustmatch) (push default defaults) first))
                   ((symbol-function 'read-number)
                    (lambda (_prompt default) (push default defaults) default)))
           (cl-loop for buffer in buffers for page in '(3 2)
                    do (with-current-buffer buffer
                         (should (derived-mode-p 'documents-mode))
                         (documents-goto-page page)))
           (with-current-buffer (cadr buffers) (setq documents--password "secret-pass"))
           (pcase-dolist (`(,shown ,command ,attached ,asked)
                          `((,(cdr buffers) gnosis-lecture-attach-from-document (,second 2) nil)
                            (,buffers gnosis-lecture-attach-from-document (,second 2) nil)
                            (,buffers gnosis-lecture-attach (,first 3) (3 ,first))
                            ;; Another file than the visible one starts at page 1.
                            (,(cdr buffers) gnosis-lecture-attach (,first 1) (1 ,second))))
             (ert-info ((format "%s showing %S" command shown))
               (setq visible shown defaults nil)
               (gnosis-test-lecture--draft
                (call-interactively command)
                (should (equal attached (cdr (gnosis-test-lecture--attached))))
                (should (equal asked defaults))))))
       (mapc #'kill-buffer buffers)))))

(ert-deftest gnosis-lecture-attaches-a-source-over-100-mib ()
  "A document is identified without reading it whole; a huge image is refused unread."
  (gnosis-test-with-db
   (let ((pdf (gnosis-test-lecture--pdf "atlas.pdf"))
         (png (gnosis-test-lecture--png))
         (attributes (symbol-function 'file-attributes))
         (insert-literally (symbol-function 'insert-file-contents-literally))
         read)
     (cl-letf (((symbol-function 'file-attributes)
                (lambda (file &rest args)
                  (let ((result (copy-sequence (apply attributes file args))))
                    (when (and result (member (file-truename file)
                                              (mapcar #'file-truename (list pdf png))))
                      (setf (nth 7 result) (* 400 1024 1024)))
                    result)))
               ((symbol-function 'insert-file-contents-literally)
                (lambda (file &rest args)
                  (push (file-truename file) read)
                  (apply insert-literally file args))))
       (should (equal (gnosis-lecture--digest pdf t) (documents-store-identity pdf)))
       (setq read nil)
       (should-error (gnosis-lecture--digest png) :type 'user-error)
       (should-not (member (file-truename png) read))
       (gnosis-test-lecture--draft
        (gnosis-lecture-attach pdf 1)
        (should (equal (list pdf 1) (cdr (gnosis-test-lecture--attached)))))))))

;;; Refusing

(ert-deftest gnosis-lecture-failed-attachment-preserves-draft ()
  "Bad input, failed rendering, quitting and a changing source leave nothing."
  (gnosis-test-with-db
   (let* ((pdf (gnosis-test-lecture--pdf))
          (png (gnosis-test-lecture--png))
          (bad (expand-file-name "bad.pdf" gnosis-dir))
          (query (symbol-function 'romacs-document-query))
          (copy (symbol-function 'copy-file))
          fault job)
     (with-temp-file bad (insert "%PDF-invalid"))
     (cl-letf (((symbol-function 'romacs-document-query)
                (lambda (path password request)
                  (when (eq 'picture (car request))
                    (setq job gnosis-lecture--job)
                    (pcase fault
                      ('error (signal 'document-error '("Render failed")))
                      ('quit (signal 'quit nil))))
                  (prog1 (funcall query path password request)
                    (when (and (eq fault 'drift) (eq 'picture (car request)))
                      (write-region "\n% modified\n" nil path t 'silent)))))
               ((symbol-function 'copy-file)
                (lambda (from to &rest args)
                  (setq job gnosis-lecture--job)
                  (apply copy from to args)
                  (when (eq fault 'drift) (with-temp-file to (insert "replacement"))))))
       (gnosis-test-lecture--draft
        (let ((before (buffer-string)))
          (pcase-dolist (`(,file ,page ,what)
                         `((,pdf 0) (,pdf -1) (,pdf 1.5) (,pdf 4) (,bad 1)
                           ("/ssh:host:/lecture.pdf" 1) (,(concat bad "-missing") 1)
                           (,pdf 2 error) (,pdf 2 quit) (,pdf 2 drift) (,png nil drift)))
            (ert-info ((format "%s %s %s" file page what))
              (setq fault what job nil)
              (should (eq (if (eq what 'quit) 'quit 'user-error)
                          (condition-case err (gnosis-lecture-attach file page)
                            ((error quit) (car err)))))
              (should (eq (and what t) (and job t)))
              (should (equal before (buffer-string)))
              (gnosis-test-lecture--retired job)
              (should-not (file-exists-p (gnosis-assets-root))))))
        ;; The same draft can attach afterwards.
        (setq fault nil)
        (gnosis-lecture-attach pdf 2)
        (should (equal (list pdf 2) (cdr (gnosis-test-lecture--attached)))))))))

(ert-deftest gnosis-lecture-prompts-cannot-retarget-draft ()
  "Editing the draft while a prompt is open refuses the attachment."
  (gnosis-test-with-db
   (let* ((documents-database (expand-file-name "documents.sqlite" gnosis-dir))
          (buffers (mapcar (lambda (name) (find-file-noselect (gnosis-test-lecture--pdf name)))
                           '("one.pdf" "two.pdf")))
          (edit (lambda () (goto-char (point-max)) (insert "new text"))))
     (unwind-protect
         (cl-letf (((symbol-function 'read-file-name)
                    (lambda (&rest _) (funcall edit) (gnosis-test-lecture--png)))
                   ((symbol-function 'completing-read)
                    (lambda (_prompt choices &rest _) (funcall edit) (caar choices))))
           (dolist (command '(gnosis-lecture-attach gnosis-lecture-attach-from-document))
             (ert-info ((symbol-name command))
               (gnosis-test-lecture--draft
                (should-error (call-interactively command) :type 'user-error)
                (should-not (gnosis-image-references (buffer-string)))
                (should-not gnosis-lecture--job)))))
       (mapc #'kill-buffer buffers))
     (gnosis-test-lecture--draft
      (should-error (call-interactively #'gnosis-lecture-attach-from-document)
                    :type 'user-error)))))

(ert-deftest gnosis-lecture-late-publication-refuses-owner-changes ()
  (gnosis-test-with-db
   (let ((file (gnosis-test-lecture--png)) (owner gnosis-db) (other-dir gnosis-dir))
     (gnosis-test-with-db
      (let ((other gnosis-db) (gnosis-db owner) (gnosis-dir other-dir))
        (dolist (change '(edit mode file cancel database))
          (ert-info ((symbol-name change))
            (gnosis-test-lecture--draft
             (let ((job (list :buffer (current-buffer) :database gnosis-db
                              :tick (buffer-chars-modified-tick) :position (point-max)
                              :file file :digest (gnosis-lecture--digest file))))
               (setq gnosis-lecture--job job)
               (pcase change
                 ('edit (insert "successor"))
                 ('mode (text-mode))
                 ('file (setq buffer-file-name (expand-file-name "other.org" gnosis-dir)))
                 ('cancel (gnosis-lecture-cancel)))
               (let ((before (buffer-string))
                     (gnosis-db (if (eq change 'database) other owner)))
                 (should-error (gnosis-lecture--publish job file))
                 (should (equal before (buffer-string)))
                 (set-buffer-modified-p nil)))))))))))

;;; Source links

(ert-deftest gnosis-lecture-source-links ()
  "Lecture, docview and pdfview links decode; unusable ones are refused."
  (let* ((file "/tmp/Διάλεξη [physical pages] #51.pdf")
         (home (abbreviate-file-name (expand-file-name "~/renal.pdf")))
         (targets (lambda (text) (mapcar (lambda (source) (gnosis-lecture--target (cddr source)))
                                         (gnosis-lecture-sources text)))))
    (should (equal (list (list file 2) (list file nil) (list (expand-file-name home) 2)
                         '("/tmp/a.pdf" 3) '("/tmp/a.pdf" 1) '("/tmp/a.pdf" nil))
                   (funcall targets
                            (concat (gnosis-lecture--citation file 2) "\n"
                                    (gnosis-lecture--citation file nil) "\n"
                                    (format "[[docview:%s::2][Renal, p. 2]]\n" home)
                                    "[[docview:/tmp/a.pdf::3++1.5][p. 3]]\n"
                                    "[[pdfview:/tmp/a.pdf::1][p. 1]]\n"
                                    "[[docview:/tmp/a.pdf][A]]\n"
                                    "[[docview:relative.pdf::2][Bad relative]]\n"
                                    "[[docview:/ssh:host:/tmp/remote.pdf::2][Bad remote]]\n"
                                    "[[docview:/tmp/zero.pdf::0][Bad page]]\n"))))
    ;; Both ways of citing one page are the same source.
    (should (= 1 (length (delete-dups (gnosis-lecture-sources
                                       (concat (format "[[docview:%s::2][Doc]]\n" home)
                                               (gnosis-lecture--citation
                                                (expand-file-name home) 2)))))))
    (dolist (bad '("0:/ssh:host:/tmp/file.pdf" "2:relative.pdf" "bad"
                   "docview:/ssh:host:/tmp/file.pdf::2" "docview:relative.pdf::2"
                   "docview:/tmp/file.pdf::0"))
      (ert-info (bad)
        (should-error (gnosis-lecture--target bad) :type 'user-error)))))

(ert-deftest gnosis-lecture-open-cited-page ()
  "Following a citation, directly or from a node, shows its page."
  (gnosis-test-with-db
   (let* ((pdf (gnosis-test-lecture--pdf "anatomy.pdf"))
          (link (format "docview:%s::2" (abbreviate-file-name pdf)))
          (documents-database (expand-file-name "documents.sqlite" gnosis-dir))
          (shown (lambda ()
                   (should (derived-mode-p 'documents-mode))
                   (prog1 (list buffer-file-name (documents-current-page))
                     (kill-buffer)))))
     (gnosis-add-thema-fields "basic" "Question" nil '("Answer")
                              (format "[[%s][Cited, p. 2]]" link) nil 0 nil nil 301)
     (gnosis-lecture-open (gnosis-lecture--path pdf 3))
     (should (equal (list pdf 3) (funcall shown)))
     (gnosis-lecture-open link)
     (should (equal (list pdf 2) (funcall shown)))
     (cl-letf (((symbol-function 'completing-read)
                (lambda (&rest _) (ert-fail "Sole docview source prompted"))))
       (let ((entry (gnosis-view-linked-node 301 #'ignore)))
         (unwind-protect (should (equal (list pdf 2) (funcall shown)))
           (gnosis-link-view--cleanup entry))))
     ;; An original that lost the page is refused before navigating.
     (cl-letf (((symbol-function 'find-file) (lambda (&rest _) (ert-fail "Navigated"))))
       (dolist (path (list (gnosis-lecture--path pdf 4) (format "docview:%s::4" pdf)))
         (should-error (gnosis-lecture-open path) :type 'gnosis-lecture-error))))))

;;; Exchange

(ert-deftest gnosis-lecture-exchange-bundles-only-the-raster ()
  "An export carries the illustration, not the original; damage is refused."
  (gnosis-test-with-db
   (let* ((file (gnosis-test-lecture--png))
          (copy (expand-file-name "image.png" gnosis-dir))
          (export (expand-file-name "portable.gnosis" gnosis-dir))
          (bad (expand-file-name "bad.gnosis" gnosis-dir)))
     (copy-file file copy)
     (let* ((citation (gnosis-lecture--citation file 2))
            (reference (gnosis-image-import copy nil citation))
            (text (format "[[gnosis-image:%s]]\n%s" reference citation))
            (id (gnosis-test--add-basic-thema "Question" "Answer" nil text)))
       (gnosis-export-db export nil nil t)
       (should (= 5 (gnosis-import--format-version export)))
       (delete-file file)
       (gnosis-test-with-db
        (dolist (sql '("UPDATE gnosis_media SET raster = 'broken'"
                       "UPDATE gnosis_media SET reference = '../image.json'"
                       "DELETE FROM gnosis_media"))
          (ert-info (sql)
            (copy-file export bad t)
            (let ((db (sqlite-open bad)))
              (unwind-protect (sqlite-execute db sql) (sqlite-close db)))
            (should-error (gnosis-import--diff bad))
            (should-not (gnosis-select '* 'themata))
            (should-not (file-exists-p (gnosis-assets-root)))))
        (let ((diff (gnosis-import--diff export)))
          (should-not (file-exists-p (gnosis-assets-root)))
          (gnosis-import--apply-changes export (list id) nil (nth 2 diff) (nth 3 diff))
          (should (equal text (gnosis-get 'parathema 'extras `(= id ,id))))
          (should (gnosis-image-resolve reference))
          (should-error (gnosis-lecture-open (cddar (gnosis-lecture-sources text)))
                        :type 'gnosis-lecture-error)
          (should-not (gnosis-select '* 'review-events))
          (should-not (gnosis-select '* 'practice-encounters))))))))

(provide 'gnosis-test-lecture)
;;; gnosis-test-lecture.el ends here
