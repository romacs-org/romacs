;;; romacs-animate-tests.el --- Animations hold hooks only while shown  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-animate)
(require 'romacs-working)
(require 'romacs-landing)
(require 'romacs-key-hint)

(defun romacs-animate-tests--woken ()
  "Which of the wakes of a command, a resize and a focus change are held."
  (list (and (memq #'romacs-animate--wake (default-value 'post-command-hook)) t)
        (and (memq #'romacs-animate--wake (default-value 'window-size-change-functions)) t)
        (and (advice-function-member-p #'romacs-animate--wake after-focus-change-function) t)))

(defconst romacs-animate-tests--all '(t t t))
(defconst romacs-animate-tests--none '(nil nil nil))

(defmacro romacs-animate-tests--with (buffer &rest body)
  "Run BODY with no animation registered, motion on and BUFFER a new buffer
not shown."
  (declare (indent 1))
  `(let ((romacs-animate--animations nil) (romacs-animate--awake nil) (romacs-animate--elements nil)
         (romacs-animate--retry nil)
         (post-command-hook nil) (window-size-change-functions nil)
         (after-focus-change-function #'ignore) (timer-list nil)
         (origin (window-buffer)) (,buffer (generate-new-buffer " *animate-test*")))
     (cl-letf (((symbol-function 'romacs-animate-motion-p) (lambda () t)))
       (unwind-protect (progn ,@body)
         (set-window-buffer (selected-window) origin)
         (mapc (lambda (animation) (romacs-animate-stop (car animation)))
               (copy-sequence romacs-animate--animations))
         (kill-buffer ,buffer)))))

(defun romacs-animate-tests--shown (buffer)
  "Show BUFFER in the selected window, as a redisplay's window change tells it."
  (set-window-buffer (selected-window) buffer)
  (with-current-buffer buffer
    (run-hook-with-args 'window-buffer-change-functions (selected-window))))

(defun romacs-animate-tests--hidden-then-shown (start stop)
  "Hold what START registers in a hidden buffer, then in a shown one."
  (romacs-animate-tests--with buffer
    (funcall start buffer)
    (romacs-animate--wake)
    (should (equal (romacs-animate-tests--woken) romacs-animate-tests--none))
    (romacs-animate-tests--shown buffer)
    (should (equal (romacs-animate-tests--woken) romacs-animate-tests--all))
    ;; The command that hides it runs its post-command hook last.
    (set-window-buffer (selected-window) origin)
    (run-hooks 'post-command-hook)
    (should (equal (romacs-animate-tests--woken) romacs-animate-tests--none))
    (romacs-animate-tests--shown buffer)
    (should (equal (romacs-animate-tests--woken) romacs-animate-tests--all))
    (funcall stop buffer)
    (should (equal (romacs-animate-tests--woken) romacs-animate-tests--none))
    (should-not (with-current-buffer buffer (memq #'romacs-animate--shown window-buffer-change-functions)))))

(ert-deftest romacs-animate-wakes-in-a-buffer-whose-mode-changed ()
  "A new major mode in an animation's buffer leaves it the wake it is shown
by, and the end that killing the buffer brings."
  (romacs-animate-tests--with buffer
    (romacs-animate-start 'romacs-animate-tests-mode buffer 10 #'ignore #'ignore)
    (romacs-animate--wake)
    (with-current-buffer buffer (fundamental-mode))
    (romacs-animate-tests--shown buffer)
    (should (memq (romacs-animate--get 'romacs-animate-tests-mode) romacs-animate--awake))
    (kill-buffer buffer)
    (should-not romacs-animate--animations)))

(ert-deftest romacs-animate-holds-no-hook-for-a-hidden-animation ()
  (romacs-animate-tests--hidden-then-shown
   (lambda (buffer) (romacs-animate-start 'romacs-animate-tests buffer 25 #'ignore #'ignore))
   (lambda (_) (romacs-animate-stop 'romacs-animate-tests))))

(ert-deftest romacs-animate-holds-no-hook-for-a-hidden-logo ()
  (romacs-animate-tests--hidden-then-shown
   (lambda (buffer) (with-current-buffer buffer (romacs-landing)))
   (lambda (_) (romacs-animate-stop 'romacs-landing))))

(ert-deftest romacs-animate-holds-no-hook-for-a-hidden-working-chat ()
  (romacs-animate-tests--hidden-then-shown
   (lambda (buffer)
     (with-current-buffer buffer (insert (make-string 10 ?\s)))
     (romacs-working-show buffer buffer (with-current-buffer buffer (copy-marker 1)) 10 'running))
   (lambda (buffer) (romacs-working-stop buffer))))

;; A command that hides a buffer and one that shows it again before the
;; redisplay that would tell of either: no window change is recorded.
(ert-deftest romacs-animate-keeps-the-hooks-until-a-hidden-buffer-is-recorded ()
  (romacs-animate-tests--with buffer
    (romacs-animate-start 'romacs-animate-tests buffer 25 #'ignore #'ignore)
    (romacs-animate-tests--shown buffer)
    (romacs--window-change-record)
    (set-window-buffer (selected-window) origin)
    (run-hooks 'post-command-hook)
    (should (equal (romacs-animate-tests--woken) romacs-animate-tests--all))
    (set-window-buffer (selected-window) buffer)
    (run-hooks 'post-command-hook)
    (should (equal (romacs-animate-tests--woken) romacs-animate-tests--all))
    (set-window-buffer (selected-window) origin)
    (romacs--window-change-record)
    (run-hooks 'post-command-hook)
    (should (equal (romacs-animate-tests--woken) romacs-animate-tests--none))))

;; The same, its window deleted and revived (a tab left and come back to).
(ert-deftest romacs-animate-keeps-the-hooks-for-a-window-deleted-unrecorded ()
  (romacs-animate-tests--with buffer
    (save-window-excursion
      (let ((window (split-window)))
        (set-window-buffer window buffer)
        (romacs-animate-start 'romacs-animate-tests buffer 25 #'ignore #'ignore)
        (romacs-animate--wake)
        (romacs--window-change-record)
        (delete-window window)
        (run-hooks 'post-command-hook)
        (should (equal (romacs-animate-tests--woken) romacs-animate-tests--all))
        (romacs--window-change-record)
        (run-hooks 'post-command-hook)
        (should (equal (romacs-animate-tests--woken) romacs-animate-tests--none))))))

;; The display's entry of one hidden goes as it hides, and one wake looks
;; at each hidden animation once.
(ert-deftest romacs-animate-leaves-hidden-animations-alone ()
  (romacs-animate-tests--with shown
    (let ((hidden (generate-new-buffer " *animate-test-hidden*")) (looked 0))
      (unwind-protect
          (progn
            (romacs-animate-start 'romacs-animate-tests-hidden hidden 25 #'ignore #'ignore)
            (romacs-animate-start 'romacs-animate-tests-shown shown 25 #'ignore #'ignore)
            (romacs-animate-tests--shown shown)
            (setq romacs-animate--elements (list (list (romacs-animate--slot (romacs-animate--get 'romacs-animate-tests-hidden) :key) 'window hidden)))
            (setq romacs-animate--awake (copy-sequence romacs-animate--animations))
            (romacs-animate--wake)
            (should-not romacs-animate--elements)
            (cl-letf (((symbol-function 'romacs-animate--windows) (lambda (_) (cl-incf looked) nil)))
              (romacs-animate--wake)
              (should (< looked 5))
              (should-not (memq (romacs-animate--get 'romacs-animate-tests-hidden) romacs-animate--awake))
              (romacs-animate-tests--shown hidden)
              (should (memq (romacs-animate--get 'romacs-animate-tests-hidden) romacs-animate--awake))))
        (kill-buffer hidden)))))

;; A refresh (a running tool's output) before any wake has seen the buffer
;; shown gives the display an entry, which must go as the buffer hides.
(ert-deftest romacs-animate-forgets-an-entry-given-before-its-wake ()
  (romacs-animate-tests--with buffer
    (cl-letf (((symbol-function 'romacs-animate--display-p) (lambda () t)))
      (romacs-animate-start 'romacs-animate-tests buffer 25 #'ignore
                            (lambda (_) (list :start 1 :cols 1 :rows 1 :kind 'x)))
      (romacs-animate--wake)
      (should-not romacs-animate--awake)
      (set-window-buffer (selected-window) buffer)
      (romacs-animate-refresh 'romacs-animate-tests)
      (should romacs-animate--elements)
      (set-window-buffer (selected-window) origin)
      (romacs--window-change-record)
      (romacs-animate--wake)
      (should-not romacs-animate--elements))))

(ert-deftest romacs-animate-gives-a-child-frame-overlaid-kinds-only ()
  (romacs-animate-tests--with buffer
    (cl-letf (((symbol-function 'romacs-animate--display-p) (lambda () t)))
      (let ((child (romacs--create-frame `((parent-frame . ,(selected-frame)) (width . 20) (height . 3))))
            (kind '(beacon 1 default)))
        (unwind-protect
            (progn
              (set-window-buffer (frame-root-window child) buffer)
              (romacs-animate-start 'romacs-animate-tests buffer 25 #'ignore
                                    (lambda (_) (list :start 1 :cols 1 :rows 1 :kind kind)))
              (romacs-animate-refresh 'romacs-animate-tests)
              (should (equal (mapcar #'cadr romacs-animate--elements) (list (frame-root-window child))))
              ;; A logo or a thread stays the top-level frame's.
              (setq kind '(logo 0.5 0))
              (romacs-animate-refresh 'romacs-animate-tests)
              (should-not romacs-animate--elements))
          (delete-frame child))))))

(ert-deftest romacs-animate-wakes-as-a-layer-shows-its-buffer-again ()
  (romacs-animate-tests--with buffer
    (should (memq #'romacs-animate--shown (default-value 'romacs-layer-show-functions)))
    (romacs-animate-start 'romacs-animate-tests buffer 25 #'ignore #'ignore)
    (set-window-buffer (selected-window) buffer)
    (run-hook-with-args 'romacs-layer-show-functions (selected-frame))
    (should (equal (romacs-animate-tests--woken) romacs-animate-tests--all))))

;; A hidden layer's frame may be made visible by itself, with no window
;; change and no `romacs-layer-show-functions'.
(ert-deftest romacs-animate-finds-a-layer-made-visible-directly ()
  (romacs-animate-tests--with shown
    (cl-letf (((symbol-function 'romacs-animate--display-p) (lambda () t)))
      (let ((child (romacs--create-frame `((parent-frame . ,(selected-frame)) (width . 20) (height . 3))))
            (layer (generate-new-buffer " *animate-test-layer*"))
            (element (lambda (_) (list :start 1 :cols 1 :rows 1 :kind '(beacon 1 default)))))
        (cl-flet ((drawn () (run-hooks 'post-command-hook)
                    (and (memq (frame-root-window child) (mapcar #'cadr romacs-animate--elements)) t)))
          (unwind-protect
              (progn
                (set-window-buffer (frame-root-window child) layer)
                (romacs-animate-start 'romacs-animate-tests-shown shown 25 #'ignore element)
                (romacs-animate-start 'romacs-animate-tests-layer layer 25 #'ignore element)
                (romacs-animate-tests--shown shown)
                (make-frame-visible child)
                (should (drawn))
                (make-frame-invisible child)
                (romacs--window-change-record)
                (should-not (drawn))
                (make-frame-visible child)
                (should (drawn)))
            (delete-frame child)
            (kill-buffer layer)))))))

(ert-deftest romacs-animate-holds-the-hooks-while-one-of-many-is-shown ()
  (romacs-animate-tests--with shown
    (let ((hidden (generate-new-buffer " *animate-test-hidden*")))
      (unwind-protect
          (progn
            (romacs-animate-start 'romacs-animate-tests-hidden hidden 25 #'ignore #'ignore)
            (romacs-animate-start 'romacs-animate-tests-shown shown 25 #'ignore #'ignore)
            (romacs-animate-tests--shown shown)
            (should (equal (romacs-animate-tests--woken) romacs-animate-tests--all))
            (romacs-animate-stop 'romacs-animate-tests-shown)
            (should (equal (romacs-animate-tests--woken) romacs-animate-tests--none)))
        (kill-buffer hidden)))))

(ert-deftest romacs-animate-draws-a-still-frame-again-only-on-a-new-size ()
  (romacs-animate-tests--with buffer
    (let ((drawn 0))
      (save-window-excursion
        (romacs-animate-start 'romacs-animate-tests buffer 25 (lambda (_) (cl-incf drawn)) #'ignore)
        (romacs-animate-tests--shown buffer)
        (should (= drawn 1))
        (run-hooks 'post-command-hook)
        (should (= drawn 1))
        (set-window-buffer (split-window) origin)
        (run-hook-with-args 'window-size-change-functions (selected-frame))
        (should (= drawn 2))
        (run-hooks 'post-command-hook)
        (should (= drawn 2))))))

(ert-deftest romacs-animate-an-option-set-by-no-command-stills-the-display ()
  "What the display draws stands still once `romacs-animation' says so,
whoever set it: no command need follow."
  (let ((moves (symbol-function 'romacs-animate-motion-p)) (value (default-value 'romacs-animation)))
    (romacs-animate-tests--with buffer
      (cl-letf (((symbol-function 'romacs-animate-motion-p) moves)
                ((symbol-function 'romacs-animate--display-p) (lambda () t)))
        (unwind-protect
            (cl-flet ((moving () (sleep-for 0.01) (mapcar (lambda (entry) (nth 7 entry)) romacs-animate--elements)))
              (set-default 'romacs-animation t)
              (romacs-animate-start 'romacs-animate-tests buffer 25 #'ignore
                                    (lambda (_) (list :start 1 :cols 1 :rows 1 :kind 'x)))
              (set-window-buffer (selected-window) buffer)
              (should (equal (moving) '(t)))
              (set-default 'romacs-animation 'reduced)
              (should (equal (moving) '(still))))
          (set-default 'romacs-animation value))))))

(provide 'romacs-animate-tests)
;;; romacs-animate-tests.el ends here
