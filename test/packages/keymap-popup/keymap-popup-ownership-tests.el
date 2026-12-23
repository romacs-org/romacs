;;; keymap-popup-ownership-tests.el --- What a popup owns -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; Opening and closing with real windows and failing callbacks: a popup
;; takes nothing that is not its own and leaves nothing behind.

;;; Code:
(require 'ert)
(require 'keymap-popup)

(defun keymap-popup-ownership--map (&optional label)
  "Return a small described keymap, its row named LABEL."
  (let ((map (make-sparse-keymap)))
    (keymap-set map "a" #'ignore)
    (keymap-popup-attach map (list "a" (list (or label "Action") 'ignore)))
    map))

(defmacro keymap-popup-ownership--isolated (&rest body)
  "Run BODY with disposable popup and command-loop state."
  (declare (indent 0) (debug t))
  (let ((buffers (make-symbol "buffers"))
        (prepare (make-symbol "prepare")))
    `(let ((keymap-popup--buffer-name " *keymap-popup-ownership*")
           (keymap-popup--buffer nil)
           (overriding-terminal-local-map nil)
           (pre-command-hook nil) (post-command-hook nil)
           ;; Globalized modes can schedule unrelated command hooks on Emacs 29.
           (change-major-mode-hook nil) (after-change-major-mode-hook nil)
           (minibuffer-setup-hook nil) (minibuffer-exit-hook nil)
           (,buffers nil)
           (,prepare (symbol-function 'keymap-popup--prepare-buffer)))
       (save-window-excursion
         (unwind-protect
             (cl-letf (((symbol-function 'keymap-popup--prepare-buffer)
                        (lambda ()
                          (let ((buf (funcall ,prepare)))
                            (push buf ,buffers)
                            buf))))
               ,@body)
           (condition-case nil (keymap-popup-dismiss) ((error quit) nil))
           ;; File association renames buffers: retain fixture objects, not names.
           (dolist (buf (cons (get-buffer keymap-popup--buffer-name) ,buffers))
             (when (buffer-live-p buf)
               (with-current-buffer buf
                 (setq buffer-file-name nil buffer-auto-save-file-name nil)
                 (set-buffer-modified-p nil)
                 (let ((kill-buffer-query-functions nil))
                   (kill-buffer buf))))))))))

(defun keymap-popup-ownership--failure (thunk)
  "Return the error or quit signaled by THUNK."
  (condition-case err (progn (funcall thunk) nil)
    ((error quit) err)))

(defun keymap-popup-ownership--clean-p ()
  "Assert that no package input resources remain."
  (should-not overriding-terminal-local-map)
  (should-not (default-value 'pre-command-hook))
  (should-not (default-value 'post-command-hook))
  (should-not minibuffer-setup-hook)
  (should-not minibuffer-exit-hook))

(defun keymap-popup-ownership--backend (&rest functions)
  "Return a side-window backend with the display FUNCTIONS replaced.
FUNCTIONS is a plist; each is called with the buffer after the native one."
  (lambda ()
    (let ((backend (copy-sequence (keymap-popup-backend-side-window))))
      (dolist (name '(:show :fit :hide) backend)
        (let ((native (plist-get backend name)) (after (plist-get functions name)))
          (when after
            (plist-put backend name
                       (lambda (buf) (funcall native buf) (funcall after buf)))))))))

(defun keymap-popup-ownership--repurpose (buf kind)
  "Make BUF a foreign draft, as KIND says a mode or a file buffer."
  (with-current-buffer buf
    (if (eq kind 'mode) (text-mode)
      (set-visited-file-name "/nonexistent/keymap-popup-owned" t))
    (let ((inhibit-read-only t))
      (erase-buffer)
      (insert "Foreign draft"))))

(defun keymap-popup-ownership--foreign-p (buf kind)
  "Assert that BUF is still the foreign draft of KIND, and no popup's."
  (should (buffer-live-p buf))
  (with-current-buffer buf
    (should (equal (buffer-string) "Foreign draft"))
    (should (buffer-modified-p))
    (if (eq kind 'mode) (should (eq major-mode 'text-mode))
      (should (equal buffer-file-name "/nonexistent/keymap-popup-owned")))
    (should-not keymap-popup--session)
    (dolist (hook '(kill-buffer-hook change-major-mode-hook after-set-visited-file-name-hook))
      (should-not (memq #'keymap-popup--kill-buffer-cleanup (symbol-value hook)))))
  (should-not keymap-popup--buffer)
  (keymap-popup-ownership--clean-p))

;;; Buffers

(ert-deftest keymap-popup-ownership-foreign-buffer-of-the-name ()
  "A buffer that already has the popup's name keeps its text and its map."
  (keymap-popup-ownership--isolated
    (let ((foreign (get-buffer-create keymap-popup--buffer-name))
          (map (make-sparse-keymap)))
      (with-current-buffer foreign
        (insert "Unsaved foreign text")
        (use-local-map map))
      (keymap-popup (keymap-popup-ownership--map))
      (keymap-popup-dismiss)
      (should (buffer-live-p foreign))
      (with-current-buffer foreign
        (should (equal (buffer-string) "Unsaved foreign text"))
        (should (eq (current-local-map) map))
        (should (buffer-modified-p)))
      (keymap-popup-ownership--clean-p))))

(ert-deftest keymap-popup-ownership-renamed-popup ()
  "A renamed popup buffer is still the popup: it suspends, resumes and
closes, and the buffer that took its name is left alone."
  (keymap-popup-ownership--isolated
    (keymap-popup (keymap-popup-ownership--map))
    (let ((owned (keymap-popup--popup-buffer))
          (foreign (progn (with-current-buffer (keymap-popup--popup-buffer)
                            (rename-buffer " *renamed-popup*" t))
                          (get-buffer-create keymap-popup--buffer-name))))
      (unwind-protect
          (progn
            (with-current-buffer foreign (insert "Replacement draft"))
            (keymap-popup--suspend)
            (should-not overriding-terminal-local-map)
            (keymap-popup--resume)
            (should overriding-terminal-local-map)
            (keymap-popup-dismiss)
            (should-not (buffer-live-p owned))
            (should (equal (with-current-buffer foreign (buffer-string)) "Replacement draft"))
            (keymap-popup-ownership--clean-p))
        (when (buffer-live-p owned) (kill-buffer owned))))))

(ert-deftest keymap-popup-ownership-repurposed-popup-buffer ()
  "A popup buffer that became a mode's or a file's is no longer the
popup's to kill, whether the user changed it or a display callback did,
and whether or not that callback also failed."
  (pcase-dolist (`(,kind ,during ,condition ,expected)
                 '((mode nil nil nil) (file nil nil nil)
                   (mode hide nil nil) (file hide error (error "backend failed"))
                   (file hide quit (quit "backend failed"))
                   (mode submenu error (error "backend failed"))
                   (file submenu quit (quit "backend failed"))
                   (mode show nil (error "Popup session is no longer active"))))
    (ert-info ((format "%s during %s, %s" kind during condition))
      (keymap-popup-ownership--isolated
        (let* ((buf nil) (armed nil)
               (act (lambda (stage)
                      (lambda (b)
                        (setq buf b)
                        (when (and (eq stage during) (or armed (eq stage 'show)))
                          (keymap-popup-ownership--repurpose b kind)
                          (when condition (signal condition '("backend failed")))))))
               (keymap-popup-persistent t)
               (keymap-popup-backend
                (keymap-popup-ownership--backend
                 :show (funcall act 'show) :fit (funcall act 'submenu)
                 :hide (funcall act 'hide)))
               (open (lambda () (keymap-popup (keymap-popup-ownership--map)) nil)))
          (should
           (equal (keymap-popup-ownership--failure
                   (lambda ()
                     (funcall open)
                     (setq armed t)
                     (pcase during
                       ('submenu (keymap-popup--push-submenu buf (keymap-popup-ownership--map)))
                       ('hide (keymap-popup--push-submenu buf (keymap-popup-ownership--map))
                              (keymap-popup-dismiss))
                       (_ (keymap-popup-ownership--repurpose buf kind)
                          (keymap-popup-dismiss)))))
                  expected))
          (keymap-popup-ownership--foreign-p buf kind))))))

(ert-deftest keymap-popup-ownership-one-popup-at-a-time ()
  "Opening a popup closes the last one, renamed or not, with its hooks;
killing its buffer closes it too, though its display fails to hide."
  (keymap-popup-ownership--isolated
    (let ((keymap-popup-persistent t))
      (keymap-popup (keymap-popup-ownership--map))
      (let ((first (keymap-popup--popup-buffer)))
        (with-current-buffer first (rename-buffer " *renamed-old-popup*" t))
        (keymap-popup (keymap-popup-ownership--map))
        (should-not (buffer-live-p first))
        (should (equal (list (length pre-command-hook) (length post-command-hook)) '(1 1)))
        (keymap-popup-dismiss)
        (keymap-popup-ownership--clean-p))))
  (dolist (condition '(nil error quit))
    (keymap-popup-ownership--isolated
      (let* ((keymap-popup-persistent t)
             (keymap-popup-backend
              (keymap-popup-ownership--backend
               :hide (lambda (_) (when condition (signal condition '("hide")))))))
        (keymap-popup (keymap-popup-ownership--map))
        (let ((buf (keymap-popup--popup-buffer)))
          (kill-buffer buf)
          (should-not (buffer-live-p buf))
          (keymap-popup-ownership--clean-p))))))

(ert-deftest keymap-popup-ownership-exit-hook-opens-successor ()
  "A popup the exit hook opens stays, though another was being opened."
  (keymap-popup-ownership--isolated
    (let* ((successor (make-sparse-keymap)) (opened nil)
           (keymap-popup-exit-hook
            (list (lambda () (unless opened (setq opened t) (keymap-popup successor))))))
      (keymap-set successor "z" #'ignore)
      (keymap-popup-attach successor '("z" ("Successor" ignore)))
      (keymap-popup (keymap-popup-ownership--map))
      (keymap-popup (keymap-popup-ownership--map))
      (should (eq (key-binding (kbd "z")) #'ignore))
      (should-not (eq (key-binding (kbd "a")) #'ignore))
      (keymap-popup-dismiss)
      (keymap-popup-ownership--clean-p))))

(ert-deftest keymap-popup-ownership-empty-menu-changes-nothing ()
  "A menu with nothing to show is refused, and the open popup stays."
  (keymap-popup-ownership--isolated
    (let ((invalid (make-sparse-keymap)))
      (keymap-popup-attach invalid '(keymap-popup-ownership--unbound "Missing"))
      (dolist (map (list invalid (make-sparse-keymap)))
        (should-error (keymap-popup map) :type 'user-error)
        (should-not (keymap-popup--popup-buffer)))
      (keymap-popup (keymap-popup-ownership--map))
      (let* ((buf (keymap-popup--popup-buffer)) (session (keymap-popup--session-state buf)))
        (should-error (keymap-popup invalid) :type 'user-error)
        (should-error (keymap-popup--push-submenu buf (make-sparse-keymap)) :type 'user-error)
        (should (eq (keymap-popup--popup-buffer) buf))
        (should (eq (keymap-popup--session-state buf) session))))))

;;; Windows

(ert-deftest keymap-popup-ownership-windows ()
  "Closing deletes the popup's own window only: not another window that
shows its buffer, not a window it borrowed, nor its own once that shows
something else."
  (keymap-popup-ownership--isolated
    (delete-other-windows)
    (let ((ordinary (selected-window)) (other (split-window-right)) (fits nil)
          (native-fit (symbol-function 'fit-window-to-buffer)))
      (keymap-popup (keymap-popup-ownership--map))
      (let* ((buf (keymap-popup--popup-buffer)) (popup (get-buffer-window buf)))
        (switch-to-buffer buf)
        (cl-letf (((symbol-function 'fit-window-to-buffer)
                   (lambda (window &rest args)
                     (push window fits)
                     (apply native-fit window args))))
          (keymap-popup--refresh buf))
        (should (equal fits (list popup)))
        (keymap-popup-dismiss)
        (should (equal (mapcar #'window-live-p (list ordinary other popup)) '(t t nil))))))
  (keymap-popup-ownership--isolated
    (delete-other-windows)
    (let ((ordinary (selected-window)) (shown (window-buffer))
          (keymap-popup-display-action '(display-buffer-same-window)))
      (keymap-popup (keymap-popup-ownership--map))
      (keymap-popup-dismiss)
      (should (window-live-p ordinary))
      (should (eq (window-buffer ordinary) shown))))
  (keymap-popup-ownership--isolated
    (keymap-popup (keymap-popup-ownership--map))
    (let ((owned (get-buffer-window (keymap-popup--popup-buffer)))
          (other (generate-new-buffer " *replacement-window*")))
      (unwind-protect
          (progn
            (set-window-dedicated-p owned nil)
            (set-window-buffer owned other)
            (keymap-popup-dismiss)
            (should (window-live-p owned))
            (should (eq (window-buffer owned) other)))
        (kill-buffer other)))))

(ert-deftest keymap-popup-ownership-deleted-window ()
  "Deleting the popup's window closes the popup at once, through the
window's own `delete-window' parameter, and runs the exit hook."
  (keymap-popup-ownership--isolated
    (let* ((ordinary (selected-window)) (exits nil) (deleted nil)
           (keymap-popup-exit-hook (list (lambda () (push (selected-window) exits))))
           (keymap-popup-backend
            (keymap-popup-ownership--backend
             :show (lambda (buf)
                     (set-window-parameter
                      (get-buffer-window buf) 'delete-window
                      (lambda (window)
                        (push window deleted)
                        (set-window-parameter window 'delete-window nil)
                        (delete-window window)))))))
      (keymap-popup (keymap-popup-ownership--map))
      (let* ((buf (keymap-popup--popup-buffer)) (owned (get-buffer-window buf)))
        (delete-window owned)
        (should-not (window-live-p owned))
        (should (equal deleted (list owned)))
        (should-not (buffer-live-p buf))
        (should (equal exits (list ordinary)))
        (keymap-popup-ownership--clean-p)))))

(ert-deftest keymap-popup-ownership-title-without-mode-line ()
  "A popup window that draws no mode line shows the title as its first row."
  (keymap-popup-ownership--isolated
    (delete-other-windows)
    (let ((keymap-popup-backend #'keymap-popup-backend-side-window)
          (map (keymap-popup-ownership--map)))
      (keymap-popup-attach map '("a" ("Action" ignore)) :description "Popup title")
      (keymap-popup map)
      (let* ((buf (keymap-popup--popup-buffer))
             (titled (lambda () (with-current-buffer buf
                                  (string-prefix-p "Popup title" (buffer-string))))))
        (should-not (funcall titled))
        (set-window-parameter (get-buffer-window buf) 'mode-line-format 'none)
        ;; `format-mode-line' gives batch nothing (xdisp.c).
        (let ((noninteractive nil)) (keymap-popup--refresh buf))
        (should (funcall titled))))))

;;; Failures

(ert-deftest keymap-popup-ownership-failed-launch-leaves-nothing ()
  "A launch that fails anywhere hides its display, kills its buffer and
reports the first failure, even if hiding fails too."
  (pcase-dolist (`(,stage ,condition ,hide-fails)
                 '((describe error nil) (describe quit nil) (render error nil)
                   (show quit nil) (show error t) (fit error nil) (activate quit nil)))
    (ert-info ((format "%s %s hide-fails=%s" stage condition hide-fails))
      (keymap-popup-ownership--isolated
        (let* ((fits 0) (hides 0) (buf nil) (map (keymap-popup-ownership--map))
               (fail (lambda () (signal condition '("primary"))))
               (activate (symbol-function 'keymap-popup--activate-transient-map))
               (keymap-popup-backend
                (keymap-popup-ownership--backend
                 :show (lambda (_) (when (eq stage 'show) (funcall fail)))
                 :fit (lambda (_)
                        (cl-incf fits)
                        (when (or (eq stage 'render) (and (eq stage 'fit) (= fits 2)))
                          (funcall fail)))
                 :hide (lambda (b)
                         (setq buf b)
                         (cl-incf hides)
                         (when hide-fails (error "secondary"))))))
          (when (eq stage 'describe)
            (keymap-popup-attach map (list "a" (list fail 'ignore))))
          (cl-letf (((symbol-function 'keymap-popup--activate-transient-map)
                     (lambda (b)
                       (funcall activate b)
                       (when (eq stage 'activate) (funcall fail)))))
            (should (equal (keymap-popup-ownership--failure (lambda () (keymap-popup map)))
                           (list condition "primary"))))
          (should (= hides 1))
          (should-not (buffer-live-p buf))
          (keymap-popup-ownership--clean-p)))))
  (keymap-popup-ownership--isolated
    (let ((keymap-popup-buffer-parameters '((t . nil))))
      (should-error (keymap-popup (keymap-popup-ownership--map)))
      (should-not (get-buffer keymap-popup--buffer-name))
      (keymap-popup-ownership--clean-p))))

(ert-deftest keymap-popup-ownership-failed-dismissal-finishes ()
  "A dismissal whose display fails to hide reports it and still removes
every map, hook and buffer of the nested menus."
  (dolist (condition '(error quit))
    (keymap-popup-ownership--isolated
      (let* ((keymap-popup-persistent t)
             (keymap-popup-backend
              (keymap-popup-ownership--backend
               :hide (lambda (_) (signal condition '("hide"))))))
        (keymap-popup (keymap-popup-ownership--map))
        (let ((buf (keymap-popup--popup-buffer)))
          (keymap-popup--push-submenu buf (keymap-popup-ownership--map))
          (should (equal (keymap-popup-ownership--failure #'keymap-popup-dismiss)
                         (list condition "hide")))
          (should-not (buffer-live-p buf))
          (keymap-popup-ownership--clean-p))))))

(ert-deftest keymap-popup-ownership-failed-submenu-keeps-parent ()
  "A submenu that fails to open leaves its parent as it was, text, point,
keys and hooks, and opens the next time."
  (pcase-dolist (`(,stage ,condition)
                 '((description error) (description quit) (predicate error)
                   (fit quit) (activation error)))
    (ert-info ((format "%s %s" stage condition))
      (keymap-popup-ownership--isolated
        (let* ((failing nil)
               (fail (lambda (where)
                       (when (and failing (eq where stage)) (signal condition '("submenu")))))
               (parent (keymap-popup-ownership--map "Parent")) (child (make-sparse-keymap))
               (build (symbol-function 'keymap-popup--build-wrapper-map))
               (keymap-popup-backend
                (keymap-popup-ownership--backend :fit (lambda (_) (funcall fail 'fit)))))
          (keymap-set child "b" #'forward-char)
          (keymap-popup-attach
           child (list "b" (list (lambda () (funcall fail 'description) "Child") #'forward-char
                                 :if (lambda () (funcall fail 'predicate) t)))
           :exit-key "z")
          (keymap-popup parent)
          (let* ((buf (keymap-popup--popup-buffer))
                 (state (lambda ()
                          (with-current-buffer buf
                            (list (keymap-popup--session-state buf) (buffer-string) (point)
                                  overriding-terminal-local-map
                                  (copy-sequence pre-command-hook)))))
                 (before (progn (with-current-buffer buf (goto-char 3)) (funcall state))))
            (setq failing t)
            (cl-letf (((symbol-function 'keymap-popup--build-wrapper-map)
                       (lambda (&rest args) (funcall fail 'activation) (apply build args))))
              (should (equal (keymap-popup-ownership--failure
                              (lambda () (keymap-popup--push-submenu buf child)))
                             (list condition "submenu"))))
            (cl-mapc (lambda (now then) (should (equal now then))) (funcall state) before)
            (should (eq (key-binding (kbd "a")) #'ignore))
            (setq failing nil)
            (keymap-popup--push-submenu buf child)
            (should (eq (key-binding (kbd "b")) #'forward-char))
            (keymap-popup-dismiss)
            (keymap-popup-ownership--clean-p)))))))

;;; Frames

(defun keymap-popup-ownership--delete-frame (backend)
  "Delete BACKEND's frame and check that it retires the session."
  (keymap-popup-ownership--isolated
    (let* ((keymap-popup-backend backend)
           (exits nil)
           (frame nil)
           (keymap-popup-exit-hook (list (lambda () (push (frame-live-p frame) exits)))))
      (keymap-popup (keymap-popup-ownership--map))
      (let ((buf (get-buffer keymap-popup--buffer-name)))
        (setq frame (keymap-popup--session-get buf :frame))
        (should (frame-live-p frame))
        (delete-frame frame t)
        (should-not (buffer-live-p buf))
        (should (equal exits '(nil)))
        (keymap-popup-ownership--clean-p)))))

(ert-deftest keymap-popup-ownership-deleted-frame-child ()
  (skip-unless (display-graphic-p))
  (keymap-popup-ownership--delete-frame #'keymap-popup-backend-child-frame))

(ert-deftest keymap-popup-ownership-deleted-frame-layer ()
  (skip-unless (and (display-graphic-p) (fboundp 'romacs-popup-show)))
  (keymap-popup-ownership--delete-frame #'keymap-popup-backend-layer))

(ert-deftest keymap-popup-ownership-graphical-cross-frame ()
  (skip-unless (display-graphic-p))
  (keymap-popup-ownership--isolated
    (let ((other (make-frame '((visibility . nil) (no-accept-focus . t)
                               (no-focus-on-map . t)))))
      (unwind-protect
          (dolist (backend '(keymap-popup-backend-side-window
                             keymap-popup-backend-child-frame))
            (let ((keymap-popup-backend backend)
                  (origin (selected-frame)))
              (keymap-popup (keymap-popup-ownership--map))
              (let* ((buf (get-buffer keymap-popup--buffer-name))
                     (window (keymap-popup--session-get buf :window))
                     (child (keymap-popup--session-get buf :frame)))
                (with-selected-frame other
                  (let ((ordinary (selected-window)))
                    (switch-to-buffer buf)
                    (keymap-popup--refresh buf)
                    (keymap-popup-dismiss)
                    (should (window-live-p ordinary))))
                (should (frame-live-p origin))
                (should (frame-live-p other))
                (should-not (window-live-p window))
                (when child (should-not (frame-live-p child))))))
        (when (frame-live-p other) (delete-frame other t))))))

(ert-deftest keymap-popup-ownership-graphical-child-failures ()
  (skip-unless (display-graphic-p))
  (dolist (operation '(set-window-buffer fit-frame-to-buffer make-frame-visible))
    (dolist (condition '(error quit))
      (keymap-popup-ownership--isolated
        (let ((frames (frame-list))
              (native (symbol-function operation))
              (keymap-popup-backend #'keymap-popup-backend-child-frame))
          (cl-letf (((symbol-function operation)
                     (lambda (&rest args)
                       (if (and (cdr (frame-list))
                                (not (equal frames (frame-list))))
                           (signal condition '("child creation"))
                         (apply native args)))))
            (should (equal (keymap-popup-ownership--failure
                            (lambda () (keymap-popup (keymap-popup-ownership--map))))
                           (list condition "child creation"))))
          (should (equal (frame-list) frames))
          (should-not (get-buffer keymap-popup--buffer-name))
          (keymap-popup-ownership--clean-p))))))

(provide 'keymap-popup-ownership-tests)
;;; keymap-popup-ownership-tests.el ends here
