;;; romacs-checkpoint-proof-tests.el --- An image goes only on proof  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A session lets go of an image only when each unsaved text in it is
;; proved to be in a buffer of its own that its own image holds, and an
;; image holds what is true when it is written, whatever ran meanwhile.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-checkpoint-test-support)
(require 'warm-restart-capture)

(defun rcp--restore-view (_file name data)
  "The view NAME back, its field from DATA."
  (rct--view name (plist-get data :field)))

(defmacro rcp--with (restore &rest body)
  "Run BODY with a private directory, views coming back by RESTORE."
  (declare (indent 1))
  `(rct--with
     (let* ((warm-restart-directory rct-root) (inhibit-message t) (warning-minimum-log-level :emergency)
            (desktop-buffer-mode-handlers (cons (cons 'rct-view-mode ,restore) desktop-buffer-mode-handlers)))
       ,@body)))

(defun rcp--buffers () (seq-remove (lambda (b) (memq b rct-before)) (buffer-list)))

(defun rcp--copies (text)
  "How many of the test's buffers hold TEXT, in their text or as a view's data."
  (cl-count-if (lambda (buffer)
                 (with-current-buffer buffer
                   (or (string-search text (buffer-string)) (and rct-typed (string-search text rct-typed)))))
               (rcp--buffers)))

(defun rcp--left (text)
  "The images on the disk holding TEXT."
  (cl-count-if (lambda (file) (string-search text (rct--bytes file)))
               (append (directory-files-recursively rct-root "\\.image\\'"))))

(defun rcp--image (name pid age)
  "This session's buffers as the image of PID, gone AGE seconds ago; NAME
`claiming' when PID had restored it."
  (let* ((dead (rct--crash)) (file (expand-file-name (format "%s-%d-1.image" name pid) romacs-checkpoint-directory)))
    (rename-file dead file)
    (set-file-times file (time-subtract nil age))
    file))

(defun rcp--lose () (mapc #'rct--forget (cl-remove-if-not #'buffer-live-p (rcp--buffers))))

;;;; Proof

(ert-deftest romacs-checkpoint-proof-two-texts-of-one-buffer-both-come-back ()
  ;; Under one name, or renamed between the images: two buffers of one id.
  (dolist (renamed '(nil t))
    (rcp--with #'rcp--restore-view
      (let ((buffer (rct--text "rcp-one" "DRAFT1")))
        (rcp--image "checkpoint" 99999998 60)
        (with-current-buffer buffer
          (when renamed (rename-buffer "rcp-new"))
          (erase-buffer)
          (insert "DRAFT2"))
        (rcp--image "checkpoint" 99999997 10)
        (rcp--lose)
        (romacs-checkpoint-recover)
        (dolist (text '("DRAFT1" "DRAFT2"))
          (should (= 1 (rcp--copies text)))
          (should (= 1 (rcp--left text))))
        (should-not (romacs-checkpoint-stale))
        ;; The image they went to is one the next session can read.
        (should (= 2 (length (rct--records romacs-checkpoint--file))))))))

(ert-deftest romacs-checkpoint-proof-an-image-no-reader-takes-is-not-written ()
  (rcp--with #'rcp--restore-view
    (let ((id (with-current-buffer (rct--text "rcp-one" "DRAFT1") (warm-restart--buffer-id))))
      (romacs-checkpoint-now)
      (with-current-buffer (rct--text "rcp-two" "DRAFT2") (setq warm-restart-buffer-id (cons id (current-buffer))))
      (should-error (romacs-checkpoint-now))
      (should (equal (rct--names romacs-checkpoint--file) '("rcp-one"))))))

(defun rcp--cut-short (n)
  "Recover, the session ending as it lets go of the image N."
  (let ((discard (symbol-function 'warm-restart--discard-image)) (gone 0))
    (catch 'ended
      (cl-letf (((symbol-function 'warm-restart--discard-image)
                 (lambda (file) (if (= (cl-incf gone) n) (throw 'ended t) (funcall discard file)))))
        (romacs-checkpoint-recover)))))

(defun rcp--next-session ()
  "End this session where it stands: its images another's, its buffers lost."
  (cl-loop for name in (rct--directory-files) for pid from 99999990
           for file = (expand-file-name name romacs-checkpoint-directory)
           do (rename-file file (expand-file-name (format "claiming-%d-1-%s" pid (romacs-checkpoint--original-name name))
                                                  romacs-checkpoint-directory)))
  (rct--disown)
  (rcp--lose))

(ert-deftest romacs-checkpoint-proof-a-recovery-cut-short-loses-nothing ()
  ;; The text came back beside its buffer, another by now, and is in this
  ;; session's image under that one's name and id.
  (dolist (make (list #'rct--text #'rct--view))
    (rcp--with #'rcp--restore-view
      (let ((id "99999998-1-1"))
        (pcase-dolist (`(,text ,name ,age) '(("DRAFT1" "claiming-99999998-1-a.image" 60) ("DRAFT2" "claiming-99999997-1-b.image" 10)))
          (with-current-buffer (funcall make "rcp-one" text) (setq warm-restart-buffer-id (cons id (current-buffer))))
          (let ((file (expand-file-name name (romacs-checkpoint--private-directory))))
            (warm-restart-write nil file)
            (set-file-times file (time-subtract nil age)))
          (rcp--lose)))
      (rcp--cut-short 2)
      (rcp--next-session)
      (romacs-checkpoint-recover)
      ;; Nothing but its text says that the one beside it came of the older
      ;; image, and that is no proof: it is back once more.
      (should (= 2 (rcp--copies "DRAFT1")))
      (should (= 1 (rcp--copies "DRAFT2")))
      (should-not (romacs-checkpoint-stale)))))

(defun rcp--typed (name text &optional file)
  "A buffer NAME with TEXT typed in it, visiting a new file when FILE."
  (if (not file) (rct--text name text)
    (with-current-buffer (find-file-noselect (rct--file name "disk\n")) (erase-buffer) (insert text) (current-buffer))))

(ert-deftest romacs-checkpoint-proof-equal-text-is-no-proof ()
  ;; Two buffers with one text are two, whatever each came back as.
  (dolist (case '((nil nil) (nil t) (t nil) (t t) (t t changed) (nil nil bytes)))
    (pcase-let ((`(,older ,newer ,how) case) (text "SAME\316\273"))
      (rcp--with #'rcp--restore-view
        (with-current-buffer (rcp--typed "rcp-older" "" older)
          (when (eq how 'bytes) (set-buffer-multibyte nil))
          (insert (if (eq how 'bytes) (string-to-unibyte text) (decode-coding-string text 'utf-8))))
        (rcp--image "checkpoint" 99999998 60)
        (rcp--lose)
        (rcp--typed "rcp-newer" (decode-coding-string text 'utf-8) newer)
        (rcp--image "checkpoint" 99999997 10)
        (rcp--lose)
        ;; It comes back beside its file then, visiting none.
        (when (eq how 'changed) (rct--file "rcp-newer" "changed\n"))
        (romacs-checkpoint-recover)
        (ert-info ((format "%S" case))
          (should (= 2 (rcp--copies "SAME")))
          (should (with-current-buffer "rcp-older" (string-search "SAME" (buffer-string))))
          (should (eq (eq how 'bytes) (not (buffer-local-value 'enable-multibyte-characters (get-buffer "rcp-older")))))
          (should (= 2 (length (rct--records romacs-checkpoint--file))))
          (should-not (romacs-checkpoint-stale)))))))

(ert-deftest romacs-checkpoint-proof-a-namesake-with-the-same-text-is-another ()
  ;; Typed here before the restore came to it.
  (rcp--with #'rcp--restore-view
    (rct--text "rcp-one" "DRAFT")
    (let ((image (warm-restart-write)))
      (rcp--lose)
      (rct--text "rcp-one" "DRAFT")
      (warm-restart-restore-image image)
      (should (= 2 (rcp--copies "DRAFT")))
      (should (= 2 (length (rct--records romacs-checkpoint--file)))))))

(ert-deftest romacs-checkpoint-proof-a-name-is-no-buffer-s-identity ()
  ;; What is restored lands neither in a file's buffer that has its name,
  ;; nor beside its own file since some other buffer has that.
  (rcp--with #'rcp--restore-view
    (rct--text "rcp-one" "DRAFT")
    (let ((image (warm-restart-write)) (file (rct--file "rcp-one" "disk\n")))
      (rcp--lose)
      (find-file-noselect file)
      (warm-restart-restore-image image)
      (should (equal (with-current-buffer (get-file-buffer file) (buffer-string)) "disk\n"))
      (should (= 1 (rcp--copies "DRAFT")))))
  (rcp--with #'rcp--restore-view
    (let ((file (buffer-file-name (rcp--typed "rcp-one" "DRAFT" t))) (image (warm-restart-write)))
      (rcp--lose)
      (rct--text "rcp-one" "OTHER")
      (warm-restart-restore-image image)
      (should (equal (with-current-buffer (get-file-buffer file) (buffer-string)) "DRAFT"))
      (should (= 1 (rcp--copies "OTHER"))))))

(ert-deftest romacs-checkpoint-proof-a-text-two-buffers-share-is-not-replaced ()
  ;; An unmodified namesake is filled, but not one that is an indirect
  ;; buffer, of a file or of none, nor one that is another's base.
  (dolist (names '(("real.txt" "rcp-one" t) ("rcp-base" "rcp-one" nil) ("rcp-one" "rcp-view" nil)))
    (rcp--with #'rcp--restore-view
      (rct--text "rcp-one" "DRAFT")
      (pcase-let ((image (warm-restart-write)) (`(,name ,view ,file) names))
        (rcp--lose)
        (let ((base (rcp--typed name "SHARED\n" file)))
          (with-current-buffer base (if file (save-buffer) (set-buffer-modified-p nil)))
          (setq view (make-indirect-buffer base view t))
          (warm-restart-restore-image image)
          (ert-info ((format "%S" names))
            (should (equal (with-current-buffer base (buffer-string)) "SHARED\n"))
            (should-not (or (buffer-modified-p base) (buffer-modified-p view)))
            (should (= 2 (rcp--copies "SHARED")))
            (should (= 1 (rcp--copies "DRAFT")))
            (should-not (romacs-checkpoint-stale)))
          (kill-buffer view))))))

(ert-deftest romacs-checkpoint-proof-typed-text-read-only-since-is-proved-too ()
  (rcp--with #'rcp--restore-view
    (with-current-buffer (rct--text "rcp-one" "DRAFT") (setq buffer-read-only t))
    (let ((image (warm-restart-write)))
      (rcp--lose)
      ;; No checkpoint can hold it: the image stays.
      (cl-letf (((symbol-function 'romacs-checkpoint-now) (lambda (&rest _) (error "Disk full"))))
        (warm-restart-restore-image image))
      (should (= 1 (rcp--copies "DRAFT")))
      (should (= 1 (rcp--left "DRAFT")))
      (rcp--lose)
      (rcp--next-session)
      (romacs-checkpoint-recover)
      (should (= 1 (rcp--copies "DRAFT")))
      (should-not (romacs-checkpoint-stale))
      (should (equal (mapcar (lambda (r) (plist-get r :name)) (rct--records romacs-checkpoint--file)) '("rcp-one"))))))

(ert-deftest romacs-checkpoint-proof-a-half-made-indirect-buffer-goes ()
  (rcp--with #'rcp--restore-view
    (let ((base (rct--text "rcp-one" "DRAFT")) (modes (symbol-function 'warm-restart--initialize-modes)))
      (make-indirect-buffer base "rcp-view" t)
      (let ((image (warm-restart-write)))
        (kill-buffer "rcp-view")
        (rcp--lose)
        (cl-letf (((symbol-function 'warm-restart--initialize-modes)
                   (lambda (&rest args) (if (buffer-base-buffer) (error "No mode") (apply modes args)))))
          (warm-restart-restore-image image))
        (should-not (get-buffer "rcp-view"))
        (should (= 1 (rcp--copies "DRAFT")))
        (should (cl-some (lambda (p) (equal (plist-get p :reason) "No mode")) (plist-get warm-restart-last-report :problems)))))))

(ert-deftest romacs-checkpoint-proof-a-tick-is-no-text-s-identity ()
  ;; The buffer this session's image holds was killed, and another version
  ;; of it comes back with as many changes.
  (rcp--with #'rcp--restore-view
    (let ((id "99999998-1-1"))
      (pcase-dolist (`(,text ,pid ,age) '(("DRAFT1" 99999998 60) ("DRAFT2" 99999997 10)))
        (with-current-buffer (rct--text "rcp-one" text) (setq warm-restart-buffer-id (cons id (current-buffer))))
        (rcp--image "checkpoint" pid age)
        (rcp--lose))
      (let ((older (expand-file-name "checkpoint-99999998-1.image" romacs-checkpoint-directory)))
        (rename-file older (concat older ".away"))
        (romacs-checkpoint-recover)
        (rename-file (concat older ".away") older)
        (rcp--lose)
        (romacs-checkpoint-recover)
        (should (= 1 (rcp--copies "DRAFT1")))
        (should (= 1 (rcp--left "DRAFT1")))))))

(ert-deftest romacs-checkpoint-proof-a-buffer-restored-over-holds-the-new-text-alone ()
  (rcp--with #'rcp--restore-view
    (let ((file (buffer-file-name (rcp--typed "rcp-one" "DRAFT1" t))) (restore (symbol-function 'warm-restart--restore-one))
          (reset nil))
      (with-current-buffer (rct--text "rcp-two" "DRAFT2") (setq buffer-file-name file))
      (let ((image (warm-restart-write)))
        (rcp--lose)
        (cl-letf (((symbol-function 'warm-restart--restore-one)
                   (lambda (&rest args)
                     (prog1 (apply restore args)
                       (when-let* ((buffer (and (not reset) (get-file-buffer file))))
                         (setq reset t)
                         (with-current-buffer buffer (set-buffer-modified-p nil)))))))
          (warm-restart-restore-image image))
        (dolist (text '("DRAFT1" "DRAFT2")) (should (= 1 (rcp--left text))))))))

(ert-deftest romacs-checkpoint-proof-one-text-in-two-images-comes-back-once ()
  (rcp--with #'rcp--restore-view
    (rct--text "rcp-one" "DRAFT")
    (let ((older (rcp--image "claiming" 99999998 60)))
      (copy-file older (expand-file-name "checkpoint-99999997-1.image" romacs-checkpoint-directory)))
    (rcp--lose)
    (romacs-checkpoint-recover)
    (should (= 1 (rcp--copies "DRAFT")))
    (should-not (romacs-checkpoint-stale))))

(ert-deftest romacs-checkpoint-proof-a-view-that-comes-back-otherwise-is-no-holder ()
  ;; Its package lost the field, put another text there, or shortened it.
  (dolist (back '(nil "other" "DRA" "DRAFT and more"))
    (rcp--with (lambda (_file name _data) (rct--view name back))
      (rct--view "rcp-one" "DRAFT")
      (let ((image (warm-restart-write)))
        (rcp--lose)
        (warm-restart-restore-image image)
        ;; Beside it then, held like any other unsaved text.
        (should (cl-some (lambda (buffer) (with-current-buffer buffer (equal (buffer-string) "DRAFT"))) (rcp--buffers)))
        (should (= 1 (rcp--left "DRAFT")))
        (should (string-search "DRAFT" (rct--bytes romacs-checkpoint--file)))))))

(ert-deftest romacs-checkpoint-proof-an-edited-buffer-holds-and-a-killed-one-does-not ()
  (dolist (how '(edited killed))
    (rcp--with #'rcp--restore-view
      (rct--text "rcp-one" "DRAFT")
      (let ((image (warm-restart-write)) (finish (symbol-function 'warm-restart--finish)))
        (rcp--lose)
        (cl-letf (((symbol-function 'warm-restart--finish)
                   (lambda (state)
                     (prog1 (funcall finish state)
                       (with-current-buffer "rcp-one"
                         (if (eq how 'killed) (rct--forget (current-buffer)) (erase-buffer) (insert "gone on")))))))
          (warm-restart-restore-image image))
        ;; Its undo, in this session's own image, still has the text.
        (should (eq (and (rct--claims) t) (eq how 'killed)))))))

(ert-deftest romacs-checkpoint-proof-a-flag-is-no-proof ()
  ;; Whatever became of its flags since, text no file and no checkpoint of
  ;; this session's holds keeps the image it came in; saved text does not.
  (dolist (made '(text file))
    (dolist (how '(read-only unmodified saved))
      (unless (equal (list made how) '(text saved))
        (rcp--with #'rcp--restore-view
          (let ((buffer (if (eq made 'text) (rct--text "rcp-one" "DRAFT") (find-file-noselect (rct--file "rcp-one" "disk\n"))))
                (finish (symbol-function 'warm-restart--finish)) image)
            (when (eq made 'file) (with-current-buffer buffer (insert "DRAFT")))
            (setq image (warm-restart-write))
            (rcp--lose)
            (cl-letf (((symbol-function 'warm-restart--finish)
                       (lambda (state)
                         (prog1 (funcall finish state)
                           (with-current-buffer "rcp-one"
                             (pcase how
                               ('read-only (setq buffer-read-only t))
                               ('unmodified (set-buffer-modified-p nil))
                               ('saved (save-buffer))))))))
              (warm-restart-restore-image image))
            (if (eq how 'saved)
                (should-not (rct--directory-files))
              (should (= 1 (rcp--left "DRAFT"))))))))))

(ert-deftest romacs-checkpoint-proof-a-view-of-a-file-is-its-packages ()
  ;; What it holds is not its file's text, and in no checkpoint either.
  (dolist (older '(nil t))
    (rcp--with (lambda (file name data)
                 (with-current-buffer (rct--view name (plist-get data :field)) (setq buffer-file-name file) (current-buffer)))
      (let ((file (rct--file "rcp-one" "disk\n")) (record (symbol-function 'warm-restart--record)) image)
        (with-current-buffer (rct--view "rcp-one" "DRAFT") (setq buffer-file-name file))
        (cl-letf (((symbol-function 'warm-restart--record)
                   (lambda (&rest args) (let ((made (apply record args))) (if older (rcp--older made) made)))))
          (setq image (warm-restart-write)))
        (should (= 1 (rcp--left "DRAFT")))
        (rcp--lose)
        (warm-restart-restore-image image)
        (should (= 1 (rcp--copies "DRAFT")))
        (should-not (rct--directory-files))))))

(ert-deftest romacs-checkpoint-proof-an-indirect-buffer-of-a-base-left-out-is-carried ()
  ;; A base nobody typed in, or can, is in no checkpoint.
  (dolist (read-only '(t nil))
    (rcp--with #'rcp--restore-view
      (let ((base (rct--text "rcp-base" "")))
        (with-current-buffer base (setq buffer-read-only read-only))
        (with-current-buffer (make-indirect-buffer base "rcp-indirect" t)
          (setq buffer-read-only nil)
          (insert "DRAFT"))
        (romacs-checkpoint-now)
        (should (= 1 (rcp--left "DRAFT")))
        (should (= 1 (length (rct--records romacs-checkpoint--file))))
        (rcp--image "checkpoint" 99999998 60)
        (kill-buffer "rcp-indirect")
        (rcp--lose)
        (romacs-checkpoint-recover)
        (should (= 1 (rcp--copies "DRAFT")))))))

(defun rcp--older (record)
  "RECORD as an older build wrote it: it does not say what is unsaved."
  (cl-loop for (key value) on record by #'cddr unless (eq key :unsaved) append (list key value)))

(ert-deftest romacs-checkpoint-proof-an-image-nobody-can-prove-is-named-once ()
  (rcp--with (lambda (_file name _data) (rct--view name nil))
    (rct--view "rcp-one" "DRAFT")
    (let ((image (cl-letf* ((record (symbol-function 'warm-restart--record))
                            ((symbol-function 'warm-restart--record) (lambda (&rest args) (rcp--older (apply record args)))))
                   (warm-restart-write)))
          (said nil) file)
      (cl-letf (((symbol-function 'display-warning) (lambda (_type text &rest _) (push text said))))
        (rcp--lose)
        (warm-restart-restore-image image)
        (setq file (plist-get warm-restart-last-report :file))
        (should (= 1 (rcp--left "DRAFT")))
        (should (file-exists-p file))
        (should (= 1 (length said)))
        ;; It says that the image is kept, and the report it leads to where.
        (should (string-search "is kept: " (car said)))
        (save-window-excursion (warm-restart-report))
        (should (with-current-buffer "*Warm Restart*" (string-search file (buffer-string))))
        ;; No later session takes it or speaks of it.
        (cl-letf (((symbol-function 'romacs-checkpoint--proc-info) #'ignore))
          (dotimes (_ 3)
            (rcp--lose)
            (setq romacs-checkpoint--owner-pid nil romacs-checkpoint--file nil warm-restart-last-report nil)
            (let ((timer-list nil))
              (should-not (romacs-checkpoint-restart-under-way-p))
              (romacs-checkpoint--startup-check))
            (should (= 0 (rcp--copies "DRAFT"))))))
      (should (= 1 (length said)))
      (should (equal (rct--directory-files) (list (file-name-nondirectory file))))
      ;; Its status names it, and it ends when its user says so.
      (should (equal (plist-get (romacs-checkpoint-status) :kept) (list file)))
      (should (= 1 (romacs-checkpoint-discard)))
      (should-not (rct--directory-files)))))

(ert-deftest romacs-checkpoint-proof-an-image-set-apart-replaces-none ()
  (rcp--with (lambda (_file name _data) (rct--view name nil))
    (dolist (text '("DRAFT1" "DRAFT2"))
      (rct--view "rcp-one" text)
      (let ((image (cl-letf* ((record (symbol-function 'warm-restart--record))
                              ((symbol-function 'warm-restart--record) (lambda (&rest args) (rcp--older (apply record args)))))
                     (warm-restart-write nil (expand-file-name "same.image" rct-root)))))
        (rcp--lose)
        (warm-restart-restore-image image)
        (rcp--lose)))
    (dolist (text '("DRAFT1" "DRAFT2")) (should (= 1 (rcp--left text))))
    (should (= 2 (length (romacs-checkpoint--kept))))))

(ert-deftest romacs-checkpoint-proof-an-image-set-apart-can-be-recovered ()
  (rcp--with (lambda (_file name _data) (rct--view name nil))
    (rct--view "rcp-one" "DRAFT")
    (let ((image (cl-letf* ((record (symbol-function 'warm-restart--record))
                            ((symbol-function 'warm-restart--record) (lambda (&rest args) (rcp--older (apply record args)))))
                   (warm-restart-write))))
      (rcp--lose)
      (warm-restart-restore-image image)
      (should (= 0 (rcp--copies "DRAFT")))
      (romacs-checkpoint-recover)
      (should (= 1 (rcp--copies "DRAFT")))
      (should-not (plist-get (romacs-checkpoint-status) :kept))
      (should (string-search "DRAFT" (rct--bytes romacs-checkpoint--file))))))

;;;; What is written is true

(defconst rcp-late
  '((edit "LATEWORD" t) (draft "LATEWORD" t) (new "LATEWORD" t)
    (secret-draft "DRAFTTEXT") (secret-text "TYPEDTEXT") (secret-insert "LATEWORD") (left-out "TYPEDTEXT") (form "TYPEDTEXT" t)
    (decrypted "TYPEDTEXT"))
  "What a package does while an image is made: (CASE TEXT IN), TEXT in a
restart's image when IN and else not.")

(defun rcp--late (case saved typed view)
  "Do CASE of `rcp-late' to the buffers SAVED, TYPED and VIEW."
  (pcase case
    ('edit (with-current-buffer saved (insert "LATEWORD")))
    ('draft (with-current-buffer view (setq rct-typed "LATEWORD")))
    ('new (rct--text "rcp-new" "LATEWORD"))
    ('secret-draft (with-current-buffer view (setq rct-typed (propertize "DRAFTTEXT" 'romacs-secret t))))
    ('secret-text (with-current-buffer typed
                    (with-silent-modifications (put-text-property (point-min) (point-max) 'romacs-secret t))))
    ('secret-insert (with-current-buffer typed (insert (propertize "LATEWORD" 'romacs-secret t))))
    ('left-out (with-current-buffer typed (setq warm-restart-left-out "left out since")))
    ('form (with-current-buffer typed (add-hook 'before-change-functions 'widget-before-change nil t)))
    ('decrypted (with-current-buffer typed (setq-local epa-file--decrypted t)))))

(defvar epa-file--decrypted)

(defun rcp--session ()
  "A saved file's buffer, a typed one, and a view with a draft."
  (list (find-file-noselect (rct--file "saved.txt" "disk\n")) (rct--text "rcp-typed" "TYPEDTEXT")
        (rct--view "rcp-view" "DRAFTTEXT")))

(ert-deftest romacs-checkpoint-proof-an-image-is-true-whatever-ran-meanwhile ()
  (let (wrong)
    (pcase-dolist (`(,case ,text ,in) rcp-late)
      (dolist (from '(part view))
        (rcp--with #'rcp--restore-view
          (pcase-let* ((`(,saved ,typed ,view) (rcp--session)) (ran nil)
                       (caller (rct--view "rcp-caller" nil))
                       (late (lambda (&rest _)
                               (unless ran (setq ran t) (rcp--late case saved typed view))
                               nil)))
            (cl-letf (((symbol-function 'widget-before-change) #'ignore))
              (bury-buffer caller)
              (if (eq from 'view) (with-current-buffer caller (setq-local desktop-save-buffer late))
                (add-hook 'warm-restart-image-part-functions late))
              (let ((file (unwind-protect (warm-restart-write) (remove-hook 'warm-restart-image-part-functions late))))
                (unless (and ran (eq (and in t) (and (string-search text (rct--bytes file)) t)))
                  (push (list case from) wrong))))))))
    (should-not wrong)))

;; The session is looked at again before the write, and that asks packages
;; too: one that waits only then still lets another turn in.
(ert-deftest romacs-checkpoint-proof-what-comes-in-during-the-second-look-counts ()
  (let (wrong)
    (pcase-dolist (`(,case ,text ,in) rcp-late)
      (rcp--with #'rcp--restore-view
        (pcase-let* ((`(,saved ,typed ,view) (rcp--session)) (asked 0)
                     (late (lambda ()
                             (when (= (cl-incf asked) 2)
                               (run-at-time 0 nil #'rcp--late case saved typed view)
                               (sleep-for 0.02))
                             nil)))
          (cl-letf (((symbol-function 'widget-before-change) #'ignore))
            ;; Asked after every buffer there is.
            (with-current-buffer (rct--view "rcp-asked" nil)
              (add-hook 'warm-restart-blocker-functions late nil t)
              (bury-buffer))
            (let ((bytes (rct--bytes (warm-restart-write))))
              (unless (and (> asked 1) (eq (and in t) (and (string-search text bytes) t)))
                (push case wrong)))))))
    (should-not wrong)))

(ert-deftest romacs-checkpoint-proof-text-kept-out-since-goes-at-the-next-round ()
  ;; Not at the next change: the last image holds it.
  (dolist (case '(secret-text left-out form decrypted))
    (rcp--with #'rcp--restore-view
      (pcase-let ((`(,saved ,typed ,view) (rcp--session)) (text (nth 1 (assq case rcp-late))))
        (cl-letf (((symbol-function 'widget-before-change) #'ignore))
          (romacs-checkpoint-now)
          (should (= 1 (rcp--left text)))
          (rcp--late case saved typed view)
          (romacs-checkpoint-now t)
          (while (not (romacs-checkpoint--collect)) (sleep-for 0.005))
          (should (= 0 (rcp--left text))))))))

(ert-deftest romacs-checkpoint-proof-a-buffer-that-never-stands-still ()
  (rcp--with #'rcp--restore-view
    (pcase-let ((`(,_ ,_ ,view) (rcp--session)) (said nil))
      (with-current-buffer view
        (setq-local warm-restart-unsaved-data-function (lambda () (setq rct-typed (concat rct-typed "x")))))
      ;; An idle round leaves it for a restart and says nothing: the text
      ;; typed elsewhere is on the disk once the background write is.
      (cl-letf (((symbol-function 'message) (lambda (format &rest _) (push format said))))
        (romacs-checkpoint--step t))
      (should-not said)
      (while (not (romacs-checkpoint--collect)) (sleep-for 0.005))
      (should (equal '(1 0) (list (rcp--left "TYPEDTEXT") (rcp--left "DRAFTTEXT"))))
      ;; A restart says which it was.
      (should (string-search "rcp-view" (error-message-string (should-error (warm-restart-write))))))))

(ert-deftest romacs-checkpoint-proof-an-edit-let-in-while-a-restart-writes-is-carried ()
  ;; A package waits as the image is made, and another turn (an agent's
  ;; tool call) edits a buffer meanwhile.
  (rcp--with #'rcp--restore-view
    (pcase-let* ((`(,saved . ,_) (rcp--session)) (bytes nil) (waited nil)
                 (wait (lambda ()
                         (unless waited
                           (setq waited t)
                           (run-at-time 0 nil (lambda () (with-current-buffer saved (goto-char (point-max)) (insert "LATEWORD"))))
                           (sleep-for 0.02))
                         nil)))
      (add-hook 'warm-restart-image-part-functions wait)
      (unwind-protect
          (cl-letf (((symbol-function 'warm-restart--check-first) #'ignore)
                    ((symbol-function 'romacs-restart--spawn) (lambda (file) (setq bytes (rct--bytes file)) (error "Stop here"))))
            (should-error (warm-restart--handover t)))
        (remove-hook 'warm-restart-image-part-functions wait))
      (with-current-buffer saved
        (should (string-search "LATEWORD" (buffer-string)))
        (should (string-search (buffer-string) bytes))))))

(ert-deftest romacs-checkpoint-proof-a-buffer-killed-while-a-restart-writes-is-left-out ()
  (rcp--with #'rcp--restore-view
    (pcase-let ((`(,_ ,typed ,view) (rcp--session)))
      (with-current-buffer view
        (setq-local desktop-save-buffer (lambda (_) (when (buffer-live-p typed) (rct--forget typed)) (list :field "DRAFTTEXT"))))
      (bury-buffer typed)
      (warm-restart-write)
      (should-not (buffer-live-p typed))
      (should (= 0 (rcp--left "TYPEDTEXT")))
      (should (= 1 (rcp--left "DRAFTTEXT"))))))

(ert-deftest romacs-checkpoint-proof-a-buffer-that-leaves-its-file-meanwhile-is-carried ()
  (rcp--with #'rcp--restore-view
    (pcase-let ((buffer (rcp--typed "rcp-one" "DRAFT" t)) (`(,_ ,_ ,view) (rcp--session)))
      (with-current-buffer view
        (setq-local desktop-save-buffer
                    (lambda (_) (with-current-buffer buffer (when buffer-file-name (set-visited-file-name nil))) (list :field "x"))))
      (bury-buffer buffer)
      (warm-restart-write)
      (should-not (buffer-file-name buffer))
      (should (= 1 (rcp--left "DRAFT"))))))

(ert-deftest romacs-checkpoint-proof-a-file-gone-while-a-restart-writes-is-carried ()
  (rcp--with #'rcp--restore-view
    (let* ((file (rct--file "saved.txt" "ONLYCOPY")) (buffer (find-file-noselect file))
           (warm-restart-image-part-functions (list (lambda () (when (file-exists-p file) (delete-file file)) nil)))
           (image (warm-restart-write)))
      (rct--forget buffer)
      (warm-restart-restore-image image)
      (should (= 1 (rcp--copies "ONLYCOPY"))))))

(ert-deftest romacs-checkpoint-proof-a-restart-given-up-leaves-no-image ()
  (rcp--with #'rcp--restore-view
    (rct--text "rcp-one" "DRAFT")
    (let ((settle (symbol-function 'romacs--session-image-settle)) (ticket nil))
      (cl-letf (((symbol-function 'romacs--session-image-settle)
                 (lambda (id &optional _seconds) (setq ticket id) (signal 'quit nil))))
        (should (eq 'quit (condition-case err (warm-restart-write) ((error quit) (car err))))))
      (ignore-errors (funcall settle ticket 5))
      (romacs-checkpoint--settled (romacs--session-image-remove (expand-file-name "none" rct-root)))
      (should (= 0 (rcp--left "DRAFT"))))))

(ert-deftest romacs-checkpoint-proof-a-buffer-blocked-since-refuses-the-restart ()
  (rcp--with #'rcp--restore-view
    (pcase-let* ((`(,_ ,typed ,_) (rcp--session))
                 (block (lambda () (with-current-buffer typed (setq-local warm-restart-blocker-functions (list (lambda () "a secret is open")))) nil)))
      (add-hook 'warm-restart-image-part-functions block)
      (unwind-protect
          (cl-letf (((symbol-function 'warm-restart--check-first) #'ignore)
                    ((symbol-function 'romacs-restart--spawn) (lambda (_) (ert-fail "It went on"))))
            (should-error (warm-restart--handover t) :type 'warm-restart-blocked))
        (remove-hook 'warm-restart-image-part-functions block))
      (should (= 0 (rcp--left "TYPEDTEXT"))))))

(provide 'romacs-checkpoint-proof-tests)
;;; romacs-checkpoint-proof-tests.el ends here
