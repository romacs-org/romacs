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
  (cl-count-if (lambda (file) (string-search text (rct--bytes (expand-file-name file romacs-checkpoint-directory))))
               (rct--directory-files)))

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
  :expected-result :failed
  (dolist (kind '(view text))
    (rcp--with #'rcp--restore-view
      (let* ((change (lambda (text)
                       (pcase kind
                         ('view (setq rct-typed text))
                         (_ (erase-buffer) (insert text)))))
             (buffer (if (eq kind 'view) (rct--view "rcp-one" "DRAFT1") (rct--text "rcp-one" "DRAFT1"))))
        (rcp--image "checkpoint" 99999998 60)
        (with-current-buffer buffer (funcall change "DRAFT2"))
        (rcp--image "checkpoint" 99999997 10)
        (rcp--lose)
        (romacs-checkpoint-recover)
        (dolist (text '("DRAFT1" "DRAFT2"))
          (should (= 1 (rcp--copies text)))
          (should (>= (rcp--left text) 1)))
        (should-not (romacs-checkpoint-stale))))))

(ert-deftest romacs-checkpoint-proof-one-text-in-two-images-comes-back-once ()
  (dolist (kind '(view text))
    (rcp--with #'rcp--restore-view
      (if (eq kind 'view) (rct--view "rcp-one" "DRAFT") (rct--text "rcp-one" "DRAFT"))
      (let ((older (rcp--image "claiming" 99999998 60)))
        (copy-file older (expand-file-name "checkpoint-99999997-1.image" romacs-checkpoint-directory)))
      (rcp--lose)
      (romacs-checkpoint-recover)
      (should (= 1 (rcp--copies "DRAFT")))
      (should-not (romacs-checkpoint-stale)))))

(ert-deftest romacs-checkpoint-proof-a-view-that-comes-back-otherwise-is-no-holder ()
  :expected-result :failed
  ;; Its package lost the field, put another text there, or shortened it.
  (dolist (back '(nil "other" "DRA" "DRAFT and more"))
    (rcp--with (lambda (_file name _data) (rct--view name back))
      (rct--view "rcp-one" "DRAFT")
      (let ((image (warm-restart-write nil (rct--dead-image))))
        (rcp--lose)
        (warm-restart-restore-image image)
        ;; Beside it then, held like any other unsaved text.
        (should (cl-some (lambda (buffer) (with-current-buffer buffer (equal (buffer-string) "DRAFT"))) (rcp--buffers)))
        (should (= 1 (rcp--left "DRAFT")))
        (should (string-search "DRAFT" (rct--bytes (rct--own))))))))

(ert-deftest romacs-checkpoint-proof-an-edited-buffer-holds-and-a-killed-one-does-not ()
  (dolist (how '(edited killed))
    (rcp--with #'rcp--restore-view
      (rct--text "rcp-one" "DRAFT")
      (let ((image (warm-restart-write nil (rct--dead-image))) (finish (symbol-function 'warm-restart--finish)))
        (rcp--lose)
        (cl-letf (((symbol-function 'warm-restart--finish)
                   (lambda (state)
                     (prog1 (funcall finish state)
                       (with-current-buffer "rcp-one"
                         (if (eq how 'killed) (rct--forget (current-buffer)) (erase-buffer) (insert "gone on")))))))
          (warm-restart-restore-image image))
        ;; Its undo, in this session's own image, still has the text.
        (should (eq (and (rct--claims) t) (eq how 'killed)))))))

(ert-deftest romacs-checkpoint-proof-an-image-on-its-way-holds-nothing ()
  :expected-result :failed
  ;; The session's image has the text, and one without it is being written.
  (rcp--with #'rcp--restore-view
    (let ((image nil) (buffer (rct--text "rcp-one" "DRAFT")) (settle (symbol-function 'romacs--session-image-settle)))
      (setq image (rcp--image "checkpoint" 99999998 60))
      (romacs-checkpoint-now)
      (cl-letf (((symbol-function 'romacs--session-image-settle)
                 (lambda (ticket &rest args)
                   (unless (eq ticket (car romacs-checkpoint--writing)) (apply settle ticket args))))
                ((symbol-function 'redisplay) #'ignore))
        (with-current-buffer buffer (setq warm-restart-left-out "for a while"))
        (should (eq 'writing (plist-get (romacs-checkpoint-now t) :status)))
        (with-current-buffer buffer (setq warm-restart-left-out nil))
        (should-not (plist-get (car (romacs-checkpoint-recover (list image))) :ok)))
      (should (= 1 (cl-count-if (lambda (file) (string-prefix-p "claiming-" file)) (rct--directory-files)))))))

(ert-deftest romacs-checkpoint-proof-a-removal-that-may-not-last-is-said ()
  :expected-result :failed
  (rcp--with #'rcp--restore-view
    (rct--text "rcp-one" "DRAFT")
    (romacs-checkpoint-now)
    (let ((settle (symbol-function 'romacs--session-image-settle)) (said nil))
      (cl-letf (((symbol-function 'romacs--session-image-settle)
                 (lambda (&rest args) (when-let* ((landed (apply settle args))) (cons (car landed) "I/O error"))))
                ((symbol-function 'romacs-checkpoint--log) (lambda (format &rest args) (push (apply #'format format args) said))))
        (romacs-checkpoint--clear))
      (should-not (rct--directory-files))
      (should (= 1 (length said)))
      (should (string-search "I/O error" (car said))))))

(defun rcp--older (record)
  "RECORD as an older build wrote it: it does not say what is unsaved."
  (cl-loop for (key value) on record by #'cddr unless (eq key :unsaved) append (list key value)))

(ert-deftest romacs-checkpoint-proof-an-image-nobody-can-prove-is-named-once ()
  :expected-result :failed
  (rcp--with (lambda (_file name _data) (rct--view name nil))
    (rct--view "rcp-one" "DRAFT")
    (let ((image (cl-letf* ((record (symbol-function 'warm-restart--record))
                            ((symbol-function 'warm-restart--record) (lambda (entry) (rcp--older (funcall record entry)))))
                   (warm-restart-write nil (rct--dead-image))))
          (said nil) file)
      (cl-letf (((symbol-function 'display-warning) (lambda (_type text &rest _) (push text said))))
        (rcp--lose)
        (warm-restart-restore-image image)
        (setq file (plist-get warm-restart-last-report :file))
        (should (= 1 (rcp--left "DRAFT")))
        (should (file-exists-p file))
        (should (= 1 (length said)))
        (should (string-search file (car said)))
        ;; No later session takes it or speaks of it.
        (cl-letf (((symbol-function 'romacs-checkpoint--proc-info) #'ignore))
          (dotimes (_ 3)
            (rcp--lose)
            (setq romacs-checkpoint--owner-pid nil romacs-checkpoint--written nil warm-restart-last-report nil)
            (romacs-checkpoint--startup-check)
            (should (= 0 (rcp--copies "DRAFT"))))))
      (should (= 1 (length said)))
      (should (equal (rct--directory-files) (list (file-name-nondirectory file))))
      ;; Its status names it, and it ends when its user says so.
      (should (equal (plist-get (romacs-checkpoint-status) :kept) (list file)))
      (should (= 1 (romacs-checkpoint-discard)))
      (should-not (rct--directory-files)))))

(ert-deftest romacs-checkpoint-proof-an-image-set-apart-can-be-recovered ()
  :expected-result :failed
  (rcp--with (lambda (_file name _data) (rct--view name nil))
    (rct--view "rcp-one" "DRAFT")
    (let ((image (cl-letf* ((record (symbol-function 'warm-restart--record))
                            ((symbol-function 'warm-restart--record) (lambda (entry) (rcp--older (funcall record entry)))))
                   (warm-restart-write nil (rct--dead-image)))))
      (rcp--lose)
      (warm-restart-restore-image image)
      (should (= 0 (rcp--copies "DRAFT")))
      (romacs-checkpoint-recover)
      (should (= 1 (rcp--copies "DRAFT")))
      (should-not (plist-get (romacs-checkpoint-status) :kept))
      (should (string-search "DRAFT" (rct--bytes (rct--own)))))))

;;;; What is written is true

(defconst rcp-late
  '((edit "LATEWORD" t) (draft "LATEWORD" t) (new "LATEWORD" t)
    (secret-draft "DRAFTTEXT") (secret-text "TYPEDTEXT") (secret-insert "LATEWORD") (left-out "TYPEDTEXT") (form "TYPEDTEXT")
    (decrypted "TYPEDTEXT"))
  "What a package does while an image is made: (CASE TEXT IN), TEXT in the
image when IN and else not.")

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
  :expected-result :failed
  (let (wrong)
    (pcase-dolist (`(,case ,text ,in) rcp-late)
      (dolist (from '(part view))
        (dolist (write (list #'warm-restart-write (lambda () (plist-get (romacs-checkpoint-now) :file))))
          (dolist (cached '(nil t))
            (rcp--with #'rcp--restore-view
              (pcase-let* ((`(,saved ,typed ,view) (rcp--session)) (ran nil)
                           (caller (rct--view "rcp-caller" nil))
                           (late (lambda (&rest _)
                                   (unless ran (setq ran t) (rcp--late case saved typed view))
                                   nil)))
                (cl-letf (((symbol-function 'widget-before-change) #'ignore))
                  (when cached (romacs-checkpoint-now))
                  (bury-buffer caller)
                  (if (eq from 'view) (with-current-buffer caller (setq-local desktop-save-buffer late))
                    (add-hook 'warm-restart-image-part-functions late))
                  (let ((file (unwind-protect (funcall write) (remove-hook 'warm-restart-image-part-functions late))))
                    (unless (and ran (eq (and in t) (and (string-search text (rct--bytes file)) t)))
                      (push (list case from cached write) wrong))))))))))
    (should-not wrong)))

(ert-deftest romacs-checkpoint-proof-text-kept-out-since-goes-at-the-next-round ()
  :expected-result :failed
  ;; Not at the next change: the last image holds it.
  (dolist (case '(secret-draft secret-text left-out form decrypted))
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
  :expected-result :failed
  (rcp--with #'rcp--restore-view
    (pcase-let ((`(,_ ,typed ,view) (rcp--session)) (said nil))
      (with-current-buffer view
        (setq-local desktop-save-buffer (lambda (_) (with-current-buffer typed (insert "x")) '(:page 1))))
      ;; An idle round waits for the next one and says nothing.
      (cl-letf (((symbol-function 'message) (lambda (format &rest _) (push format said))))
        (romacs-checkpoint--step t))
      (should-not said)
      (should-not (rct--directory-files))
      ;; A restart says which it was.
      (should (string-search "rcp-typed" (error-message-string (should-error (warm-restart-write))))))))

(ert-deftest romacs-checkpoint-proof-an-edit-let-in-while-a-restart-writes-is-carried ()
  ;; A package waits as the image is made, and another turn (an agent's
  ;; tool call) edits a buffer meanwhile.
  (rcp--with #'rcp--restore-view
    (pcase-let* ((`(,saved . ,_) (rcp--session)) (image nil)
                 (wait (lambda ()
                         (run-at-time 0 nil (lambda () (with-current-buffer saved (goto-char (point-max)) (insert "LATEWORD"))))
                         (sleep-for 0.02)
                         nil)))
      (add-hook 'warm-restart-image-part-functions wait)
      (unwind-protect
          (cl-letf (((symbol-function 'warm-restart--check-first) #'ignore)
                    ((symbol-function 'romacs-restart--spawn) (lambda (file) (setq image file) (error "Stop here"))))
            (should-error (warm-restart--handover t)))
        (remove-hook 'warm-restart-image-part-functions wait))
      (let ((bytes (rct--bytes image)))
        (with-current-buffer saved
          (should (string-search "LATEWORD" (buffer-string)))
          (should (string-search (buffer-string) bytes)))))))

(ert-deftest romacs-checkpoint-proof-a-buffer-blocked-since-refuses-the-restart ()
  :expected-result :failed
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

;;;; What an idle image has

(ert-deftest romacs-checkpoint-proof-an-idle-image-has-no-transcript ()
  :expected-result :failed
  (rcp--with #'rcp--restore-view
    (with-current-buffer (get-buffer-create "*rcp-shell*")
      (let ((inhibit-read-only t)) (insert "TRANSCRIPT"))
      (delay-mode-hooks (comint-mode)))
    (rct--text "rcp-typed" "TYPEDTEXT")
    (let ((bytes (rct--bytes (plist-get (romacs-checkpoint-now) :file))))
      (should (string-search "TYPEDTEXT" bytes))
      (should-not (string-search "TRANSCRIPT" bytes)))
    ;; A restart's has it, and nobody typed it.
    (let* ((image (warm-restart-write))
           (record (cl-find "*rcp-shell*" (rct--records image) :key (lambda (r) (plist-get r :companion)) :test #'equal)))
      (should (string-search "TRANSCRIPT" (rct--bytes image)))
      (should-not (plist-get record :modified)))))

(ert-deftest romacs-checkpoint-proof-an-idle-image-has-the-undo-of-unsaved-text ()
  :expected-result :failed
  (rcp--with #'rcp--restore-view
    (dolist (secret '(nil t))
      (with-current-buffer (rct--text "rcp-typed" "TYPEDTEXT ")
        (buffer-enable-undo)
        (insert (propertize "DELETEDWORD" 'romacs-secret secret))
        (undo-boundary)
        (delete-char -11))
      (let ((record (cl-find "rcp-typed" (rct--records (plist-get (romacs-checkpoint-now) :file))
                             :key (lambda (r) (plist-get r :name)) :test #'equal)))
        (should (plist-get record :blob))
        ;; What it no longer shows and was secret takes the whole undo along.
        (should (eq (not secret) (and (consp (plist-get record :undo)) t))))
      (rct--forget (get-buffer "rcp-typed")))))

(provide 'romacs-checkpoint-proof-tests)
;;; romacs-checkpoint-proof-tests.el ends here
