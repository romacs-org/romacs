;;; keymap-popup-input-tests.el --- Native popup input tests -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

(require 'ert)
(require 'keymap-popup)

(defmacro keymap-popup-input--with-source (&rest body)
  "Run BODY with isolated command-loop state and a visible source buffer."
  (declare (indent 0) (debug t))
  `(let ((overriding-terminal-local-map nil)
         (pre-command-hook nil) (post-command-hook nil)
         (minibuffer-setup-hook nil) (minibuffer-exit-hook nil)
         (prefix-arg nil) (current-prefix-arg nil)
         (keymap-popup-persistent nil)
         (keymap-popup--buffer-name " *keymap-popup-input*")
         (source (generate-new-buffer " *keymap-popup-input-source*")))
     (unwind-protect
         (save-window-excursion
           (switch-to-buffer source)
           ;; Let a disposable terminal finish its initial command setup.
           (execute-kbd-macro (kbd "C-e"))
           ,@body)
       (keymap-popup-dismiss)
       (kill-buffer source))))

(defun keymap-popup-input--clean-p ()
  "Assert that native popup maps, buffers and hooks have been removed."
  (should-not (get-buffer keymap-popup--buffer-name))
  (should-not overriding-terminal-local-map)
  (should-not pre-command-hook)
  (should-not post-command-hook)
  (should-not minibuffer-setup-hook)
  (should-not minibuffer-exit-hook))

(defun keymap-popup-input--settled-p ()
  "Assert that the visible popup no longer advertises a pending prefix."
  (let ((buf (get-buffer keymap-popup--buffer-name)))
    (should (buffer-live-p buf))
    (should-not (keymap-popup--session-get buf :prefix-mode))
    (with-current-buffer buf
      (goto-char (point-min))
      (search-forward "(Prefix)")
      (should (eq (get-text-property (1- (point)) 'face) 'shadow)))))

(defun keymap-popup-input--suffix-map (command persistent &rest properties)
  "Return an action map for COMMAND, PERSISTENT and entry PROPERTIES."
  (let ((map (make-sparse-keymap)))
    (keymap-set map "a" command)
    (keymap-popup-attach
     map (list "a" (append (list "Action" command :c-u "Prefix") properties))
     :persistent persistent)
    map))

(ert-deftest keymap-popup-input-single-row-and-escape ()
  (keymap-popup-input--with-source
    (let ((map (make-sparse-keymap))
          (keymap-popup-backend #'keymap-popup-backend-side-window))
      (keymap-set map "a" #'ignore)
      (keymap-set map "b" #'forward-char)
      (keymap-popup-attach map '(:group "First" "a" ("A" ignore)
                                 :group "Second" "b" ("B" forward-char))
                           :exit-key "C-g" :description "Menu")
      (cl-letf (((symbol-function 'keymap-popup--room) (lambda (&rest _) (cons 120 38))))
        (keymap-popup map))
      (with-current-buffer (keymap-popup--popup-buffer)
        (should (string-match-p "First +Second" (buffer-string)))
        (should (string-search "C-g  cancel" (buffer-string)))))))

(ert-deftest keymap-popup-input-short-room-has-no-blank-line-above-the-footer ()
  "In a room of few rows that line is one more key's."
  (keymap-popup-input--with-source
    (dolist (rows '(5 12 13))
      (let ((map (make-sparse-keymap)) (keys (mapcar #'char-to-string (number-sequence ?a ?t)))
            (keymap-popup-backend #'keymap-popup-backend-side-window))
        (dolist (key keys) (keymap-set map key #'ignore))
        (keymap-popup-attach map (cons :group (cons "Keys" (mapcan (lambda (key) (list key (list (concat "Do " key) #'ignore))) keys)))
                             :exit-key "C-g" :description "Menu")
        ;; Two nine-column blocks fit side by side at 20, leaving no page to turn.
        (cl-letf (((symbol-function 'keymap-popup--room) (lambda (&rest _) (cons 19 rows))))
          (keymap-popup map))
        (with-current-buffer (keymap-popup--popup-buffer)
          (goto-char (point-min))
          (re-search-forward "^.*1/[0-9]+ ")
          (should (<= (line-number-at-pos) rows))
          (should (eq (= rows 13) (string-empty-p (buffer-substring (pos-bol 0) (pos-eol 0))))))))))

(ert-deftest keymap-popup-input-native-prefix-control ()
  (keymap-popup-input--with-source
    (let ((observed nil) (map (make-sparse-keymap)))
      (keymap-set map "a" (lambda (arg) (interactive "P") (push arg observed)))
      (use-local-map map)
      (execute-kbd-macro (kbd "C-u 3 a C-u a C-u - 3 a C-u C-u a a"))
      (should (equal (reverse observed) '(3 (4) -3 (16) nil))))))

(defun keymap-popup-input--repeat-prefix (persistent)
  "Check repeated accepted prefixes with PERSISTENT or stay-open dispatch."
  (keymap-popup-input--with-source
    (let* ((observed nil)
           (command (lambda (arg) (interactive "P") (push arg observed))))
      (keymap-popup (apply #'keymap-popup-input--suffix-map command persistent
                          (unless persistent '(:stay-open t))))
      (execute-kbd-macro (kbd "C-u 3 a"))
      (keymap-popup-input--settled-p)
      (execute-kbd-macro (kbd "C-u a C-u - 3 a C-u C-u a a"))
      (should (equal (reverse observed) '(3 (4) -3 (16) nil)))
      (keymap-popup-input--settled-p)
      (execute-kbd-macro (kbd "q"))
      (keymap-popup-input--clean-p))))

(ert-deftest keymap-popup-input-stay-open-consumes-prefix ()
  (keymap-popup-input--repeat-prefix nil))

(ert-deftest keymap-popup-input-persistent-consumes-prefix ()
  (keymap-popup-input--repeat-prefix t))

(ert-deftest keymap-popup-input-inapt-retains-negative-prefix ()
  (dolist (persistent '(nil t))
    (keymap-popup-input--with-source
      (let* ((observed nil)
             (command (lambda (arg) (interactive "P") (push arg observed)))
             (map (keymap-popup-input--suffix-map command persistent :stay-open t)))
        (keymap-set map "b" command)
        (keymap-popup-attach
         map (list "a" (list "Action" command :stay-open t
                             :inapt-if (lambda () t))
                   "b" (list "Accept" command :stay-open t :c-u "Prefix"))
         :persistent persistent)
        (keymap-popup map)
        ;; Keep the refused and accepted keys in one native macro: starting
        ;; another execute-kbd-macro resets the pending native prefix.
        (execute-kbd-macro (kbd "C-u - 3 a b"))
        (should (equal observed '(-3)))
        (keymap-popup-input--settled-p)
        (execute-kbd-macro (kbd "q"))
        (keymap-popup-input--clean-p)))))

(defun keymap-popup-input--failing-prefix (persistent condition)
  "Check prefix settlement when PERSISTENT dispatch signals CONDITION."
  (keymap-popup-input--with-source
    (let* ((observed nil) (fail t)
           (command (lambda (arg)
                      (interactive "P")
                      (push arg observed)
                      (when fail (signal condition '("Input test"))))))
      (keymap-popup (apply #'keymap-popup-input--suffix-map command persistent
                          (unless persistent '(:stay-open t))))
      (condition-case nil
          (execute-kbd-macro (kbd "C-u 3 a"))
        ((error quit) nil))
      ;; A command error need not run post-command-hook.
      (should (equal observed '(3)))
      (keymap-popup-input--settled-p)
      (setq fail nil)
      (execute-kbd-macro (kbd "C-u a"))
      (should (equal observed '((4) 3)))
      (execute-kbd-macro (kbd "q"))
      (keymap-popup-input--clean-p))))

(ert-deftest keymap-popup-input-stay-open-error-consumes-prefix ()
  (keymap-popup-input--failing-prefix nil 'error))

(ert-deftest keymap-popup-input-stay-open-quit-consumes-prefix ()
  (keymap-popup-input--failing-prefix nil 'quit))

(ert-deftest keymap-popup-input-persistent-error-consumes-prefix ()
  (keymap-popup-input--failing-prefix t 'error))

(ert-deftest keymap-popup-input-persistent-quit-consumes-prefix ()
  (keymap-popup-input--failing-prefix t 'quit))

(defun keymap-popup-input--submenu-fallthrough (second-key)
  "Exercise a parent-only submenu SECOND-KEY through native map teardown."
  (keymap-popup-input--with-source
    (let* ((child (keymap-popup-input--suffix-map #'ignore nil))
           (other (keymap-popup-input--suffix-map #'ignore nil))
           (root (make-sparse-keymap)))
      (keymap-set root "s" (lambda () (interactive) (keymap-popup child)))
      (keymap-set root "d" (lambda () (interactive) (keymap-popup other)))
      (keymap-popup-attach root
                          (list "s" (list "Child" :keymap child)
                                "d" (list "Other" :keymap other)))
      (keymap-popup root)
      (execute-kbd-macro (kbd "s"))
      (let ((old (get-buffer keymap-popup--buffer-name)))
        (execute-kbd-macro (kbd second-key))
        (let ((buf (get-buffer keymap-popup--buffer-name)))
          (should (buffer-live-p buf))
          (should-not (eq old buf))
          (should (eq (keymap-popup--active-get buf :keymap)
                      (if (equal second-key "s") child other)))
          (should-not (keymap-popup--session-get buf :stack))))
      (execute-kbd-macro (kbd "q"))
      (keymap-popup-input--clean-p))))

(ert-deftest keymap-popup-input-repeated-parent-submenu ()
  (keymap-popup-input--submenu-fallthrough "s"))

(ert-deftest keymap-popup-input-different-parent-submenu ()
  (keymap-popup-input--submenu-fallthrough "d"))

(ert-deftest keymap-popup-input-default-exit-and-overrides ()
  (keymap-popup-input--with-source
    (let ((map (keymap-popup-input--suffix-map #'ignore nil)))
      (dolist (key '("C-g" "q"))
        (keymap-popup map)
        (with-current-buffer (keymap-popup--popup-buffer)
          (should (string-search "C-g  cancel" (buffer-string))))
        (execute-kbd-macro (kbd key))
        (should-not (keymap-popup--popup-buffer)))
      ;; Like Window layout below C-x, a default child inherits q as back.
      (let ((child (define-keymap "q" #'quit-window "a" #'ignore)))
        (keymap-popup-attach child '("q" ("Quit window" quit-window) "a" ("Action" ignore)))
        (keymap-popup-attach map (list "w" (list "Windows" :keymap child)))
        (keymap-popup map)
        (execute-kbd-macro (kbd "w"))
        (should (eq (key-binding "q") #'ignore))
        (execute-kbd-macro (kbd "q q"))
        (should-not (keymap-popup--popup-buffer)))
      (keymap-set map "C-g" #'forward-char)
      (keymap-popup map)
      (should (eq (key-binding (kbd "C-g")) #'forward-char))
      (execute-kbd-macro (kbd "q"))
      (let ((keymap-popup-default-exit-key "x"))
        (keymap-popup map)
        (execute-kbd-macro (kbd "x"))
        (should-not (keymap-popup--popup-buffer))
        (keymap-popup-attach map '("a" ("Action" ignore)) :exit-key "z")
        (keymap-popup map)
        (execute-kbd-macro (kbd "z"))
        (should-not (keymap-popup--popup-buffer))))))

(ert-deftest keymap-popup-input-single-group-named-by-title ()
  (keymap-popup-input--with-source
    (let ((keymap-popup-backend
           (lambda () (plist-put (keymap-popup-backend-side-window) :title t)))
          (map (define-keymap "a" #'ignore))
          (title "Nodes"))
      (keymap-popup-attach map '(:group "Nodes" "a" ("All" ignore)) :description (lambda () title))
      (keymap-popup map)
      (with-current-buffer (keymap-popup--popup-buffer)
        (should (= (how-many "Nodes" (point-min) (point-max)) 1))
        (should (string-search "All" (buffer-string)))
        (setq title "Search")
        (keymap-popup--refresh (current-buffer))
        (should (string-search "Nodes" (buffer-string)))))))

(ert-deftest keymap-popup-input-submenu-title-follows-the-drawn-row ()
  (keymap-popup-input--with-source
    (let* ((keymap-popup-backend
            (lambda () (plist-put (keymap-popup-backend-side-window) :title t)))
           (label "Diff")
           (root (make-sparse-keymap))
           (child (make-sparse-keymap))
           (leaf (define-keymap "a" #'ignore)))
      (keymap-popup-attach leaf '("a" ("Action" ignore)) :description "Revision")
      (keymap-popup-attach child (list "r" (list "Range" :keymap leaf)))
      (keymap-popup-attach root (list "d" (list (lambda () label) :keymap child))
                           :description "Status")
      (keymap-popup root)
      (setq label "Changed since display")
      (let ((buf (keymap-popup--popup-buffer)))
        (dolist (step '(("d" "Diff +C-g  back") ("r" "Revision +C-g  back")
                        ("q" "Diff +C-g  back") ("q" "Status +C-g  cancel")))
          (execute-kbd-macro (kbd (car step)))
          (keymap-popup--refresh buf)
          (with-current-buffer buf
            (goto-char (point-min))
            (should (looking-at (concat (cadr step) "$")))))))))

(ert-deftest keymap-popup-input-submenu-keeps-the-parent-cancel-hint ()
  (keymap-popup-input--with-source
    (let* ((root (make-sparse-keymap))
           (nodes (keymap-popup-input--suffix-map #'ignore nil))
           (copy (make-sparse-keymap))
           (queried nil)
           (query (lambda () (interactive) (setq queried t))))
      (keymap-set copy "q" query)
      (keymap-popup-attach copy (list "q" (list "Query" query)) :exit-key "C-g")
      (keymap-popup-attach root (list "n" (list "Nodes" :keymap nodes)
                                      "c" (list "Copy" :keymap copy))
                           :exit-key keymap-popup-cancel-with-q)
      (keymap-popup root)
      (dolist (back '("q" "C-g"))
        (execute-kbd-macro (kbd "n"))
        (with-current-buffer (keymap-popup--popup-buffer)
          (should (string-search "C-g  back" (buffer-string))))
        (execute-kbd-macro (kbd back))
        (should (eq root (keymap-popup--active-get (keymap-popup--popup-buffer) :keymap))))
      (execute-kbd-macro (kbd "c q"))
      (should queried))))

(ert-deftest keymap-popup-input-child-binding-wins ()
  (keymap-popup-input--with-source
    (let ((child (make-sparse-keymap)) (root (make-sparse-keymap))
          (called nil))
      (keymap-set child "s" (lambda () (interactive) (setq called t)))
      (keymap-set root "s" (lambda () (interactive) (keymap-popup child)))
      (keymap-popup-attach
       child (list "s" (list "Child action" (keymap-lookup child "s"))))
      (keymap-popup-attach root (list "s" (list "Child" :keymap child)))
      (keymap-popup root)
      (execute-kbd-macro (kbd "s s"))
      (should called)
      (keymap-popup-input--clean-p))))

(ert-deftest keymap-popup-input-preserves-native-command-state ()
  (dolist (persistent '(nil t))
    (keymap-popup-input--with-source
      (let* ((observed nil) (identity nil)
             (command (lambda (arg)
                        (interactive "P")
                        (setq identity this-command)
                        (push arg observed)
                        (setq prefix-arg 7)))
             (next (lambda (arg) (interactive "P") (push arg observed)))
             (map (keymap-popup-input--suffix-map command persistent :stay-open t)))
        (keymap-set map "b" next)
        (keymap-popup-attach
         map (list "a" (list "Action" command :stay-open t :c-u "Prefix")
                   "b" (list "Next" next :stay-open t))
         :persistent persistent)
        (keymap-popup map)
        (execute-kbd-macro (kbd "C-u a b"))
        (should (equal observed '(7 (4))))
        (should (eq identity command))
        (should (eq last-command next))
        (execute-kbd-macro (kbd "q"))
        (keymap-popup-input--clean-p)))))

(ert-deftest keymap-popup-input-expired-submenu-uses-live-binding ()
  (keymap-popup-input--with-source
    (let ((root (make-sparse-keymap))
          (child (keymap-popup-input--suffix-map #'ignore nil))
          (called nil))
      (keymap-set root "s" (lambda () (interactive) (keymap-popup child)))
      (keymap-popup-attach root (list "s" (list "Child" :keymap child)))
      (keymap-popup root)
      (execute-kbd-macro (kbd "s"))
      (keymap-set root "s" (lambda () (interactive) (setq called t)))
      (execute-kbd-macro (kbd "s"))
      (should called)
      (keymap-popup-input--clean-p))))

(defun keymap-popup-input--drawn-entry (persistent)
  "Check that a press with PERSISTENT (else `:stay-open') dispatch acts on
its row as drawn: settling the prefix runs no label again before the
command, which sees the label its row showed and the label's properties.
A row hidden when the popup drew stays out of the repaint, its label
not run, though it would show now."
  (keymap-popup-input--with-source
    (let* ((draws 0) (at-press nil) (seen nil) (later nil) (later-draws 0)
           (label (lambda () (propertize (format "Row %d" (cl-incf draws)) 'input-test-datum draws)))
           (command (lambda () (interactive) (push (list draws (keymap-popup-entry) later-draws) seen)))
           ;; The hidden row would show from the press of "a" on.
           (note (lambda () (setq at-press draws)
                   (when (equal (key-description (this-command-keys-vector)) "a") (setq later t))))
           (map (make-sparse-keymap)))
      (keymap-set map "a" command)
      (keymap-set map "b" #'ignore)
      (keymap-popup-attach
       map (list "a" (append (list label command :c-u "Prefix") (unless persistent '(:stay-open t)))
                 "b" (list (lambda () (cl-incf later-draws) "Later") #'ignore :if (lambda () later)))
       :persistent persistent)
      (keymap-popup map)
      (add-hook 'pre-command-hook note -100)
      (execute-kbd-macro (kbd "C-u a"))
      (remove-hook 'pre-command-hook note)
      (pcase-let ((`((,draws-then ,entry ,later-then)) seen))
        ;; No label ran between the key and its command.
        (should (= draws-then at-press))
        (should (= later-then 0))
        (should (equal (plist-get entry :key) "a"))
        (should (equal (substring-no-properties (plist-get entry :description)) (format "Row %d" at-press)))
        (should (eql (get-text-property 0 'input-test-datum (plist-get entry :description)) at-press)))
      (keymap-popup-input--settled-p)
      ;; Outside a popup's dispatch there is no entry.
      (should-not (keymap-popup-entry))
      (execute-kbd-macro (kbd "q"))
      (keymap-popup-input--clean-p))))

(ert-deftest keymap-popup-input-persistent-press-acts-on-drawn-entry ()
  (keymap-popup-input--drawn-entry t))

(ert-deftest keymap-popup-input-stay-open-press-acts-on-drawn-entry ()
  (keymap-popup-input--drawn-entry nil))

(ert-deftest keymap-popup-input-closing-press-sees-drawn-entry ()
  "A suffix that closes its popup before it runs still sees the row."
  (keymap-popup-input--with-source
    (let* ((seen nil)
           (command (lambda () (interactive) (push (keymap-popup-entry) seen)))
           (map (make-sparse-keymap)))
      (keymap-set map "a" command)
      (keymap-popup-attach map (list "a" (list (lambda () "Shown") command)))
      (keymap-popup map)
      (execute-kbd-macro (kbd "a"))
      (should (equal (substring-no-properties (plist-get (car seen) :description)) "Shown"))
      (keymap-popup-input--clean-p)
      (funcall command)
      (should-not (car seen)))))

(ert-deftest keymap-popup-input-cancel-inside-minibuffer ()
  "C-g dismisses a menu opened from the prompt and leaves the read active."
  (keymap-popup-input--with-source
    (let ((map (copy-keymap minibuffer-local-map))
          (popup (keymap-popup-input--suffix-map #'ignore nil))
          opened cancelled answer)
      (keymap-set map "C-c C-p" (lambda () (interactive)
                                (keymap-popup popup)
                                (setq opened (keymap-popup--popup-buffer))))
      (add-hook 'post-command-hook
                (lambda ()
                  (when (eq last-command-event ?\C-g)
                    (setq cancelled (and (active-minibuffer-window)
                                         (not (keymap-popup--popup-buffer)))))))
      (local-set-key "b" (lambda () (interactive)
                           (setq answer (read-from-minibuffer "Text: " nil map))))
      (execute-kbd-macro (kbd "b x C-c C-p C-g y RET"))
      (should opened)
      (should cancelled)
      (should (equal answer "xy")))))

(ert-deftest keymap-popup-input-open-for-another-window ()
  "A menu opened in a temporary selection belongs to that view."
  (keymap-popup-input--with-source
    (let ((other (split-window)) (map (keymap-popup-input--suffix-map #'forward-char t))
          (keymap-popup-backend (lambda () (list :show #'ignore :fit #'ignore :hide #'ignore))))
      (with-temp-buffer
        (insert "abc")
        (goto-char (point-min))
        (set-window-buffer other (current-buffer))
        (with-current-buffer source
          (local-set-key "?" (lambda () (interactive)
                              (with-selected-window other (keymap-popup map))))
          (execute-kbd-macro (kbd "?"))
          (should (eq source (window-buffer)))
          (should (keymap-popup--popup-buffer))
          (execute-kbd-macro (kbd "a"))
          (should (= (window-point other) 2)))))))

(ert-deftest keymap-popup-input-hidden-source-keeps-its-menu ()
  "A menu opened from a hidden buffer can run more than one retained action."
  (keymap-popup-input--with-source
    (with-temp-buffer
      (keymap-popup (keymap-popup-input--suffix-map #'ignore nil :stay-open t))
      (execute-kbd-macro (kbd "a"))
      (should (keymap-popup--popup-buffer)))))

(ert-deftest keymap-popup-input-follow-same-buffer-in-another-window ()
  "A persistent menu acts at the new point after switching windows."
  (keymap-popup-input--with-source
    (insert "abc")
    (goto-char (point-min))
    (let ((other (split-window-right)))
      (set-window-point other 2)
      (keymap-popup (keymap-popup-input--suffix-map #'forward-char t))
      (execute-kbd-macro (kbd "C-x o a"))
      (should (eq (selected-window) other))
      (should (= (point) 3)))))

(ert-deftest keymap-popup-input-closing-a-view-releases-its-keys ()
  "The next a after ? q belongs to the exposed buffer, even for a retained row."
  (dolist (persistent '(t nil))
    (keymap-popup-input--with-source
      (let ((keymap-popup-persistent persistent)
            (map (define-keymap "q" #'quit-window "a" #'ignore)))
        (keymap-popup-attach map (list "q" (list "Close view" #'quit-window :stay-open (not persistent))
                                      "a" '("Action" ignore)) :exit-key "C-g")
        (with-temp-buffer
          (pop-to-buffer (current-buffer) '(display-buffer-pop-up-window (inhibit-same-window . t)))
          (local-set-key "?" (lambda () (interactive) (keymap-popup map)))
          (execute-kbd-macro (kbd "? q a"))
          (should (eq source (window-buffer)))
          (should (equal "a" (buffer-string)))
          (keymap-popup-input--clean-p))))))

(ert-deftest keymap-popup-input-reading-press-keeps-drawn-entry ()
  "A row whose command reads the minibuffer still sees its row after the
read; the minibuffer's own commands see none."
  (keymap-popup-input--with-source
    (let* ((seen nil) (inner nil)
           (note (lambda () (when (minibufferp) (push (keymap-popup-entry) inner))))
           (command (lambda () (interactive)
                      (add-hook 'pre-command-hook note)
                      (unwind-protect (read-string "Text: ")
                        (remove-hook 'pre-command-hook note))
                      (push (keymap-popup-entry) seen)))
           (map (make-sparse-keymap)))
      (keymap-set map "a" command)
      (keymap-popup-attach map (list "a" (list "Read" command :stay-open t)))
      (keymap-popup map)
      (execute-kbd-macro (kbd "a x y RET"))
      (should (equal (plist-get (car seen) :key) "a"))
      (should inner)
      (should-not (seq-some #'identity inner))
      (execute-kbd-macro (kbd "q"))
      (keymap-popup-input--clean-p))))

(defun keymap-popup-input--check-exit-hook (command drive &optional stay-open)
  "Open a popup for COMMAND and check its exit hook after DRIVE.
With STAY-OPEN, exercise the non-exiting action before DRIVE."
  (keymap-popup-input--with-source
    (let* ((origin-buffer (current-buffer))
           (origin-window (selected-window))
           (keymap-popup-backend #'keymap-popup-backend-side-window)
           (window nil)
           (observed nil)
           (record (lambda ()
                     (push (list (current-buffer) (selected-window)
                                 (window-live-p window))
                           observed))))
      (unwind-protect
          (progn
            (when (boundp 'keymap-popup-exit-hook)
              (add-hook 'keymap-popup-exit-hook record))
            (keymap-popup (keymap-popup-input--suffix-map command nil
                                                         :stay-open stay-open))
            (setq window (get-buffer-window (get-buffer keymap-popup--buffer-name)))
            (should (window-live-p window))
            (should-not (eq window origin-window))
            (should-not observed)
            (when stay-open
              (execute-kbd-macro (kbd "a"))
              (should (window-live-p window))
              (should-not observed))
            (funcall drive)
            (should-not (window-live-p window))
            (should (boundp 'keymap-popup-exit-hook))
            (should (equal observed (list (list origin-buffer origin-window nil)))))
        (when (boundp 'keymap-popup-exit-hook)
          (remove-hook 'keymap-popup-exit-hook record))))))

(ert-deftest keymap-popup-open-hook-runs-in-the-opening-buffer ()
  (keymap-popup-input--with-source
    (let* ((origin (current-buffer))
           (keymap-popup-backend #'keymap-popup-backend-side-window)
           (seen nil)
           (record (lambda () (push (list (current-buffer) (get-buffer keymap-popup--buffer-name)) seen))))
      (add-hook 'keymap-popup-open-hook record)
      (unwind-protect
          (progn
            (keymap-popup (keymap-popup-input--suffix-map #'ignore nil))
            ;; Once, in the opening buffer, before the popup shows.
            (should (equal seen (list (list origin nil))))
            (execute-kbd-macro (kbd "q"))
            (should (= (length seen) 1)))
        (remove-hook 'keymap-popup-open-hook record)))))

(ert-deftest keymap-popup-exit-hook-selection ()
  (let ((invocations 0))
    (keymap-popup-input--check-exit-hook
     (lambda () (interactive) (cl-incf invocations))
     (lambda ()
       (execute-kbd-macro (kbd "a"))
       (should (= invocations 1))))))

(ert-deftest keymap-popup-exit-hook-quit-key ()
  (keymap-popup-input--check-exit-hook
   #'ignore
   (lambda ()
     (with-temp-buffer
       (let ((other (split-window-right)))
         (set-window-buffer other (current-buffer))
         (select-window other)
         (execute-kbd-macro (kbd "q")))))))

(ert-deftest keymap-popup-exit-hook-keyboard-quit ()
  (keymap-popup-input--check-exit-hook
   #'ignore
   (lambda ()
     (condition-case nil (execute-kbd-macro (kbd "C-g")) (quit nil)))))

(ert-deftest keymap-popup-exit-hook-command-error ()
  (keymap-popup-input--check-exit-hook
   (lambda () (interactive) (user-error "Exit hook test command failed"))
   (lambda ()
     (should (equal (should-error (execute-kbd-macro (kbd "a")) :type 'user-error)
                    '(user-error "Exit hook test command failed"))))))

(ert-deftest keymap-popup-exit-hook-stay-open ()
  (let ((invocations 0))
    (keymap-popup-input--check-exit-hook
     (lambda () (interactive) (cl-incf invocations))
     (lambda ()
       (should (= invocations 1))
       (execute-kbd-macro (kbd "q")))
     t)))

(defun keymap-popup-input--check-deleted-display (delete)
  "Run DELETE on the popup display and reject a key resolved from that popup."
  (keymap-popup-input--with-source
    (let* ((configuration (current-window-configuration))
           (keymap-popup-backend #'keymap-popup-backend-side-window)
           (hits 0)
           (exits 0)
           (keymap-popup-exit-hook (list (lambda () (cl-incf exits)))))
      (keymap-popup
       (keymap-popup-input--suffix-map
        (lambda () (interactive) (cl-incf hits)) nil :stay-open t))
      (let ((window (get-buffer-window (get-buffer keymap-popup--buffer-name))))
        (should (window-live-p window))
        (funcall delete window configuration)
        (should-not (window-live-p window))
        (execute-kbd-macro (kbd "a"))
        (should (= hits 0))
        (should (= exits 1))
        (keymap-popup-input--clean-p)))))

(ert-deftest keymap-popup-input-display-deleted-by-delete-other-windows ()
  (keymap-popup-input--check-deleted-display
   (lambda (_window _configuration) (delete-other-windows))))

(ert-deftest keymap-popup-input-display-deleted-by-configuration-restore ()
  (keymap-popup-input--check-deleted-display
   (lambda (_window configuration) (set-window-configuration configuration))))

(ert-deftest keymap-popup-input-display-deleted-with-parameters-ignored ()
  (keymap-popup-input--check-deleted-display
   (lambda (window _configuration)
     (let ((ignore-window-parameters t)) (delete-window window)))))

(provide 'keymap-popup-input-tests)
;;; keymap-popup-input-tests.el ends here
