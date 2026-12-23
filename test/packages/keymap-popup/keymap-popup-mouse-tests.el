;;; keymap-popup-mouse-tests.el --- Clicks on a popup's rows -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; Synthetic mouse events through the real command loop.  A click on a row
;; types the row's key in the buffer the popup was opened from; anything
;; else about the popup's mouse must change nothing.

;;; Code:

(require 'ert)
(require 'keymap-popup)
(require 'keymap-popup-input-tests)

(defun keymap-popup-mouse-test--position (text)
  "Return a mouse position on TEXT in the current popup."
  (let* ((buf (keymap-popup--popup-buffer))
         (window (get-buffer-window buf)))
    (with-current-buffer buf
      (save-excursion
        (goto-char (point-min))
        (search-forward text)
        (list window (- (point) (length text)) '(2 . 1) 0)))))

(defun keymap-popup-mouse-test--click (position)
  "Return a complete single left click at POSITION."
  (vector (list 'down-mouse-1 position) (list 'mouse-1 position)))

(defun keymap-popup-mouse-test--click-text (text)
  "Click on TEXT in the current popup."
  (execute-kbd-macro (keymap-popup-mouse-test--click (keymap-popup-mouse-test--position text))))

(defun keymap-popup-mouse-test--on-replay (function)
  "Call FUNCTION once a click has queued its row's key, before it is read."
  (add-hook 'post-command-hook
            (lambda ()
              (when (and (eq (car-safe last-input-event) 'mouse-1) unread-command-events)
                (funcall function)))))

;;; A click is its row's key

(ert-deftest keymap-popup-mouse-test-click-is-the-row-s-key ()
  "The command, the hooks and the command history see one thing, whether
the row's key was typed or its label clicked."
  (dolist (stay '(nil t persistent))
    (dolist (method '(key click))
      (ert-info ((format "stay=%s %s" stay method))
        (keymap-popup-input--with-source
          (insert "Draft")
          (let* ((observed nil) (hooked 0)
                 (command (lambda (arg) (interactive "P")
                            (push (list (current-buffer) (point) arg last-prefix-arg
                                        (eq this-command real-this-command) last-command
                                        last-command-event (this-command-keys-vector))
                                  observed)))
                 (map (keymap-popup-input--suffix-map
                       command (eq stay 'persistent) :stay-open (eq stay t)))
                 (press (lambda (prefix)
                          (execute-kbd-macro
                           (vconcat (kbd prefix)
                                    (if (eq method 'key) "a"
                                      (keymap-popup-mouse-test--click
                                       (keymap-popup-mouse-test--position "Action"))))))))
            (keymap-popup map)
            (add-hook 'pre-command-hook
                      (lambda () (when (equal (this-command-keys-vector) [97])
                                   (cl-incf hooked)))
                      90)
            (when stay
              (execute-kbd-macro (kbd "C-u 2 a"))
              (setq observed nil hooked 0))
            (funcall press "C-u - 3")
            (setq pre-command-hook (remq (car (last pre-command-hook)) pre-command-hook))
            (should (= hooked 1))
            (should (= (length observed) 1))
            (pcase-let ((`((,buffer ,point ,arg ,_ ,same ,_ ,event ,keys)) observed))
              (should (equal (list buffer point arg same event keys)
                             (list source 6 -3 t ?a [97]))))
            (should (eq last-command command))
            (if (not stay) (should-not (keymap-popup--popup-buffer))
              (keymap-popup-input--settled-p)
              (execute-kbd-macro (kbd "q")))
            (keymap-popup-input--clean-p)))))))

(ert-deftest keymap-popup-mouse-test-history-matches-the-keyboard ()
  "`last-command' and `last-prefix-arg' after clicks are what keys leave."
  (keymap-popup-input--with-source
    (let* ((observed nil)
           (command (lambda () (interactive)
                      (push (list last-command current-prefix-arg last-prefix-arg) observed))))
      (keymap-popup (keymap-popup-input--suffix-map command nil :stay-open t))
      (let ((click (keymap-popup-mouse-test--click (keymap-popup-mouse-test--position "Action"))))
        (execute-kbd-macro (vconcat (kbd "a") click click))
        (should (equal (mapcar #'car (seq-take observed 2)) (list command command)))
        (execute-kbd-macro (kbd "C-u 2 a C-u 3 a"))
        (let ((typed (cdar observed)))
          (execute-kbd-macro (kbd "C-u 2 a"))
          (execute-kbd-macro (vconcat (kbd "C-u 3") click))
          (should (equal (cdar observed) typed)))))))

(ert-deftest keymap-popup-mouse-test-key-spellings-and-remapping ()
  "Rows of every kind of key replay their keys, a remapped command's too."
  (pcase-dolist (`(,key ,remapped) '(("TAB") ("RET") ("M-a" t) ("M-ESC f") ("ESC ESC f")
                                     ("<f5>" t) ("C-c a" t)))
    (ert-info (key)
      (keymap-popup-input--with-source
        (let* ((map (make-sparse-keymap)) (seen nil)
               (action (lambda () (interactive) (push (this-command-keys-vector) seen)))
               (command (if remapped #'forward-char action)))
          (keymap-set map key command)
          (keymap-set map "<remap> <forward-char>" action)
          (keymap-popup-attach map (list key (list "Move" command)))
          (keymap-popup map)
          (keymap-popup-mouse-test--click-text "Move")
          (should (equal seen (list (key-parse key))))
          (keymap-popup-input--clean-p))))))

(defvar keymap-popup-mouse-test--switch nil)
(keymap-popup-define keymap-popup-mouse-test--switch-map
  "s" ("Toggle" :switch keymap-popup-mouse-test--switch))

(ert-deftest keymap-popup-mouse-test-switch-and-submenu ()
  "Clicks enter a submenu and turn its switch, in the source buffer."
  (keymap-popup-input--with-source
    (setq-local keymap-popup-mouse-test--switch nil)
    (let ((root (make-sparse-keymap)) (child keymap-popup-mouse-test--switch-map))
      (keymap-set root "s" child)
      (keymap-popup-attach root (list "s" (list "Child" :keymap child)))
      (keymap-popup root)
      (keymap-popup-mouse-test--click-text "Child")
      (should (eq (keymap-popup-input--active-map) child))
      (keymap-popup-mouse-test--click-text "Toggle")
      (should keymap-popup-mouse-test--switch)
      (should (string-search "Toggle [on]" (keymap-popup-input--text)))
      (execute-kbd-macro (kbd "q"))
      (should (eq (keymap-popup-input--active-map) root)))))

(ert-deftest keymap-popup-mouse-test-other-window-selected ()
  "A click runs in the source window even from another; a click beside the
rows leaves the other selected.  A window the action selects stays."
  (keymap-popup-input--with-source
    (insert "Source")
    (goto-char 3)
    (let ((window (selected-window)) (other (split-window-right))
          (foreign (generate-new-buffer " *mouse-other-window*")))
      (unwind-protect
          (progn
            (set-window-buffer other foreign)
            (keymap-popup (keymap-popup-input--suffix-map
                           (lambda () (interactive) (insert "!")) t))
            (let ((popup (car (keymap-popup-mouse-test--position "Action"))))
              (select-window other)
              (execute-kbd-macro
               (keymap-popup-mouse-test--click (list popup 1 '(0 . 0) 0))))
            (should (eq (selected-window) other))
            (keymap-popup-mouse-test--click-text "Action")
            (should (eq (selected-window) window))
            (should (equal (buffer-string) "So!urce"))
            (should (= (buffer-size foreign) 0))
            (keymap-popup (keymap-popup-input--suffix-map
                           (lambda () (interactive) (select-window other)) nil))
            (keymap-popup-mouse-test--click-text "Action")
            (should (eq (selected-window) other)))
        (keymap-popup-dismiss)
        (kill-buffer foreign)))))

(ert-deftest keymap-popup-mouse-test-later-hook-decides-the-buffer ()
  "A hook that changes buffers after the key was read governs a click as
it governs a key."
  (dolist (method '(key click))
    (keymap-popup-input--with-source
      (let ((foreign (generate-new-buffer " *mouse-hook-target*")))
        (unwind-protect
            (progn
              (keymap-popup (keymap-popup-input--suffix-map
                             (lambda () (interactive) (insert "TYPED")) nil))
              (add-hook 'pre-command-hook
                        (lambda () (when (equal (this-command-keys-vector) [97])
                                     (keymap-popup-dismiss)
                                     (switch-to-buffer foreign)))
                        10)
              (if (eq method 'key) (execute-kbd-macro "a")
                (keymap-popup-mouse-test--click-text "Action"))
              (should (= (buffer-size source) 0))
              (should (equal (with-current-buffer foreign (buffer-string)) "TYPED")))
          (kill-buffer foreign))))))

;;; Clicks that must do nothing

(ert-deftest keymap-popup-mouse-test-gestures ()
  "Only a press and release on one row acts: not a click beside the rows,
a drag, a double or a triple click, nor a release somewhere else.  The
prefix typed before them waits for the click that acts."
  (keymap-popup-input--with-source
    (let* ((called nil)
           (command (lambda (arg) (interactive "P") (push arg called)))
           (map (make-sparse-keymap)))
      (keymap-set map "a" command)
      (keymap-set map "b" command)
      (keymap-popup-attach map (list "a" (list "Action" command :stay-open t)
                                     "b" (list "Other" command :stay-open t)))
      (keymap-popup map)
      (let* ((row (keymap-popup-mouse-test--position "Action"))
             (other (keymap-popup-mouse-test--position "Other"))
             (blank (list (car row) 1 '(0 . 0) 0)))
        (pcase-dolist (`(,name . ,events)
                       `((orphan (mouse-1 ,row))
                         (blank (down-mouse-1 ,blank) (mouse-1 ,blank))
                         (onto-row (down-mouse-1 ,blank) (mouse-1 ,row))
                         (off-row (down-mouse-1 ,row) (mouse-1 ,blank))
                         (other-row (down-mouse-1 ,row) (mouse-1 ,other))
                         (drag (down-mouse-1 ,row) (drag-mouse-1 ,row ,blank))
                         (double (double-down-mouse-1 ,row) (double-mouse-1 ,row))
                         (triple (triple-down-mouse-1 ,row) (triple-mouse-1 ,row))))
          (ert-info ((format "%s" name))
            (setq called nil)
            (execute-kbd-macro (vconcat (kbd "C-u 3") events
                                        (keymap-popup-mouse-test--click row)))
            (should (equal called '(3)))))))))

(ert-deftest keymap-popup-mouse-test-press-belongs-to-its-popup ()
  "A press does not carry over to a popup or submenu opened before the
release; that popup's own clicks work."
  (dolist (change '(replacement submenu))
    (ert-info ((format "%s" change))
      (keymap-popup-input--with-source
        (let* ((called 0)
               (map (keymap-popup-input--suffix-map
                     (lambda () (interactive) (cl-incf called)) nil :stay-open t)))
          (keymap-popup map)
          (execute-kbd-macro
           (vector (list 'down-mouse-1 (keymap-popup-mouse-test--position "Action"))))
          (if (eq change 'replacement) (keymap-popup map)
            (keymap-popup--push-submenu (keymap-popup--popup-buffer) map))
          (execute-kbd-macro
           (vector (list 'mouse-1 (keymap-popup-mouse-test--position "Action"))))
          (should (= called 0))
          (keymap-popup-mouse-test--click-text "Action")
          (should (= called 1)))))))

(ert-deftest keymap-popup-mouse-test-stale-rows-are-refused ()
  "A drawn row that no longer stands for its key refuses the click, and
the popup stays open."
  (dolist (change '(hidden inapt group-hidden group-inapt rebound removed))
    (ert-info ((format "%s" change))
      (keymap-popup-input--with-source
        (let* ((now nil) (called nil)
               (command (lambda () (interactive) (setq called t)))
               (map (make-sparse-keymap))
               (at (lambda (name) (and (eq now name) t))))
          (keymap-set map "a" command)
          (keymap-popup-attach
           map (list :group (list "Group" :if (lambda () (not (funcall at 'group-hidden)))
                                  :inapt-if (lambda () (funcall at 'group-inapt)))
                     "a" (list "Action" command :stay-open t
                               :if (lambda () (not (funcall at 'hidden)))
                               :inapt-if (lambda () (funcall at 'inapt)))))
          (keymap-popup map)
          (setq now change)
          (pcase change
            ('rebound (keymap-set map "a" (lambda () (interactive) (setq called 'other))))
            ('removed (keymap-unset map "a")))
          (keymap-popup-mouse-test--click-text "Action")
          (should-not called)
          (should (eq (car-safe last-input-event) 'mouse-1)) ; No key was typed.
          (should (keymap-popup--popup-buffer))
          (should (eq (current-buffer) source)))))))

(ert-deftest keymap-popup-mouse-test-queued-key-is-revalidated ()
  "Between a click and the reading of its key the row can be rebound, the
popup closed or replaced, or the source left or killed.  The key is then
dropped, and what was typed after the click still arrives."
  (dolist (change '(rebind dismiss replace source-window source-death prefix))
    (ert-info ((format "%s" change))
      (keymap-popup-input--with-source
        (let* ((calls nil) (other (generate-new-buffer " *mouse-other*"))
               (command (lambda () (interactive) (push 'old calls)))
               (new (lambda () (interactive) (push 'new calls)))
               (keys (if (eq change 'prefix) "C-c x" "a"))
               (map (make-sparse-keymap)) (other-map (make-sparse-keymap)))
          (keymap-set map keys command)
          (keymap-set other-map "a" new)
          (dolist (each (list map other-map))
            (keymap-set each "<f9>" (lambda () (interactive) (push 'after calls))))
          (keymap-popup-attach
           map (list keys (list "Action" command :stay-open (not (eq change 'prefix)))))
          (keymap-popup-attach other-map (list "a" (list "Other" new)))
          (use-local-map other-map)
          (unwind-protect
              (progn
                (keymap-popup map)
                (keymap-popup-mouse-test--on-replay
                 (lambda ()
                   (setq unread-command-events (append unread-command-events (list 'f9)))
                   (pcase change
                     ('rebind (keymap-set map "a" new))
                     ('dismiss (keymap-popup-dismiss))
                     ('replace (keymap-popup other-map))
                     ('source-window (switch-to-buffer other) (use-local-map other-map))
                     ('source-death (kill-buffer source) (switch-to-buffer other)
                                    (use-local-map other-map))
                     ;; "C-c" alone now runs a command: "x" must not be typed.
                     ('prefix (keymap-set map "C-c" new)))))
                (keymap-popup-mouse-test--click-text "Action")
                (setq post-command-hook nil)
                (while unread-command-events
                  (let ((event (pop unread-command-events)))
                    (execute-kbd-macro (vector (if (eq (car-safe event) t) (cdr event) event)))))
                (should (equal calls '(after)))
                (should (= (buffer-size) 0)))
            (kill-buffer other)))))))

(ert-deftest keymap-popup-mouse-test-foreign-source-window ()
  "A click does nothing once the source window shows another buffer."
  (keymap-popup-input--with-source
    (let ((called nil) (foreign (generate-new-buffer " *mouse-foreign*")))
      (unwind-protect
          (progn
            (keymap-popup (keymap-popup-input--suffix-map
                           (lambda () (interactive) (setq called t)) nil))
            (let ((position (keymap-popup-mouse-test--position "Action")))
              (set-window-buffer (selected-window) foreign)
              (set-buffer foreign)
              (execute-kbd-macro (keymap-popup-mouse-test--click position)))
            (should-not called)
            (should (eq (current-buffer) foreign))
            (should (= (buffer-size) 0)))
        (keymap-popup-dismiss)
        (kill-buffer foreign)))))

;;; Submenus around a click

(ert-deftest keymap-popup-mouse-test-navigation-retires-a-press ()
  "Entering and leaving a submenu between press and release, or between a
click and its key, drops the click though the same menu is back."
  (dolist (when '(pressed queued))
    (ert-info ((format "%s" when))
      (keymap-popup-input--with-source
        (let* ((calls 0)
               (command (lambda () (interactive) (cl-incf calls)))
               (root (make-sparse-keymap))
               (child (keymap-popup-input--suffix-map #'ignore nil :stay-open t)))
          (keymap-set root "a" command)
          (keymap-popup-attach root (list "a" (list "Action" command :stay-open t)
                                          "s" (list "Child" :keymap child)))
          (keymap-popup root)
          (let* ((buf (keymap-popup--popup-buffer))
                 (row (keymap-popup-mouse-test--position "Action")))
            (if (eq when 'pressed)
                (execute-kbd-macro (vconcat (vector (list 'down-mouse-1 row)) (kbd "s q")
                                            (vector (list 'mouse-1 row))))
              (keymap-popup-mouse-test--on-replay
               (lambda ()
                 (keymap-popup--push-submenu buf child)
                 ;; Leave through the native exit, without reading a key.
                 (cl-letf (((symbol-function 'this-command-keys-vector) (lambda () [?q])))
                   (funcall (keymap-popup--active-get buf :exit-function)))))
              (execute-kbd-macro (keymap-popup-mouse-test--click row))
              (setq post-command-hook (seq-filter #'symbolp post-command-hook)))
            (should (eq (keymap-popup-input--active-map) root))
            (should (= calls 0))
            (should-not unread-command-events)
            (keymap-popup-mouse-test--click-text "Action")
            (should (= calls 1))))))))

;;; A source that changed

(defun keymap-popup-mouse-test--repurpose (change)
  "Make the current source another document as CHANGE says, writing no file."
  (pcase change
    ('mode (text-mode))
    ('mode-and-back (text-mode) (fundamental-mode))
    ((or 'file 'file-and-back)
     ;; Keep the mode: the visited file alone is a boundary.
     (let ((change-major-mode-with-file-name nil)
           (auto-save-default nil) (create-lockfiles nil))
       (set-visited-file-name
        (make-temp-name (expand-file-name "keymap-popup-source-" temporary-file-directory)) t)
       (when (eq change 'file-and-back) (set-visited-file-name nil t))
       (set-buffer-modified-p nil)))))

(ert-deftest keymap-popup-mouse-test-repurposed-source ()
  "A source that changed mode or file, even back again, takes no click
meant for what it was; a new popup on it does."
  (pcase-dolist (`(,stage ,change)
                 '((release mode-and-back) (release file) (replay mode) (replay file-and-back)))
    (ert-info ((format "%s %s" stage change))
      (keymap-popup-input--with-source
        (insert "Draft")
        (let ((map (keymap-popup-input--suffix-map
                    (lambda () (interactive) (insert "!")) nil :stay-open t)))
          (keymap-popup map)
          (let ((row (keymap-popup-mouse-test--position "Action")))
            (execute-kbd-macro (vector (list 'down-mouse-1 row)))
            (if (eq stage 'release) (keymap-popup-mouse-test--repurpose change)
              (keymap-popup-mouse-test--on-replay
               (lambda () (keymap-popup-mouse-test--repurpose change))))
            (execute-kbd-macro (vector (list 'mouse-1 row)))
            (should-not unread-command-events)
            (execute-kbd-macro (keymap-popup-mouse-test--click row))
            (should (equal (buffer-string) "Draft")))
          (setq post-command-hook nil)
          (keymap-popup map)
          (keymap-popup-mouse-test--click-text "Action")
          (should (equal (buffer-string) "Draft!"))
          (set-buffer-modified-p nil))))))

(ert-deftest keymap-popup-mouse-test-renamed-source-and-its-hooks ()
  "A renamed source still takes clicks, and closing removes only the
popup's hooks from it."
  (keymap-popup-input--with-source
    (let ((observed nil))
      (add-hook 'change-major-mode-hook #'ignore nil t)
      (add-hook 'after-set-visited-file-name-hook #'ignore nil t)
      (keymap-popup (keymap-popup-input--suffix-map
                     (lambda () (interactive) (push (current-buffer) observed)) nil))
      (rename-buffer (generate-new-buffer-name " *renamed-mouse-source*"))
      (keymap-popup-mouse-test--click-text "Action")
      (should (equal observed (list source)))
      (should (equal change-major-mode-hook '(ignore t)))
      (should (equal after-set-visited-file-name-hook '(ignore t))))))

;;; Failing callbacks

(defvar keymap-popup-mouse-test--checking nil
  "Non-nil while a queued click checks that its row is current.")

(defmacro keymap-popup-mouse-test--marking-checks (&rest body)
  "Run BODY with `keymap-popup-mouse-test--checking' set during checks."
  (declare (indent 0) (debug t))
  `(let ((mark (lambda (check &rest args)
                 (let ((keymap-popup-mouse-test--checking t)) (apply check args)))))
     (unwind-protect
         (progn (advice-add 'keymap-popup--mouse-current-p :around mark) ,@body)
       (advice-remove 'keymap-popup--mouse-current-p mark))))

(ert-deftest keymap-popup-mouse-test-failing-predicate-runs-nothing ()
  "A predicate that signals as the click is released, as its key is looked
up or as its row is checked, reports that first failure and runs nothing;
the popup left, or opened, by it still works."
  (pcase-dolist (`(,stage ,condition ,property ,group ,successor)
                 '((release error :if nil nil) (release quit :inapt-if t nil)
                   (lookup error :inapt-if nil nil) (lookup quit :if t t)
                   (check quit :inapt-if nil nil) (check error :if t nil)
                   (check error :inapt-if nil t)))
    (ert-info ((format "%S" (list stage condition property group successor)))
      (keymap-popup-input--with-source
        (let* ((armed nil) (failures 0) (effects 0) (next-effects 0)
               (next (keymap-popup-input--suffix-map
                      (lambda () (interactive) (cl-incf next-effects)) nil :stay-open t))
               (action (lambda () (interactive) (cl-incf effects)))
               (predicate
                (lambda ()
                  (when (and armed (eq keymap-popup-mouse-test--checking (not (eq stage 'lookup))))
                    (cl-incf failures)
                    (when successor (keymap-popup next))
                    (signal condition (list "Mouse failure" failures)))
                  (eq property :if)))
               (map (make-sparse-keymap)))
          (keymap-set map "a" action)
          (keymap-popup-attach
           map (append (when group (list :group (list "Group" property predicate)))
                       (list "a" (append (list "Action" action :stay-open t)
                                         (unless group (list property predicate))))))
          (keymap-popup map)
          (let ((row (keymap-popup-mouse-test--position "Action")))
            (execute-kbd-macro (vector (list 'down-mouse-1 row)))
            (if (eq stage 'release) (setq armed t)
              (keymap-popup-mouse-test--on-replay (lambda () (setq armed t))))
            (keymap-popup-mouse-test--marking-checks
              (should (equal (keymap-popup-input--failure (vector (list 'mouse-1 row)))
                             (list condition "Mouse failure" 1)))))
          (setq armed nil post-command-hook (seq-filter #'symbolp post-command-hook))
          (should (equal (list failures effects next-effects) '(1 0 0)))
          (should-not unread-command-events)
          (should (eq (keymap-popup-input--active-map) (if successor next map)))
          (execute-kbd-macro (kbd "a"))
          (should (= (+ effects next-effects) 1))
          (execute-kbd-macro (kbd "q"))
          (keymap-popup-input--clean-p))))))

(ert-deftest keymap-popup-mouse-test-filter-changes-the-source ()
  "A menu filter that repurposes the source while the click is checked, or
in the last lookup after it, stops the click; one that only looks does not."
  (pcase-dolist (`(,stage ,change) '((check mode) (final file) (final nil)))
    (ert-info ((format "%s %s" stage change))
      (keymap-popup-input--with-source
        (insert "Draft")
        (let* ((armed nil) (reached nil)
               (command (lambda () (interactive) (insert "!")))
               (map (keymap-popup-input--suffix-map command nil)))
          (keymap-set
           map "a"
           (list 'menu-item "" command :filter
                 (lambda (binding)
                   (when (and armed (not reached)
                              (seq-some (lambda (frame)
                                          (and (symbolp (cadr frame))
                                               (equal (symbol-name (cadr frame))
                                                      "keymap-popup--mouse-replay")))
                                        (backtrace-frames))
                              (eq keymap-popup-mouse-test--checking (eq stage 'check)))
                     (setq reached t)
                     (when change (keymap-popup-mouse-test--repurpose change)))
                   binding)))
          (keymap-popup map)
          (keymap-popup-mouse-test--on-replay (lambda () (setq armed t)))
          (keymap-popup-mouse-test--marking-checks (keymap-popup-mouse-test--click-text "Action"))
          (should reached)
          (should (equal (buffer-string) (if change "Draft" "Draft!")))
          (set-buffer-modified-p nil))))))

;;; Mouse events that are no click on a row

(ert-deftest keymap-popup-mouse-test-popup-events-leave-the-source-alone ()
  "Every mouse button on the popup, off its rows, changes nothing: not its
menus, window or source.  After one, the next key still acts and closes."
  (dolist (nested '(nil t))
    (keymap-popup-input--with-source
      (buffer-enable-undo)
      (insert "Draft")
      (undo-boundary)
      (let* ((root (keymap-popup-input--suffix-map
                    (lambda () (interactive) (insert "!")) nil))
             (window (selected-window)) (undo buffer-undo-list))
        (keymap-popup root)
        (when nested (keymap-popup--push-submenu (keymap-popup--popup-buffer) (copy-keymap root)))
        (let* ((buf (keymap-popup--popup-buffer)) (popup (get-buffer-window buf))
               (state (lambda () (list (window-live-p popup) (current-buffer) (selected-window)
                                       (keymap-popup-input--active-map)
                                       (length (keymap-popup--session-get buf :stack))
                                       (buffer-string) (point) buffer-undo-list)))
               (before (funcall state)))
          (should (equal (list source window 6 undo)
                         (list (nth 1 before) (nth 2 before) (nth 6 before) (nth 7 before))))
          (dolist (type '(down-mouse-1 mouse-1 double-mouse-1 mouse-2 mouse-3))
            (dolist (position '(1 header-line))
              (ert-info ((format "%s at %s" type position))
                (execute-kbd-macro (vector (list type (list popup position '(0 . 0) 0))))
                (should (equal (funcall state) before)))))
          (when nested
            (execute-kbd-macro (kbd "q"))
            (execute-kbd-macro (keymap-popup-mouse-test--click (list popup 1 '(0 . 0) 0)))))
        (execute-kbd-macro (kbd "a"))
        (should (equal (buffer-string) "Draft!"))
        (keymap-popup-input--clean-p)))))

(ert-deftest keymap-popup-mouse-test-source-clicks-are-native ()
  "A click in the source closes the popup and runs what it always runs."
  (dolist (custom '(nil t))
    (keymap-popup-input--with-source
      (insert "Draft")
      (let ((map (keymap-popup-input--suffix-map #'ignore nil)) (received nil)
            (event (list 'mouse-1 (list (selected-window) 2 '(1 . 0) 0))))
        (when custom
          (keymap-set map "<mouse-1>" (lambda (event) (interactive "e") (setq received event))))
        (keymap-popup map)
        (execute-kbd-macro (vector event))
        (if custom (should (equal received event)) (should (= (point) 2)))
        (keymap-popup-input--clean-p)))))

(provide 'keymap-popup-mouse-tests)
;;; keymap-popup-mouse-tests.el ends here
