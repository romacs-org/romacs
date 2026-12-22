;;; warm-restart-windows-tests.el --- A restore keeps the windows it laid out -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
(require 'ert)
(require 'cl-lib)
(require 'dired)
(require 'warm-restart)
(require 'romacs-usage-log)

;; What `romacs-startup-progress' keeps: bound here around each restore.
(defvar romacs-progress-state)

(define-derived-mode warm-restart-windows-tests--view-mode special-mode "WR View")

(defun warm-restart-windows-tests--show (_file name _misc)
  "A handler that shows NAME as `vc-dir' does, in another window it selects."
  (delete-other-windows)
  (select-window (split-window))
  (switch-to-buffer (get-buffer-create name))
  (warm-restart-windows-tests--view-mode)
  (current-buffer))

(defun warm-restart-windows-tests--state ()
  "Each window's buffer, the selected one's first, and the current buffer."
  (list (mapcar (lambda (window) (buffer-name (window-buffer window))) (window-list nil 'never))
        (buffer-name)))

(defmacro warm-restart-windows-tests--with-image (image &rest body)
  "Run BODY with IMAGE, of two text buffers in two windows and, unseen, a
Dired buffer and a view whose handler takes a window; all of them gone."
  (declare (indent 1))
  `(let* ((warm-restart-directory (make-temp-file "romacs-wr-" t))
          (listed (file-name-as-directory (expand-file-name "listed" warm-restart-directory)))
          (romacs-progress-state nil)
          (desktop-buffer-mode-handlers
           (cons (cons 'warm-restart-windows-tests--view-mode #'warm-restart-windows-tests--show)
                 desktop-buffer-mode-handlers))
          ,image)
     (unwind-protect
         (save-window-excursion
           (delete-other-windows)
           (make-directory listed)
           (write-region "" nil (expand-file-name "entry" listed) nil 'silent)
           (dolist (name '("wr-left" "wr-right"))
             (with-current-buffer (get-buffer-create name) (text-mode) (insert name "\n")))
           (dired-noselect listed)
           (with-current-buffer (get-buffer-create "wr-view")
             (warm-restart-windows-tests--view-mode)
             (setq-local desktop-save-buffer (lambda (_dir) '(view))))
           (switch-to-buffer "wr-left")
           (set-window-buffer (split-window) "wr-right")
           (setq ,image (warm-restart-write))
           (delete-other-windows)
           (switch-to-buffer "*scratch*")
           (mapc #'kill-buffer (list "wr-left" "wr-right" "wr-view" (dired-find-buffer-nocreate listed)))
           ,@body)
       (dolist (buffer (list "wr-left" "wr-right" "wr-view" (dired-find-buffer-nocreate listed)))
         (when (and buffer (get-buffer buffer)) (kill-buffer buffer)))
       (delete-directory warm-restart-directory t))))

(defun warm-restart-windows-tests--restored ()
  "Wait for the start's restore to end."
  (with-timeout (20 (ert-fail "the restore did not end"))
    (while (not (memq (plist-get (alist-get 'restore romacs-progress-state) :status) '(done failed)))
      (accept-process-output nil 0.05))))

(ert-deftest warm-restart-a-handler-leaves-the-windows-laid-out-alone ()
  ;; The unseen buffers come back after the windows are laid out: `dired'
  ;; shows its buffer in the selected window, and other handlers split.
  (warm-restart-windows-tests--with-image image
    (let ((seen nil))
      (cl-letf* ((real (symbol-function 'warm-restart--restored-one))
                 ((symbol-function 'warm-restart--restored-one)
                  (lambda (start blobs records record &rest args)
                    (prog1 (apply real start blobs records record args)
                      (push (cons (plist-get record :mode) (warm-restart-windows-tests--state)) seen)))))
        (warm-restart-restore-image image t)
        (warm-restart-windows-tests--restored))
      (dolist (mode '(dired-mode warm-restart-windows-tests--view-mode))
        (should (equal (car (alist-get mode seen)) '("wr-left" "wr-right"))))
      (should (equal (car (warm-restart-windows-tests--state)) '("wr-left" "wr-right")))
      ;; Their buffers are back all the same, whatever shows them.
      (with-current-buffer (dired-find-buffer-nocreate listed)
        (should (derived-mode-p 'dired-mode))
        (should (dired-goto-file (expand-file-name "entry" listed))))
      (should (with-current-buffer "wr-view" (derived-mode-p 'warm-restart-windows-tests--view-mode)))
      (should-not (plist-get warm-restart-last-report :problems)))))

(ert-deftest warm-restart-a-handler-leaves-the-current-buffer-alone ()
  ;; A restore asked of a running session, whose handlers run in turn.
  (warm-restart-windows-tests--with-image image
    (let ((before (warm-restart-windows-tests--state)) (states nil))
      (cl-letf* ((real (symbol-function 'warm-restart--restore-one))
                 ((symbol-function 'warm-restart--restore-one)
                  (lambda (&rest args)
                    (prog1 (apply real args) (push (warm-restart-windows-tests--state) states)))))
        (should-not (plist-get (warm-restart-restore-image image) :problems)))
      (should (= (length states) (plist-get warm-restart-last-report :records)))
      (dolist (state states) (should (equal state before)))
      (should (equal (car (warm-restart-windows-tests--state)) '("wr-left" "wr-right"))))))

(ert-deftest warm-restart-a-shown-view-activates-before-the-unseen-return ()
  ;; A terminal or a page a window shows is of no use until it is
  ;; attached, however many buffers no window shows are still to come.
  (let* ((warm-restart-directory (make-temp-file "romacs-wr-" t)) (romacs-progress-state nil) (order nil) image
         (desktop-buffer-mode-handlers
          (cons (cons 'warm-restart-windows-tests--view-mode
                      (lambda (_file name _misc)
                        (push (lambda () (push (list 'activated name (buffer-name (window-buffer))) order))
                              warm-restart-activate-functions)
                        (with-current-buffer (get-buffer-create name)
                          (warm-restart-windows-tests--view-mode)
                          (current-buffer))))
                desktop-buffer-mode-handlers))
         (names '("wr-shown-view" "wr-unseen-view" "wr-unseen-text")))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (dolist (name names)
            (with-current-buffer (get-buffer-create name)
              (if (string-suffix-p "text" name) (progn (text-mode) (insert "text\n"))
                (warm-restart-windows-tests--view-mode)
                (setq-local desktop-save-buffer (lambda (_dir) '(view))))))
          (switch-to-buffer "wr-shown-view")
          (setq image (warm-restart-write))
          (switch-to-buffer "*scratch*")
          (mapc #'kill-buffer names)
          (cl-letf* ((real (symbol-function 'warm-restart--restore-one))
                     ((symbol-function 'warm-restart--restore-one)
                      (lambda (record &rest args) (push (plist-get record :name) order) (apply real record args)))
                     ((symbol-function 'romacs-keeper-attached-p) #'always)
                     ((symbol-function 'romacs-keeper-close-orphans) (lambda () (push '(orphans-closed) order))))
            (warm-restart-restore-image image t)
            (warm-restart-windows-tests--restored))
          (setq order (cl-remove-if (lambda (e) (and (stringp e) (not (member e names)))) (nreverse order)))
          (should (equal (seq-take order 2) '("wr-shown-view" (activated "wr-shown-view" "wr-shown-view"))))
          ;; What the keeper holds is closed once every view has claimed its own.
          (should (equal (last order 2) '((activated "wr-unseen-view" "wr-shown-view") (orphans-closed))))
          (should (= (length order) 6)))
      (dolist (name names) (when (get-buffer name) (kill-buffer name)))
      (delete-directory warm-restart-directory t))))

;;;; What the host is told: the launch screen waits, and so do keys

(defun warm-restart-windows-tests--told (image during)
  "Restore IMAGE as a start does, calling DURING before each record.
What the host reads before and after."
  (let ((warm-restart-windows-awaited nil) (warm-restart-window-back nil) before)
    (cl-letf* ((real (symbol-function 'warm-restart--restore-one))
               ((symbol-function 'warm-restart--restore-one)
                (lambda (record &rest args) (funcall during record) (apply real record args))))
      (warm-restart-restore-image image t)
      (setq before (list warm-restart-windows-awaited warm-restart-window-back))
      (warm-restart-windows-tests--restored))
    (list before (list warm-restart-windows-awaited (and warm-restart-window-back t)))))

(ert-deftest warm-restart-the-host-is-told-when-the-windows-are-back ()
  (warm-restart-windows-tests--with-image image
    (let* ((states nil)
           (told (warm-restart-windows-tests--told
                  image (lambda (record)
                          (push (list (plist-get record :name) warm-restart-windows-awaited (and warm-restart-window-back t))
                                states)))))
      (should (equal told '((t nil) (nil t))))
      (should (equal (cdr (assoc "wr-left" states)) '(t nil)))
      ;; Before the buffers no window shows.
      (should (equal (cdr (assoc "wr-view" states)) '(nil t))))))

(ert-deftest warm-restart-the-host-is-told-when-the-window-is-another-s ()
  ;; The selected window's buffer cannot come back: what was typed for it
  ;; must not run in the one shown instead.
  (warm-restart-windows-tests--with-image image
    (should (equal (warm-restart-windows-tests--told
                    image (lambda (record) (when (equal (plist-get record :name) "wr-left") (error "Unreadable"))))
                   '((t nil) (nil nil))))))

(ert-deftest warm-restart-the-host-is-told-when-a-restore-stops ()
  (warm-restart-windows-tests--with-image image
    (should (equal (warm-restart-windows-tests--told image (lambda (_) (signal 'quit nil))) '((t nil) (nil nil))))
    (should (plist-get warm-restart-last-report :error))))

(ert-deftest warm-restart-dropped-keys-are-said-past-the-restarts-messages ()
  ;; "Session restored" and the restart's verdict follow within the second.
  (let (now later)
    (cl-letf (((symbol-function 'message) (lambda (&rest args) (push (cons message-log-max (apply #'format args)) now)))
              ((symbol-function 'run-with-idle-timer) (lambda (&rest args) (setq later args))))
      (warm-restart-typed-dropped 1)
      (warm-restart-typed-dropped 12)
      (should (equal (mapcar #'car now) '(nil nil)))
      (should (string-prefix-p "Dropped 1 key typed" (cdadr now)))
      (should (string-prefix-p "Dropped 12 keys typed" (cdar now)))
      (setq now nil)
      (pcase-let ((`(,seconds ,repeat ,function . ,args) later))
        (should (and (> seconds 0) (not repeat)))
        (apply function args))
      ;; This one *Messages* keeps.
      (should (caar now))
      (should (string-prefix-p "Dropped 12 keys typed" (cdar now))))))

(ert-deftest warm-restart-a-restore-says-its-progress-in-one-place ()
  ;; The progress card has it, once the restore is slow; the echo area
  ;; only how it ended.
  (warm-restart-windows-tests--with-image image
    (let (said)
      (cl-letf (((symbol-function 'message) (lambda (&rest args) (when (car args) (push (apply #'format args) said)))))
        (warm-restart-restore-image image t)
        (warm-restart-windows-tests--restored))
      (should-not (seq-filter (lambda (text) (string-match-p "Restoring" text)) said))
      (should (seq-some (lambda (text) (string-prefix-p "Session restored" text)) said)))))

;;;; What the usage log says of a restore

(defun warm-restart-windows-tests--logged (image)
  "The lines the usage log keeps of IMAGE's restore from the command loop."
  (let ((romacs-usage-log-file "unwritten") (romacs-usage-log--pending nil))
    (warm-restart-restore-image image t)
    (warm-restart-windows-tests--restored)
    (mapcar (lambda (line) (json-parse-string line :object-type 'plist)) (reverse romacs-usage-log--pending))))

(ert-deftest warm-restart-the-usage-log-says-when-the-windows-are-back ()
  (warm-restart-windows-tests--with-image image
    (let ((lines (warm-restart-windows-tests--logged image)))
      (should (equal (mapcar (lambda (line) (plist-get line :event)) lines) '("laid-out" "restored")))
      (should (apply #'<= (mapcar (lambda (line) (plist-get line :seconds)) lines)))
      ;; When, and nothing of what: a buffer's name is the user's.
      (dolist (line lines)
        (should (equal (cl-loop for (key _) on line by #'cddr collect key) '(:kind :event :seconds)))))))

(ert-deftest warm-restart-the-usage-log-says-a-restore-failed ()
  (let* ((warm-restart-directory (make-temp-file "romacs-wr-" t))
         (image (expand-file-name "damaged.image" warm-restart-directory))
         (romacs-progress-state nil))
    (unwind-protect
        (progn
          (write-region "no image" nil image nil 'silent)
          (should (equal (mapcar (lambda (line) (plist-get line :event)) (warm-restart-windows-tests--logged image))
                         '("restore-failed"))))
      (delete-directory warm-restart-directory t))))

(provide 'warm-restart-windows-tests)
;;; warm-restart-windows-tests.el ends here
