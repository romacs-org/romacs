;;; warm-restart-windows-tests.el --- A restore keeps the windows it laid out -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
(require 'ert)
(require 'cl-lib)
(require 'dired)
(require 'vc-dir)
(require 'warm-restart)
(require 'romacs-usage-log)

;; What `romacs-startup-progress' keeps: bound here around each restore.
(defvar romacs-progress-state)

(define-derived-mode warm-restart-windows-tests--view-mode special-mode "WR View")

(defun warm-restart-windows-tests--show (_file name _misc)
  "A handler that shows NAME, in another window it selects."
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

;; The launch screen stood at 1/12 with its bar half full as the editor came.
(ert-deftest warm-restart-the-launch-screen-counts-what-its-windows-show ()
  (warm-restart-windows-tests--with-image image
    (let ((before nil) (after nil) (real (symbol-function 'romacs-startup-progress)))
      (cl-letf (((symbol-function 'romacs-startup-progress)
                 (lambda (stage &optional label state)
                   (when (eq (plist-get state :status) 'running)
                     (let ((said (list label (plist-get state :done) (plist-get state :of))))
                       (if warm-restart-windows-awaited (push said before) (push said after))))
                   (funcall real stage label state))))
        (setq warm-restart-windows-awaited t)
        (warm-restart-restore-image image t)
        (warm-restart-windows-tests--restored))
      (should (equal (reverse before) '(("Restoring windows" 0 2) ("Restoring windows 1/2" 1 2) ("Restoring windows 2/2" 2 2))))
      ;; The rest count on, out of all, and leave the screen's words alone.
      (let ((all (plist-get warm-restart-last-report :records)))
        (should (equal (reverse after) (cl-loop for done from 3 to all collect (list nil done all))))
        (should after)))))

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

(defun warm-restart-windows-tests--layout ()
  "What each window shows and where, the selected one's first."
  (mapcar (lambda (window)
            (list window (buffer-name (window-buffer window)) (window-start window) (window-point window)
                  (window-dedicated-p window)))
          (window-list nil 'never)))

(defun warm-restart-windows-tests--called (handler)
  "Call HANDLER as a restore does; the buffer it made."
  (let ((desktop-buffer-mode-handlers (list (cons 'warm-restart-windows-tests--view-mode handler))))
    (warm-restart--call-desktop-handler
     (list :id 1 :mode 'warm-restart-windows-tests--view-mode :name "wr-view" :directory default-directory)
     default-directory (make-hash-table))))

(ert-deftest warm-restart-a-handler-runs-free-to-wait ()
  ;; A turn that holds a window configuration cannot wait aside: a slow
  ;; directory would stop the editor.
  (cl-letf* ((held nil) (real (symbol-function 'current-window-configuration))
             ((symbol-function 'current-window-configuration) (lambda (&rest args) (setq held t) (apply real args))))
    (unwind-protect
        (warm-restart-windows-tests--called (lambda (_file name _misc) (should-not held) (get-buffer-create name)))
      (kill-buffer "wr-view"))
    (should-not held)))

;; Each of these runs in two windows: TOP, selected and part-way down the
;; user's buffer, and LOW below it.
(defmacro warm-restart-windows-tests--with-windows (&rest body)
  "Run BODY with windows `top' and `low' showing the buffer `user'."
  `(let ((user (get-buffer-create "wr-user")))
     (unwind-protect
         (save-window-excursion
           (delete-other-windows)
           (with-current-buffer user (erase-buffer) (insert (make-string 40 ?\n)))
           (switch-to-buffer user)
           (let* ((top (selected-window)) (low (split-window)))
             (set-window-start top 5)
             (set-window-point top 9)
             ,@body))
       (dolist (name '("wr-user" "wr-view" "wr-other"))
         (when (get-buffer name) (kill-buffer name))))))

(ert-deftest warm-restart-a-handler-s-windows-go-and-the-user-s-stay ()
  (warm-restart-windows-tests--with-windows
   (let ((layout (warm-restart-windows-tests--layout)))
     (warm-restart-windows-tests--called
      (lambda (_file name _misc)
        (switch-to-buffer (get-buffer-create name))
        (select-window (split-window low))
        (switch-to-buffer name)))
     (should (equal (warm-restart-windows-tests--layout) layout))
     (should (eq (selected-window) top)))))

(ert-deftest warm-restart-what-the-user-does-while-a-handler-waits-stays ()
  (warm-restart-windows-tests--with-windows
   (let ((spare (split-window low)) added)
     (warm-restart-windows-tests--called
      (lambda (_file name _misc)
        (prog1 (switch-to-buffer (get-buffer-create name))
          ;; A command of the user's: a buffer made and shown, a window
          ;; split and another deleted.
          (run-at-time 0 nil (lambda ()
                               (set-window-buffer low (get-buffer-create "wr-other"))
                               (setq added (split-window low nil t))
                               (delete-window spare)))
          (with-timeout (10) (while (not added) (accept-process-output nil 0.01))))))
     (should (equal (mapcar #'buffer-name (mapcar #'window-buffer (list top low added)))
                    '("wr-user" "wr-other" "wr-other")))
     (should (= (length (window-list nil 'never)) 3))
     (should (eq (selected-window) top)))))

(ert-deftest warm-restart-a-window-a-handler-dedicated-is-given-back ()
  (dolist (dedicated '(nil mine t))
    (warm-restart-windows-tests--with-windows
     (dolist (window (list top low)) (set-window-dedicated-p window dedicated))
     (let ((layout (warm-restart-windows-tests--layout)))
       (should (buffer-live-p (warm-restart-windows-tests--called
                               (lambda (_file name _misc)
                                 (dolist (window (list top low))
                                   (set-window-dedicated-p window nil)
                                   (set-window-buffer window (get-buffer-create name))
                                   (set-window-dedicated-p window t))
                                 (get-buffer name)))))
       (should (equal (warm-restart-windows-tests--layout) layout))))))

(ert-deftest warm-restart-a-cleanup-that-fails-keeps-the-handler-s-buffer ()
  (warm-restart-windows-tests--with-windows
   (cl-letf (((symbol-function 'set-window-buffer-start-and-point) (lambda (&rest _) (error "No"))))
     (should (equal (buffer-name (let ((debug-on-error nil))
                                   (warm-restart-windows-tests--called
                                    (lambda (_file name _misc) (set-window-buffer low (get-buffer-create name)) (get-buffer name)))))
                    "wr-view")))))

(ert-deftest warm-restart-a-handler-that-fails-leaves-the-windows-as-they-are ()
  (warm-restart-windows-tests--with-windows
   (should (equal (should-error (warm-restart-windows-tests--called
                                 (lambda (_file name _misc)
                                   (set-window-buffer low (get-buffer-create name))
                                   (error "Unreadable"))))
                  '(error "Unreadable")))
   (should (equal (buffer-name (window-buffer low)) "wr-view"))
   (should (eq (window-buffer top) user))))

(defmacro warm-restart-windows-tests--unasked (&rest body)
  "Run BODY, where asking a remote host anything is an error."
  `(let ((file-name-handler-alist
          (cons (cons "\\`/wr:" (lambda (operation &rest args)
                                  (pcase operation
                                    ('file-remote-p "/wr:host:")
                                    ((or 'expand-file-name 'abbreviate-file-name 'substitute-in-file-name 'file-name-directory
                                         'file-name-nondirectory 'file-name-as-directory 'directory-file-name 'file-name-case-insensitive-p
                                         'unhandled-file-name-directory)
                                     (let ((file-name-handler-alist nil))
                                       (if (and (eq operation 'expand-file-name) (string-prefix-p "/wr:" (car args))) (car args)
                                         (apply operation args))))
                                    (_ (error "Asked the host: %s" operation)))))
                file-name-handler-alist)))
     ,@body))

(ert-deftest warm-restart-a-remote-directory-asks-its-host-nothing ()
  (warm-restart-windows-tests--unasked
   (let* ((misc '("/wr:host:/srv/" "/wr:host:/srv/a/" "/wr:host:/srv/a/b/")) (listed nil)
          (dired (dired-restore-desktop-buffer nil "srv" misc))
          (vc (vc-dir-restore-desktop-buffer nil "*vc-dir*" '("/wr:host:/srv/" . Git))))
     (unwind-protect
         (progn
           (with-current-buffer dired
             (should (derived-mode-p 'dired-mode))
             (should (string-match-p "Not read yet" (buffer-string)))
             ;; The next restart carries it on, subdirectories and all,
             (should (equal (plist-get (warm-restart--record (list :buffer dired :strategy 'handler) nil) :misc) misc))
             ;; and a revert lists them.
             (cl-letf (((symbol-function 'dired-readin) (lambda () (push dired-directory listed)))
                       ((symbol-function 'dired-uncache) #'ignore)
                       ((symbol-function 'dired-insert-old-subdirs) (lambda (old) (setq listed (append (mapcar #'car old) listed)))))
               (revert-buffer))
             (should (equal listed '("/wr:host:/srv/a/" "/wr:host:/srv/a/b/" "/wr:host:/srv/"))))
           (with-current-buffer vc
             (should (derived-mode-p 'vc-dir-mode))
             (should (string-match-p "Not read yet" (buffer-string)))
             (let ((desktop-file-name-format 'absolute))
               (should (equal (vc-dir-desktop-buffer-misc-data "/") '("/wr:host:/srv/" . Git))))
             (let ((refreshed nil))
               (cl-letf (((symbol-function 'vc-dir-refresh) (lambda (&rest _) (setq refreshed t)))) (revert-buffer))
               (should refreshed))))
       (kill-buffer dired)
       (kill-buffer vc)))))

(ert-deftest warm-restart-vc-dir-comes-back-unshown ()
  (let ((layout (warm-restart-windows-tests--layout)) (buffer nil))
    (cl-letf (((symbol-function 'vc-dir-refresh) #'ignore))
      (setq buffer (vc-dir-restore-desktop-buffer nil "*vc-dir*" (cons default-directory 'Git))))
    (unwind-protect
        (progn (should (with-current-buffer buffer (derived-mode-p 'vc-dir-mode)))
               (should (equal (warm-restart-windows-tests--layout) layout)))
      (kill-buffer buffer))))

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

;; A checker first run in a buffer no window shows waits for its display with
;; a local `window-configuration-change-hook', as `flymake-start' does.
(ert-deftest warm-restart-a-place-left-in-another-window-is-kept ()
  (let* ((warm-restart-directory (make-temp-file "romacs-wr-" t)) (romacs-progress-state nil)
         (file (expand-file-name "place.txt" warm-restart-directory)) (ran 0)
         (find-file-hook
          (list (lambda () (add-hook 'window-configuration-change-hook (lambda () (setq ran (1+ ran))) nil t)))))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (write-region (make-string 100 ?x) nil file nil 'silent)
          (find-file file)
          (set-window-point (split-window) 55)
          (goto-char 10)
          (switch-to-buffer "*scratch*")
          (let ((image (warm-restart-write)))
            (delete-other-windows)
            (kill-buffer "place.txt")
            (warm-restart-restore-image image))
          (romacs--run-window-configuration-change-hook (selected-frame))
          (should (> ran 0))
          (should (equal (window-point (get-buffer-window "place.txt")) 55))
          (should (equal (buffer-name) "*scratch*"))
          ;; Where a session's `switch-to-buffer' goes.
          (should (= (with-current-buffer "place.txt" (point)) 10)))
      (when (get-buffer "place.txt") (kill-buffer "place.txt"))
      (delete-directory warm-restart-directory t))))

;;;; What the host is told: the launch screen waits, and no key acts

(defun warm-restart-windows-tests--told (image during)
  "Restore IMAGE as a start does, calling DURING before each record.
What the host reads before and after."
  (let ((warm-restart-windows-awaited nil) before)
    (cl-letf* ((real (symbol-function 'warm-restart--restore-one))
               ((symbol-function 'warm-restart--restore-one)
                (lambda (record &rest args) (funcall during record) (apply real record args))))
      (warm-restart-restore-image image t)
      (setq before warm-restart-windows-awaited)
      (warm-restart-windows-tests--restored))
    (list before warm-restart-windows-awaited)))

(ert-deftest warm-restart-the-host-is-told-when-the-windows-are-back ()
  (warm-restart-windows-tests--with-image image
    (let ((states nil))
      (should (equal (warm-restart-windows-tests--told
                      image (lambda (record) (push (cons (plist-get record :name) warm-restart-windows-awaited) states)))
                     '(t nil)))
      (should (equal (assoc "wr-left" states) '("wr-left" . t)))
      ;; Before the buffers no window shows.
      (should (equal (assoc "wr-view" states) '("wr-view" . nil))))))

(ert-deftest warm-restart-the-host-is-told-when-a-restore-stops ()
  (warm-restart-windows-tests--with-image image
    (should (equal (warm-restart-windows-tests--told image (lambda (_) (signal 'quit nil))) '(t nil)))
    (should (plist-get warm-restart-last-report :error))))

(ert-deftest warm-restart-dropped-keys-are-said-once-past-the-restarts-messages ()
  ;; "Session restored" and the restart's verdict follow within the second.
  (dolist (case '((1 . "Ignored 1 key typed during the restart") (12 . "Ignored 12 keys typed during the restart")))
    (let (now later)
      (cl-letf (((symbol-function 'message) (lambda (&rest args) (push (apply #'format args) now)))
                ((symbol-function 'run-with-idle-timer) (lambda (&rest args) (push args later))))
        (warm-restart-typed-dropped (car case))
        (should-not now)
        (pcase-let ((`((,seconds ,repeat ,function . ,args)) later))
          (should (and (> seconds 0) (not repeat)))
          (apply function args))
        (should (equal now (list (cdr case))))))))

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
