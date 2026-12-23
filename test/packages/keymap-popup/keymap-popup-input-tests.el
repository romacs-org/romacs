;;; keymap-popup-input-tests.el --- Keys through an open popup -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; Keyboard input through the real command loop: what a key runs, what it
;; does to a typed prefix, and what a popup leaves behind.  The fixtures
;; here serve the other keymap-popup suites too.

;;; Code:

(require 'ert)
(require 'repeat)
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
           ;; Let the command loop finish its initial setup.
           (execute-kbd-macro (kbd "C-e"))
           ,@body)
       (keymap-popup-dismiss)
       (kill-buffer source))))

(defun keymap-popup-input--clean-p ()
  "Assert that the popup's maps, buffer and hooks are gone."
  (should-not (get-buffer keymap-popup--buffer-name))
  (should-not overriding-terminal-local-map)
  (should-not pre-command-hook)
  (should-not post-command-hook)
  (should-not minibuffer-setup-hook)
  (should-not minibuffer-exit-hook))

(defun keymap-popup-input--text ()
  "Return the open popup's text."
  (with-current-buffer (keymap-popup--popup-buffer)
    (buffer-substring-no-properties (point-min) (point-max))))

(defun keymap-popup-input--active-map ()
  "Return the keymap the open popup shows."
  (keymap-popup--active-get (keymap-popup--popup-buffer) :keymap))

(defun keymap-popup-input--failure (keys)
  "Type KEYS and return the error or quit they signal, or nil."
  (let ((debug-on-error nil) (debug-on-quit nil))
    (condition-case err (progn (execute-kbd-macro keys) nil)
      ((error quit) err))))

(defun keymap-popup-input--settled-p ()
  "Assert that the open popup no longer shows a pending prefix."
  (let ((buf (keymap-popup--popup-buffer)))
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

;;; Prefix arguments

(ert-deftest keymap-popup-input-prefix-reaches-one-command ()
  "Each typed prefix reaches the next command only, popup or not."
  (pcase-dolist (`(,name ,persistent . ,properties)
                 '((direct nil) (stay-open nil :stay-open t) (persistent t)))
    (ert-info ((format "%s" name))
      (keymap-popup-input--with-source
        (let* ((observed nil) (popup (not (eq name 'direct)))
               (map (apply #'keymap-popup-input--suffix-map
                           (lambda (arg) (interactive "P") (push arg observed))
                           persistent properties)))
          (if popup (keymap-popup map) (use-local-map map))
          (execute-kbd-macro (kbd "C-u 3 a"))
          (when popup (keymap-popup-input--settled-p))
          (execute-kbd-macro (kbd "C-u a C-u - 3 a C-u C-u a a"))
          (should (equal (reverse observed) '(3 (4) -3 (16) nil)))
          (when popup
            (keymap-popup-input--settled-p)
            (execute-kbd-macro (kbd "q")))
          (keymap-popup-input--clean-p))))))

(ert-deftest keymap-popup-input-failed-command-consumes-prefix ()
  "A command that fails has used its prefix; a new one starts afresh."
  (pcase-dolist (`(,condition ,persistent . ,properties)
                 '((error nil :stay-open t) (quit nil :stay-open t) (error t) (quit t)))
    (ert-info ((format "%s persistent=%s" condition persistent))
      (keymap-popup-input--with-source
        (let* ((observed nil) (fail t))
          (keymap-popup
           (apply #'keymap-popup-input--suffix-map
                  (lambda (arg) (interactive "P")
                    (push arg observed)
                    (when fail (signal condition '("Input test"))))
                  persistent properties))
          (should (equal (keymap-popup-input--failure (kbd "C-u 3 a"))
                         (list condition "Input test")))
          (keymap-popup-input--settled-p)
          (setq fail nil)
          (execute-kbd-macro (kbd "C-u a"))
          (should (equal observed '((4) 3)))
          (execute-kbd-macro (kbd "q"))
          (keymap-popup-input--clean-p))))))

(ert-deftest keymap-popup-input-refused-key-keeps-prefix ()
  "An inapt key runs nothing and leaves its prefix to the next key.
The key may turn inapt before it is read or, from a hook, after.  C-g
then closes a persistent popup too."
  (pcase-dolist (`(,where ,when ,persistent)
                 '((entry lookup nil) (entry lookup t) (group lookup nil)
                   (entry hook nil) (entry hook t) (group hook nil)))
    (ert-info ((format "%s %s persistent=%s" where when persistent))
      (keymap-popup-input--with-source
        (let* ((inapt (eq when 'lookup)) (observed nil)
               (command (lambda (arg) (interactive "P") (push (list 'a arg) observed)))
               (next (lambda (arg) (interactive "P") (push (list 'b arg) observed)))
               (predicate (lambda () inapt))
               (map (make-sparse-keymap)))
          (keymap-set map "a" command)
          (keymap-set map "b" next)
          (keymap-popup-attach
           map (append (when (eq where 'group) (list :group (list "Guarded" :inapt-if predicate)))
                       (list "a" (append (list "Action" command :stay-open t)
                                         (when (eq where 'entry) (list :inapt-if predicate)))
                             :group "Free"
                             "b" (list "Next" next :stay-open t :c-u "Prefix")))
           :persistent persistent)
          (keymap-popup map)
          (when (eq when 'hook)
            (add-hook 'pre-command-hook
                      (lambda () (setq inapt (equal (this-command-keys-vector) [97]))) -95))
          ;; One macro: starting another would reset the pending prefix.
          (execute-kbd-macro (kbd "C-u - 3 a b"))
          (setq pre-command-hook (seq-filter #'symbolp pre-command-hook))
          (should (equal observed '((b -3))))
          (keymap-popup-input--settled-p)
          (keymap-popup-input--failure (kbd "C-g"))
          (keymap-popup-input--clean-p))))))

(ert-deftest keymap-popup-input-inapt-key-lookup-is-refused ()
  "A program that looks an inapt key up in the popup gets a refusal, not
the command; outside the popup it gets the command."
  (dolist (popup '(t nil))
    (keymap-popup-input--with-source
      (let* ((calls 0)
             (map (keymap-popup-input--suffix-map
                   (lambda () (interactive) (cl-incf calls)) nil :inapt-if #'always)))
        (if popup (keymap-popup map) (use-local-map map))
        (call-interactively (key-binding (kbd "a")))
        (should (= calls (if popup 0 1)))))))

;;; What a popup key runs

(ert-deftest keymap-popup-input-command-state-is-native ()
  "A prefix set by a command reaches the next one, and `this-command' and
`last-command' name the commands themselves."
  (dolist (persistent '(nil t))
    (keymap-popup-input--with-source
      (let* ((observed nil)
             (first (lambda (arg) (interactive "P")
                      (push (list arg this-command real-this-command) observed)
                      (setq prefix-arg 7)))
             (next (lambda (arg) (interactive "P") (push (list arg last-command) observed)))
             (map (keymap-popup-input--suffix-map first persistent :stay-open t)))
        (keymap-set map "b" next)
        (keymap-popup-attach map (list "a" (list "Action" first :stay-open t)
                                       "b" (list "Next" next :stay-open t))
                             :persistent persistent)
        (keymap-popup map)
        (execute-kbd-macro (kbd "C-u a b"))
        (should (equal observed (list (list 7 first) (list '(4) first first))))
        (should (eq last-command next))))))

(defvar keymap-popup-input--count 0)
(defun keymap-popup-input--action ()
  "Count one invocation."
  (interactive)
  (cl-incf keymap-popup-input--count))

(ert-deftest keymap-popup-input-disabled-repeated-and-macro-commands ()
  "A popup key is a native key: a disabled command is refused, C-x z
repeats what may be repeated, and a keyboard macro types its keys."
  (let ((open (lambda (command)
                (setq keymap-popup-input--count 0)
                (keymap-popup (keymap-popup-input--suffix-map command nil :stay-open t)))))
    (keymap-popup-input--with-source
      (let* ((refused 0)
             (disabled-command-function (lambda (&rest _) (cl-incf refused))))
        (put 'keymap-popup-input--action 'disabled t)
        (unwind-protect
            (progn (funcall open #'keymap-popup-input--action)
                   (execute-kbd-macro (kbd "a"))
                   (should (equal (list refused keymap-popup-input--count) '(1 0))))
          (put 'keymap-popup-input--action 'disabled nil))))
    (keymap-popup-input--with-source
      (funcall open #'keymap-popup-input--action)
      (let ((repeat-too-dangerous '(keymap-popup-input--action)))
        (should (keymap-popup-input--failure (kbd "a C-x z")))
        (should (= keymap-popup-input--count 1)))
      (funcall open #'keymap-popup-input--action)
      (execute-kbd-macro (kbd "a C-x z"))
      (should (= keymap-popup-input--count 2)))
    ;; A key refused as it is pressed is no command to repeat.
    (keymap-popup-input--with-source
      (let ((inapt nil))
        (setq keymap-popup-input--count 0)
        (keymap-popup (keymap-popup-input--suffix-map #'keymap-popup-input--action nil
                                                      :stay-open t :inapt-if (lambda () inapt)))
        (add-hook 'pre-command-hook
                  (lambda () (when (equal (this-command-keys-vector) [97]) (setq inapt t))) -95)
        (execute-kbd-macro (kbd "a C-x z C-e"))
        (should (= keymap-popup-input--count 0))))
    (keymap-popup-input--with-source
      (fset 'keymap-popup-input--macro (kbd "x"))
      (unwind-protect
          (progn (funcall open 'keymap-popup-input--macro)
                 (execute-kbd-macro (kbd "a"))
                 (should (equal (buffer-string) "x")))
        (fmakunbound 'keymap-popup-input--macro)))))

(defvar keymap-popup-input--seen nil)
(defvar keymap-popup-input--switch nil)
(keymap-popup-define keymap-popup-input--switch-map
  "a" ("Action" :switch keymap-popup-input--switch))

(defun keymap-popup-input--record (arg)
  "Record ARG and the command identities."
  (interactive "P")
  (push (list arg this-command real-this-command this-original-command)
        keymap-popup-input--seen))

(defun keymap-popup-input--remapped (map command)
  "Remap COMMAND in MAP to the recorder, and the recorder to a failure."
  (setq keymap-popup-input--seen nil)
  (keymap-set map (format "<remap> <%s>" command) #'keymap-popup-input--record)
  (keymap-set map "<remap> <keymap-popup-input--record>"
              (lambda () (interactive) (ert-fail "Remapped twice")))
  map)

(ert-deftest keymap-popup-input-remaps-once ()
  "A remapped command runs once, under its own names, with its prefix."
  (pcase-dolist (`(,name ,persistent . ,properties)
                 `((close nil) (stay nil :stay-open t) (persistent t)
                   (apt nil :inapt-if ,#'ignore) (switch) (undescribed t)))
    (ert-info ((format "%s" name))
      (keymap-popup-input--with-source
        (let* ((map (if (eq name 'switch) (copy-keymap keymap-popup-input--switch-map)
                      (apply #'keymap-popup-input--suffix-map
                             (if (eq name 'undescribed) #'ignore #'forward-char)
                             persistent properties)))
               (original (if (eq name 'undescribed) 'forward-char (keymap-lookup map "a"))))
          (keymap-popup-input--remapped map original)
          (keymap-popup map)
          ;; The popup's own key must yield to a new, undescribed binding.
          (when (eq name 'undescribed) (keymap-set map "a" #'forward-char))
          (execute-kbd-macro (kbd "C-u - 3 a"))
          (should (equal keymap-popup-input--seen
                         `((-3 keymap-popup-input--record keymap-popup-input--record
                               ,original)))))))))

(ert-deftest keymap-popup-input-kept-handler-outlives-popup ()
  "A handler looked up while the popup was open runs the live command,
remapped once, after it closed."
  (keymap-popup-input--with-source
    (let ((map (keymap-popup-input--remapped
                (keymap-popup-input--suffix-map #'forward-char nil :stay-open t)
                'forward-char)))
      (use-local-map map)
      (keymap-popup map)
      (let ((handler (nth 2 (keymap-popup--raw-local-event-binding
                             (keymap-popup--active-get (keymap-popup--popup-buffer) :wrapper-map)
                             ?a)))
            (current-prefix-arg -3))
        (keymap-popup-dismiss)
        (call-interactively handler)
        (should (equal keymap-popup-input--seen
                       '((-3 keymap-popup-input--record keymap-popup-input--record
                             forward-char))))))))

;;; The pressed row

(ert-deftest keymap-popup-input-press-acts-on-drawn-row ()
  "The command sees the row as it was drawn: no label runs between the
key and its command, and a row hidden at the draw stays out."
  (dolist (persistent '(nil t))
    (keymap-popup-input--with-source
      (let* ((draws 0) (at-press nil) (seen nil) (later nil) (later-draws 0)
             (label (lambda () (propertize (format "Row-%d" (cl-incf draws)) 'datum draws)))
             (command (lambda () (interactive)
                        (push (list draws (keymap-popup-entry) later-draws) seen)))
             (note (lambda ()
                     (setq at-press draws)
                     (when (equal (this-command-keys-vector) [97]) (setq later t))))
             (map (make-sparse-keymap)))
        (keymap-set map "a" command)
        (keymap-set map "b" #'ignore)
        (keymap-popup-attach
         map (list "a" (append (list label command :c-u "Prefix")
                               (unless persistent '(:stay-open t)))
                   "b" (list (lambda () (cl-incf later-draws) "Later") #'ignore
                             :if (lambda () later)))
         :persistent persistent)
        (keymap-popup map)
        (add-hook 'pre-command-hook note -100)
        (execute-kbd-macro (kbd "C-u a"))
        (remove-hook 'pre-command-hook note)
        (pcase-let* ((`((,draws-then ,entry ,later-then)) seen)
                     (shown (plist-get entry :description)))
          (should (equal (list draws-then later-then) (list at-press 0)))
          (should (equal (plist-get entry :key) "a"))
          (should (equal-including-properties
                   shown (propertize (format "Row-%d" at-press) 'datum at-press))))
        (keymap-popup-input--settled-p)
        (should-not (keymap-popup-entry))))))

(ert-deftest keymap-popup-input-row-lasts-for-its-command ()
  "The row outlives the popup its key closes and a minibuffer its command
reads; the minibuffer's own commands and later calls see none."
  (keymap-popup-input--with-source
    (let* ((seen nil)
           (command (lambda () (interactive) (push (plist-get (keymap-popup-entry) :key) seen))))
      (keymap-popup (keymap-popup-input--suffix-map command nil))
      (execute-kbd-macro (kbd "a"))
      (keymap-popup-input--clean-p)
      (funcall command)
      (should (equal seen '(nil "a")))))
  (keymap-popup-input--with-source
    (let* ((seen nil) (inner nil)
           (note (lambda () (when (minibufferp) (push (keymap-popup-entry) inner))))
           (command (lambda () (interactive)
                      (add-hook 'pre-command-hook note)
                      (unwind-protect (read-string "Text: ")
                        (remove-hook 'pre-command-hook note))
                      (push (plist-get (keymap-popup-entry) :key) seen))))
      (keymap-popup (keymap-popup-input--suffix-map command nil :stay-open t))
      (execute-kbd-macro (kbd "a x y RET"))
      (should (equal seen '("a")))
      (should (equal inner '(nil nil nil))))))

;;; Submenus and the minibuffer

(defun keymap-popup-input--nested ()
  "Return (ROOT CHILD OTHER), ROOT opening CHILD on s and OTHER on d."
  (let ((child (keymap-popup-input--suffix-map #'ignore nil :stay-open t))
        (other (keymap-popup-input--suffix-map #'ignore nil))
        (root (make-sparse-keymap)))
    (keymap-set root "s" (lambda () (interactive) (keymap-popup child)))
    (keymap-set root "d" (lambda () (interactive) (keymap-popup other)))
    (keymap-popup-attach root (list "s" (list "Child" :keymap child)
                                    "d" (list "Other" :keymap other)))
    (list root child other)))

(ert-deftest keymap-popup-input-back-out-of-submenus ()
  "The exit key and C-g each go back one menu, then close; any other
command that closes closes every menu."
  (pcase-dolist (`(,key ,one-back) '(("q" t) ("C-g" t) ("x" nil)))
    (ert-info (key)
      (keymap-popup-input--with-source
        (pcase-let ((`(,root ,child ,_) (keymap-popup-input--nested)))
          (keymap-set child "x" #'ignore)
          (keymap-popup root)
          (execute-kbd-macro (kbd "s"))
          (should (eq (keymap-popup-input--active-map) child))
          (keymap-popup-input--failure (kbd key))
          (when one-back
            (should (eq (keymap-popup-input--active-map) root))
            (keymap-popup-input--failure (kbd key)))
          (keymap-popup-input--clean-p))))))

(ert-deftest keymap-popup-input-parent-key-in-submenu ()
  "A key only the parent binds runs its live binding and starts a fresh
popup; a key the child binds is the child's."
  (dolist (key '("s" "d"))
    (ert-info (key)
      (keymap-popup-input--with-source
        (pcase-let ((`(,root ,child ,other) (keymap-popup-input--nested)))
          (keymap-popup root)
          (execute-kbd-macro (kbd "s"))
          (let ((old (keymap-popup--popup-buffer)))
            (execute-kbd-macro (kbd key))
            (should-not (buffer-live-p old))
            (should (eq (keymap-popup-input--active-map) (if (equal key "s") child other)))
            (should-not (keymap-popup--session-get (keymap-popup--popup-buffer) :stack)))
          (execute-kbd-macro (kbd "q"))
          (keymap-popup-input--clean-p)))))
  (dolist (owner '(root child))
    (ert-info ((format "s rebound in the %s" owner))
      (keymap-popup-input--with-source
        (pcase-let ((`(,root ,child ,_) (keymap-popup-input--nested))
                    (called 0))
          (keymap-popup root)
          (execute-kbd-macro (kbd "s"))
          (keymap-set (if (eq owner 'root) root child) "s"
                      (lambda () (interactive) (cl-incf called)))
          (execute-kbd-macro (kbd "s"))
          (should (= called 1))
          (keymap-popup-input--clean-p))))))

(ert-deftest keymap-popup-input-minibuffer-takes-the-keys ()
  "While a submenu's command reads, and reads again inside that read, the
typed keys are text; afterwards the submenu's keys win again."
  (keymap-popup-input--with-source
    (let* ((enable-recursive-minibuffers t) (answers nil) (calls nil)
           (root (make-sparse-keymap)) (child (make-sparse-keymap))
           (ask (lambda () (interactive)
                  (push (minibuffer-with-setup-hook
                            (lambda ()
                              (keymap-local-set
                               "C-c i" (lambda () (interactive)
                                         (push (read-string "Inner: ") answers))))
                          (read-string "Outer: "))
                        answers))))
      (dolist (row (list (list root "a" (lambda () (interactive) (push 'root calls)))
                         (list child "a" (lambda () (interactive) (push 'child calls)))
                         (list child "r" ask)))
        (keymap-set (car row) (nth 1 row) (nth 2 row)))
      (keymap-popup-attach child (list "a" (list "Child" (keymap-lookup child "a") :stay-open t)
                                       "r" (list "Read" ask :stay-open t)))
      (keymap-popup-attach root (list "a" (list "Root" (keymap-lookup root "a") :stay-open t)
                                      "s" (list "Sub" :keymap child)))
      (keymap-popup root)
      (execute-kbd-macro (kbd "s r a q C-c i r a RET r q RET"))
      (should (equal answers '("aqrq" "ra")))
      (should-not calls)
      (execute-kbd-macro (kbd "a q a"))
      (should (equal calls '(root child)))
      (execute-kbd-macro (kbd "q"))
      (keymap-popup-input--clean-p))))

(ert-deftest keymap-popup-input-lazy-submenu ()
  "A submenu's function runs once each time its key or row is entered,
never to draw; one that opens another popup keeps that popup."
  (keymap-popup-input--with-source
    (let* ((root (make-sparse-keymap)) (builds 0)
           (child (keymap-popup-input--suffix-map #'ignore nil))
           (factory (lambda () (cl-incf builds) child)))
      (keymap-popup-attach root (list "c" (list "Child" :keymap factory)))
      (keymap-popup root)
      (should (commandp (key-binding (kbd "c"))))
      (should (= builds 0))
      (execute-kbd-macro (kbd "c q c"))
      (should (eq (keymap-popup-input--active-map) child))
      (should (= builds 2))))
  (keymap-popup-input--with-source
    (let* ((root (make-sparse-keymap))
           (successor (keymap-popup-input--suffix-map #'forward-char nil)))
      (keymap-popup-attach
       root (list "c" (list "Child" :keymap
                            (lambda () (keymap-popup successor)
                              (keymap-popup-input--suffix-map #'ignore nil)))))
      (keymap-popup root)
      (execute-kbd-macro (kbd "c"))
      (should (eq (keymap-popup-input--active-map) successor))
      (execute-kbd-macro (kbd "q"))
      (keymap-popup-input--clean-p))))

;;; The popup's own keys

(ert-deftest keymap-popup-input-control-keys-win ()
  "The exit key, C-u and the paging keys beat a menu's own bindings, and
no row shows a key that cannot run.  An exit key beats the paging keys it
begins or begins with.  Rows: the exit key, the keys typed, the keys whose
rows show, those that ran, and what C-v and M-v are bound to."
  (pcase-dolist
      (`(,exit ,keys ,shown ,runs ,next ,previous)
       '(("q" "q" ("C-c a" "a") nil keymap-popup-next-page keymap-popup-previous-page)
         ("C-g" "q" ("q" "C-c a" "a") ("q") keymap-popup-next-page keymap-popup-previous-page)
         ("C-v" "C-v" ("q" "C-c a" "a") nil ignore keymap-popup-previous-page)
         ("C-v q" "C-v q" ("q" "C-c a" "a") nil nil keymap-popup-previous-page)
         ("ESC" "C-u a" ("q" "C-c a" "a") ("a") keymap-popup-next-page nil)
         ("C-c" "C-u a" ("q" "a") ("a") keymap-popup-next-page keymap-popup-previous-page)
         ("C-u" "C-u a" ("q" "C-c a" "a") ("a") keymap-popup-next-page
          keymap-popup-previous-page)))
    (ert-info ((format "exit %s" exit))
      (keymap-popup-input--with-source
        (let ((map (make-sparse-keymap)) (ran nil))
          (keymap-popup-attach
           map (mapcan (lambda (key)
                         (let ((command (lambda () (interactive) (push key ran))))
                           (keymap-set map key command)
                           (list key (list (format "<%s>" key) command))))
                       (if (equal exit "C-v q") (list "q" "C-u" "C-c a" "a")
                         (list "q" "C-u" "C-v" "C-c a" "a")))
           :exit-key exit)
          (keymap-popup map)
          (should (equal (let ((text (keymap-popup-input--text)))
                           (seq-filter (lambda (key) (string-search (format "<%s>" key) text))
                                       '("q" "C-u" "C-v" "C-c a" "a")))
                         shown))
          (dolist (page `(("C-v" ,next) ("M-v" ,previous)))
            (let ((binding (key-binding (kbd (car page)))))
              (should (eq (and (symbolp binding) binding) (cadr page)))))
          (keymap-popup-input--failure (kbd keys))
          (should (equal ran runs))
          (should-not (keymap-popup--popup-buffer)))))))

;;; Closing

(defun keymap-popup-input--exit-hook-case (command drive &optional stay-open)
  "Check that DRIVE closes a popup for COMMAND and runs its exit hook once,
in the opening window, after the popup's window went.  With STAY-OPEN,
type the key that keeps it open first."
  (keymap-popup-input--with-source
    (let* ((origin-window (selected-window)) (window nil) (observed nil)
           (keymap-popup-backend #'keymap-popup-backend-side-window)
           (keymap-popup-exit-hook
            (list (lambda () (push (list (current-buffer) (selected-window) (window-live-p window))
                                   observed)))))
      (keymap-popup (keymap-popup-input--suffix-map command nil :stay-open stay-open))
      (setq window (get-buffer-window (keymap-popup--popup-buffer)))
      (should-not (eq window origin-window))
      (when stay-open (execute-kbd-macro (kbd "a")))
      (should (window-live-p window))
      (should-not observed)
      (funcall drive)
      (should (equal observed (list (list source origin-window nil))))
      ;; A command that failed ran no `post-command-hook'; the next does.
      (execute-kbd-macro (kbd "C-e"))
      (keymap-popup-input--clean-p))))

(ert-deftest keymap-popup-input-exit-hook ()
  "Every way out runs the exit hook once, where the popup was opened."
  (let ((type (lambda (keys) (lambda () (keymap-popup-input--failure (kbd keys))))))
    (pcase-dolist
        (`(,name . ,arguments)
         `((selection ignore ,(funcall type "a"))
           (exit-key-elsewhere
            ignore ,(lambda ()
                      (select-window (split-window-right))
                      (switch-to-buffer (get-buffer-create " *keymap-popup-elsewhere*"))
                      (execute-kbd-macro (kbd "q"))
                      (kill-buffer " *keymap-popup-elsewhere*")))
           (keyboard-quit ignore ,(funcall type "C-g"))
           (command-error
            ,(lambda () (interactive) (user-error "Exit hook test"))
            ,(lambda () (should (equal (keymap-popup-input--failure (kbd "a"))
                                       '(user-error "Exit hook test")))))
           (after-staying-open ignore ,(funcall type "q") t)))
      (ert-info ((format "%s" name))
        (apply #'keymap-popup-input--exit-hook-case arguments)))))

(ert-deftest keymap-popup-input-open-hook-runs-in-the-opening-buffer ()
  "The open hook runs once, in the opening buffer, before the popup shows."
  (keymap-popup-input--with-source
    (let* ((seen nil)
           (keymap-popup-open-hook
            (list (lambda () (push (list (current-buffer) (keymap-popup--popup-buffer)) seen)))))
      (keymap-popup (keymap-popup-input--suffix-map #'ignore nil))
      (execute-kbd-macro (kbd "q"))
      (should (equal seen (list (list source nil)))))))

(ert-deftest keymap-popup-input-deleted-window-closes-popup ()
  "Once its window went, a popup's key does nothing and the popup is gone."
  (pcase-dolist (`(,name . ,delete)
                 `((delete-other-windows . ,(lambda (&rest _) (delete-other-windows)))
                   (configuration . ,(lambda (_ before) (set-window-configuration before)))
                   (ignored-parameters
                    . ,(lambda (window _)
                         (let ((ignore-window-parameters t)) (delete-window window))))))
    (ert-info ((format "%s" name))
      (keymap-popup-input--with-source
        (let* ((before (current-window-configuration)) (hits 0) (exits 0)
               (keymap-popup-backend #'keymap-popup-backend-side-window)
               (keymap-popup-exit-hook (list (lambda () (cl-incf exits)))))
          (keymap-popup (keymap-popup-input--suffix-map
                         (lambda () (interactive) (cl-incf hits)) nil :stay-open t))
          (let ((window (get-buffer-window (keymap-popup--popup-buffer))))
            (funcall delete window before)
            (should-not (window-live-p window)))
          (execute-kbd-macro (kbd "a"))
          (should (equal (list hits exits) '(0 1)))
          (keymap-popup-input--clean-p))))))

;;; Failing callbacks

(ert-deftest keymap-popup-input-predicate-failure-runs-nothing ()
  "A predicate that signals, at lookup or later at the keep check, reports
its first failure once and runs no command; the popup it leaves, or the
one it opened, still works."
  (pcase-dolist (`(,condition ,stage ,once ,successor ,exit)
                 '((error lookup t nil "q") (quit lookup nil nil "C-g")
                   (error lookup nil t "C-g") (quit lookup t t "q")
                   (error keep t nil "C-g") (quit keep t t "q")))
    (ert-info ((format "%S" (list condition stage once successor exit)))
      (keymap-popup-input--with-source
        (let* ((armed nil) (failures 0) (effects 0) (next-effects 0)
               (next (keymap-popup-input--suffix-map
                      (lambda () (interactive) (cl-incf next-effects)) nil :stay-open t))
               (map (keymap-popup-input--suffix-map
                     (lambda () (interactive) (cl-incf effects)) nil :stay-open t
                     :inapt-if (lambda ()
                                 (when armed
                                   (cl-incf failures)
                                   (when once (setq armed nil))
                                   (when successor (keymap-popup next))
                                   (signal condition (list "Predicate" failures)))))))
          (keymap-popup map)
          (if (eq stage 'lookup) (setq armed t)
            (add-hook 'pre-command-hook (lambda () (setq armed t)) -95))
          (should (equal (keymap-popup-input--failure (kbd "a")) (list condition "Predicate" 1)))
          (setq armed nil
                pre-command-hook (seq-remove (lambda (hook) (interpreted-function-p hook))
                                             pre-command-hook))
          (should (equal (list failures effects next-effects) '(1 0 0)))
          (should (eq (keymap-popup-input--active-map) (if successor next map)))
          (execute-kbd-macro (kbd "a"))
          (should (equal (list effects next-effects) (if successor '(0 1) '(1 0))))
          (keymap-popup-input--failure (kbd exit))
          (keymap-popup-input--clean-p))))))

(defun keymap-popup-input--refresh-failure-case (condition persistent kind ownership)
  "Check that a popup survives CONDITION from the refresh after a command.
KIND names the callback that signals, once, having done OWNERSHIP."
  (keymap-popup-input--with-source
    (let* ((effects 0) (next-effects 0) (armed nil) (messages nil)
           (next (keymap-popup-input--suffix-map
                  (lambda () (interactive) (cl-incf next-effects)) nil :stay-open t))
           (fault (lambda (where)
                    (when (and armed (eq where kind))
                      (setq armed nil)
                      (pcase ownership
                        ('dismiss (keymap-popup-dismiss))
                        ('successor (keymap-popup next)))
                      (signal condition '("Refresh failure")))))
           (action (lambda () (interactive) (when (= (cl-incf effects) 1) (setq armed t))))
           (backend (keymap-popup-backend-side-window))
           (keymap-popup-backend
            (lambda () (list :show (plist-get backend :show) :hide (plist-get backend :hide)
                             :fit (lambda (_) (funcall fault 'backend)))))
           (resolve (symbol-function 'keymap-popup--active-descriptions))
           (map (make-sparse-keymap)))
      (keymap-set map "a" action)
      (keymap-popup-attach
       map (list "a" (list (lambda () (funcall fault 'description) (format "Count=%d" effects))
                           action :stay-open t
                           :inapt-if (lambda () (funcall fault 'inapt) nil)))
       :persistent persistent)
      (keymap-popup map)
      (cl-letf (((symbol-function 'keymap-popup--active-descriptions)
                 (lambda (buf) (funcall fault 'qualification) (funcall resolve buf)))
                ((symbol-function 'message)
                 (lambda (format &rest args)
                   (when format (push (apply #'format format args) messages)))))
        (execute-kbd-macro (kbd "a")))
      (should (equal (seq-filter (lambda (text) (string-prefix-p "Popup refresh" text)) messages)
                     (list (format "Popup refresh failed: %S"
                                   (list condition "Refresh failure")))))
      (should (= effects 1))
      (if (eq ownership 'dismiss) (keymap-popup-input--clean-p)
        (execute-kbd-macro (kbd "a"))
        (if ownership (should (equal (list effects next-effects) '(1 1)))
          (should (= effects 2))
          (should (string-search "Count=2" (keymap-popup-input--text))))
        (execute-kbd-macro (kbd "q"))
        (keymap-popup-input--clean-p)))))

(ert-deftest keymap-popup-input-refresh-failure-keeps-refreshing ()
  "The refresh after a command reports a failure and stays installed; a
popup its callback closed or replaced is not revived."
  (dolist (row '((error nil description nil) (quit t description nil) (error t inapt nil)
                 (quit nil qualification nil) (error nil qualification successor)
                 (quit nil backend nil) (error nil backend dismiss)
                 (quit nil backend successor)))
    (ert-info ((format "%S" row))
      (apply #'keymap-popup-input--refresh-failure-case row))))

(provide 'keymap-popup-input-tests)
;;; keymap-popup-input-tests.el ends here
