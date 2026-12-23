;;; keymap-popup-descriptions-tests.el --- What a popup shows -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; Which rows a popup draws, under which keys, how it lays them out, and
;; that a key obeys the row that native lookup selects right now.

;;; Code:

(require 'ert)
(require 'keymap-popup)

(defun keymap-popup-descriptions-test--map (key command label &rest properties)
  "Return a map binding KEY to COMMAND, described by LABEL and PROPERTIES."
  (let ((map (make-sparse-keymap)))
    (keymap-set map key command)
    (keymap-popup-attach map (list key (append (list label command) properties)))
    map))

(defun keymap-popup-descriptions-test--filter (map key command enabled)
  "Bind KEY in MAP to COMMAND while the function ENABLED returns non-nil."
  (keymap-set map key `(menu-item "" ,command
                                  :filter ,(lambda (command) (and (funcall enabled) command)))))

(defmacro keymap-popup-descriptions-test--with-popup (map &rest body)
  "Open MAP in a popup without a window, over a buffer \"abcdef\", and run BODY."
  (declare (indent 1) (debug t))
  `(let ((overriding-terminal-local-map nil)
         (pre-command-hook nil) (post-command-hook nil)
         (keymap-popup--buffer-name " *keymap-popup-description-test*")
         (keymap-popup-backend
          (lambda () (list :show #'ignore :fit #'ignore :hide #'ignore))))
     (save-window-excursion
       (with-temp-buffer
         (switch-to-buffer (current-buffer))
         (insert "abcdef")
         (unwind-protect (progn (keymap-popup ,map) ,@body)
           (keymap-popup-dismiss))))))

(defun keymap-popup-descriptions-test--shown ()
  "Return the open popup's rows, each \"KEY  LABEL\", without its footer."
  (with-current-buffer (keymap-popup--popup-buffer)
    (mapcar #'string-trim
            (butlast (split-string (buffer-substring-no-properties (point-min) (point-max))
                                   "\n" t)))))

(defun keymap-popup-descriptions-test--rows (map)
  "Return the rows a popup for MAP shows."
  (keymap-popup-descriptions-test--with-popup map (keymap-popup-descriptions-test--shown)))

(defun keymap-popup-descriptions-test--moved (key)
  "Type KEY at position 3 and return how far point went."
  (goto-char 3)
  (execute-kbd-macro (key-parse key))
  (- (point) 3))

;;; Which rows, under which keys

(ert-deftest keymap-popup-descriptions-test-keys-follow-bindings ()
  "A row shows the key its command has now, and goes when it has none.
Rows: the bindings of the map, its description, what shows."
  (let* ((body '(lambda () (interactive) (insert value)))
         (old (eval body '((value . "x")))) (equal-new (eval body '((value . "x")))))
    (should (equal old equal-new))
    (pcase-dolist
        (`(,name ,bindings ,description ,shown)
         `((bound (("n" next-line)) ("n" ("Next" next-line)) ("n  Next"))
           (rebound (("j" next-line)) ("n" ("Next" next-line)) ("j  Next"))
           (unbound () ("n" ("Next" next-line)) ("n  Next"))
           (replaced (("n" ignore)) ("n" ("Next" next-line)) ())
           (replaced-by-an-equal-function (("n" ,equal-new)) ("n" ("Old" ,old)) ())
           (annotated (("j" next-line)) (next-line "Next") ("j  Next"))
           ;; C-n is `next-line' globally; the menu's own map decides.
           (annotated-unbound () (next-line "Next") ())
           (one-key-twice (("n" next-line)) (next-line "First" "n" ("Second" next-line))
                          ("n  First"))
           (submenu () ("n" ("Menu" :keymap ,(make-sparse-keymap))) ("n  Menu ›"))))
      (ert-info ((format "%s" name))
        (let ((map (make-sparse-keymap)))
          (pcase-dolist (`(,key ,command) (cons '("z" ignore) bindings))
            (keymap-set map key command))
          (keymap-popup-attach map (append description '("z" ("Last" ignore))))
          (should (equal (keymap-popup-descriptions-test--rows map)
                         (append shown '("z  Last")))))))))

(ert-deftest keymap-popup-descriptions-test-inheritance-and-composition ()
  "Rows of parents and components follow native lookup: the binding that
wins shows once, one it hides does not, one moved to another key shows
there, and showing them leaves the maps alone."
  (let* ((map #'keymap-popup-descriptions-test--map)
         (child (lambda (map parent) (set-keymap-parent map parent) map))
         (parent (funcall map "p" #'beginning-of-line "Parent"))
         (moved (funcall map "x" #'forward-char "Moved"))
         (plain (make-sparse-keymap))
         (masked (funcall map "f" #'forward-char "Masked child" :if #'ignore))
         (masked-first (funcall map "f" #'forward-char "First"))
         (filtered (make-sparse-keymap)))
    (keymap-set masked-first "f" '(menu-item "" forward-char :filter ignore))
    (keymap-unset moved "x" t)
    (keymap-set moved "y" #'forward-char)
    (keymap-set masked "f" '(menu-item "" forward-char :filter ignore))
    (keymap-set filtered "p" '(menu-item "" beginning-of-line :filter ignore))
    (keymap-set plain "x" #'backward-char)
    (keymap-set plain "y" #'forward-char)
    (pcase-dolist
        (`(,name ,map ,shown)
         `((through-a-plain-child ,(funcall child (make-sparse-keymap) parent) ("p  Parent"))
           (shadowed ,(funcall child (funcall map "p" #'end-of-line "Child") parent) ("p  Child"))
           (three-levels ,(funcall child (funcall map "c" #'ignore "Child")
                                   (funcall child (funcall map "m" #'next-line "Middle") parent))
                         ("c  Child" "m  Middle" "p  Parent"))
           (moved-in-the-parent ,(funcall child (funcall map "x" #'backward-char "Child") moved)
                                ("x  Child" "y  Moved"))
           (moved-in-the-child ,(funcall child plain (funcall map "x" #'forward-char "Inherited"))
                               ("y  Inherited"))
           (nested-components
            ,(make-composed-keymap
              (list (funcall child (funcall map "a" #'forward-char "Winner") parent)
                    (make-composed-keymap
                     (list (funcall map "a" #'backward-char "Loser")
                           (funcall child (funcall map "c" #'end-of-line "Third") parent))))
              parent)
            ("a  Winner" "p  Parent" "c  Third"))
           ;; A filter hides the child's binding and still masks the parent's.
           (masked ,(make-composed-keymap
                     (list (funcall map "z" #'ignore "Last")
                           (funcall child masked (funcall map "f" #'forward-char "Parent f"))))
                   ("z  Last"))
           ;; Its first path filtered out, a shared parent is reached by another.
           (second-path ,(make-composed-keymap
                          (list (funcall child filtered parent)
                                (funcall child (make-sparse-keymap) parent)))
                        ("p  Parent"))
           ;; Its own binding filtered out, a row does not describe another's.
           (filtered-component ,(make-composed-keymap
                                 (list masked-first (funcall map "f" #'forward-char "Second")))
                               ("f  Second"))
           ;; A row hidden by `:if' keeps its key from the next component.
           (hidden-winner ,(make-composed-keymap
                            (list (funcall map "f" #'forward-char "Hidden" :if #'ignore)
                                  (funcall map "f" #'forward-char "Loser")
                                  (funcall map "z" #'ignore "Last")))
                          ("z  Last"))))
      (ert-info ((format "%s" name))
        (let ((before (copy-tree map)))
          (should (equal (keymap-popup-descriptions-test--rows map) shown))
          (should (equal map before)))))))

(ert-deftest keymap-popup-descriptions-test-native-key-aliases ()
  "Two spellings of one key are one row, the first; its restriction holds
for both, in the popup only.  Keys that only look alike stay two."
  (dolist (meta-prefix-char '(27 24))
    (let* ((prefix (single-key-description meta-prefix-char))
           (pairs `(("TAB" "C-i") ("RET" "C-m") ("M-f" ,(concat prefix " f"))
                    ("C-c M-f M-b" ,(format "C-c %s f %s b" prefix prefix))
                    (,(concat (single-key-description (logior meta-prefix-char #x8000000)) " f")
                     ,(format "%s %s f" prefix prefix)))))
      (dolist (pair (append pairs (mapcar #'reverse pairs)))
        (dolist (inherited '(nil t))
          (ert-info ((format "%S inherited=%s" pair inherited))
            (let* ((a (keymap-popup-descriptions-test--map
                       (car pair) #'forward-char "Winner" :inapt-if #'always))
                   (b (keymap-popup-descriptions-test--map
                       (cadr pair) #'forward-char "Loser" :stay-open t))
                   (map (if inherited (progn (set-keymap-parent a b) a)
                          (make-composed-keymap (list a b)))))
              (keymap-popup-descriptions-test--with-popup map
                (should (equal (keymap-popup-descriptions-test--shown)
                               (list (concat (car pair) "  Winner"))))
                (dolist (key pair)
                  (goto-char 1)
                  (call-interactively (key-binding (key-parse key)))
                  (should (= (point) 1))))
              (with-temp-buffer
                (insert "ab")
                (goto-char 1)
                (call-interactively (keymap-lookup map (cadr pair)))
                (should (= (point) 2)))))))))
  (pcase-dolist (`(,meta-prefix-char ,first ,second)
                 '((27 "TAB" "<tab>") (27 "RET" "<return>") (27 "M-<left>" "ESC <left>")
                   (24 "M-f" "ESC f")))
    (should (equal (length (keymap-popup-descriptions-test--rows
                            (make-composed-keymap
                             (list (keymap-popup-descriptions-test--map first #'forward-char "1")
                                   (keymap-popup-descriptions-test--map
                                    second #'forward-char "2")))))
                   2))))

;;; A key obeys the row native lookup selects now

(ert-deftest keymap-popup-descriptions-test-live-component-filter ()
  "While the popup is open a filter moves a restricted row between x and
its alias y, and x to another component's command.  The rows follow the
toggle, and keys and kept handlers follow the filter even before."
  (dolist (initial '(nil t))
    (let* ((enabled initial)
           (first (keymap-popup-descriptions-test--map
                   "x" #'forward-char "Restricted" :inapt-if #'always))
           (toggle (lambda () (interactive) (setq enabled (not enabled))))
           (map (make-composed-keymap
                 (list first (keymap-popup-descriptions-test--map "x" #'backward-char "Free")
                       (keymap-popup-descriptions-test--map "t" toggle "Toggle" :stay-open t))))
           (keymap-popup-persistent t))
      (keymap-set first "y" #'forward-char)
      (keymap-popup-descriptions-test--filter first "x" #'forward-char (lambda () enabled))
      (keymap-popup-descriptions-test--with-popup map
        (let* ((wrapper (keymap-popup--active-get (keymap-popup--popup-buffer) :wrapper-map))
               (kept (mapcar (lambda (key) (nth 2 (keymap-popup--raw-local-binding wrapper key)))
                             '("x" "y")))
               (call (lambda (command) (goto-char 3) (call-interactively command) (- (point) 3)))
               ;; What x and y do: refused is 0.
               (expected (lambda () (if enabled '(0 1) '(-1 0)))))
          (dotimes (round 3)
            (ert-info ((format "initial=%s round %d" initial round))
              (should (equal (keymap-popup-descriptions-test--shown)
                             (if enabled '("x  Restricted" "t  Toggle")
                               '("y  Restricted" "x  Free" "t  Toggle"))))
              (should (equal (mapcar #'keymap-popup-descriptions-test--moved '("x" "y"))
                             (funcall expected)))
              ;; Turn the filter with no command, so nothing redraws.
              (setq enabled (not enabled))
              (should (equal (mapcar call kept) (funcall expected)))
              (should (equal (mapcar (lambda (key) (funcall call (key-binding key))) '("x" "y"))
                             (funcall expected)))
              (setq enabled (not enabled))
              (execute-kbd-macro (kbd "t"))))))
      ;; The map itself never takes on the popup's restriction.
      (setq enabled t)
      (with-temp-buffer
        (insert "ab")
        (goto-char 1)
        (call-interactively (keymap-lookup map "x"))
        (should (= (point) 2))))))

(ert-deftest keymap-popup-descriptions-test-live-predicates-hide-popup-keys ()
  "An `:if' that turns false takes a submenu's or a switch's key away."
  (dolist (where '(entry group))
    (let* ((on t) (test (lambda () on)) (map (make-sparse-keymap))
           (entry (list "Sub" :keymap (keymap-popup-descriptions-test--map "a" #'ignore "A"))))
      (keymap-popup-attach
       map (if (eq where 'group) (list :group (list "Group" :if test) "s" entry)
             (list "s" (append entry (list :if test)))))
      (keymap-popup-descriptions-test--with-popup map
        (let ((wrapper (keymap-popup--active-get (keymap-popup--popup-buffer) :wrapper-map)))
          (should (commandp (keymap-lookup wrapper "s")))
          (setq on nil)
          (should-not (keymap-lookup wrapper "s")))))))

(ert-deftest keymap-popup-descriptions-test-submenu-follows-native-winner ()
  "A submenu key opens the menu of the component that wins now, and going
back redraws the parent for a filter that changed meanwhile."
  (let* ((enabled nil)
         (first-target (keymap-popup-descriptions-test--map "a" #'ignore "First target"))
         (second-target (keymap-popup-descriptions-test--map "b" #'ignore "Second target"))
         (a (make-sparse-keymap)) (b (make-sparse-keymap)))
    (keymap-popup-descriptions-test--filter a "f" first-target (lambda () enabled))
    (keymap-set b "f" second-target)
    (keymap-popup-attach a (list "f" (list "First" :keymap first-target)))
    (keymap-popup-attach b (list "f" (list "Second" :keymap second-target)))
    (keymap-popup-descriptions-test--with-popup (make-composed-keymap (list a b))
      (dotimes (_ 3)
        (should (equal (keymap-popup-descriptions-test--shown)
                       (list (if enabled "f  First ›" "f  Second ›"))))
        (execute-kbd-macro "f")
        (should (eq (keymap-popup--active-get (keymap-popup--popup-buffer) :keymap)
                    (if enabled first-target second-target)))
        (setq enabled (not enabled))
        (execute-kbd-macro "q")))))

(ert-deftest keymap-popup-descriptions-test-submenu-over-any-binding ()
  "An attached submenu opens from the popup on an unbound or bound key,
and the map keeps its binding."
  (dolist (binding '(nil ignore))
    (let ((map (make-sparse-keymap))
          (target (keymap-popup-descriptions-test--map "a" #'ignore "Target")))
      (when binding (keymap-set map "s" binding))
      (keymap-popup-attach map (list "s" (list "Submenu" :keymap target)))
      (keymap-popup-descriptions-test--with-popup map
        (execute-kbd-macro "s")
        (should (equal (keymap-popup-descriptions-test--shown) '("a  Target"))))
      (should (eq (keymap-lookup map "s") binding)))))

;;; Layout

(defun keymap-popup-descriptions-test--render (width &rest bindings)
  "Return the lines of BINDINGS laid out in WIDTH columns, nil for no limit."
  (split-string (substring-no-properties
                 (keymap-popup--render (keymap-popup--parse-bindings bindings 'runtime) nil width))
                "\n"))

(ert-deftest keymap-popup-descriptions-test-columns ()
  "Groups stand side by side, each column at one place whatever the width
of its letters and keys, and flow under each other where the room ends.  A label
past the room is cut."
  (let ((truncate-string-ellipsis "…")
        (rows (list :group "界" "a" '("界界界" ignore) "<left>" '("Left" ignore)
                    :group "Next" "b" '("OK" ignore)
                    :row :group "Long" "é" '("Wide\u0301" ignore) :group "D" "d" '("D" ignore)
                    "界" '("W" ignore))))
    (pcase-dolist (`(,width . ,lines)
                   '((nil "界            Next" "  a  界界界     b  OK" "  ←  Left" ""
                          "Long          D" "  é  Wide\u0301        d  D"
                          "                界  W" "")
                     (21 "界            Next" "  a  界界界     b  OK" "  ←  Left" ""
                         "Long          D" "  é  Wide\u0301        d  D"
                         "                界  W" "")
                     (20 "界" "  a  界界界" "  ←  Left" "" "Next" "  b  OK" ""
                         "Long" "  é  Wide\u0301" "" "D" "   d  D" "  界  W" "")
                     (8 "界" "  a  界…" "  ←  Le…" "" "Next" "  b  OK" ""
                        "Long" "  é  Wi…" "" "D" "   d  D" "  界  W" "")))
      (ert-info ((format "width %s" width))
        (should (equal (apply #'keymap-popup-descriptions-test--render width rows) lines))))))

(ert-deftest keymap-popup-descriptions-test-labels ()
  "A label's text: functions called, other values printed, white space
collapsed, an overlong one cut at a word with the session's own dots, and
nothing for nil.  Its text properties stay."
  (let ((truncate-string-ellipsis "...")
        (long "Go on under another instance, a label far past the forty columns a description has"))
    (pcase-dolist (`(,label ,shown)
                   `(("Plain" "Plain") (,(lambda () 42) "42") (,(lambda () 'ready) "ready")
                     (,(lambda () nil) nil) ("two\n  lines" "two lines")
                     (,long "Go on under another instance, a label far...")))
      (should (equal (keymap-popup-descriptions-test--render nil "a" (list label #'ignore))
                     (if shown (list (concat "  a  " shown) "") '("" ""))))))
  (let* ((text (keymap-popup--render
                (keymap-popup--parse-bindings
                 (list "a" (list (propertize "Label" 'face 'success 'help-echo "Help") #'ignore))
                 'runtime)))
         (at (string-search "Label" text)))
    (should (eq (get-text-property at 'face text) 'success))
    (should (equal (get-text-property at 'help-echo text) "Help"))))

(ert-deftest keymap-popup-descriptions-test-faces ()
  "The faces that say what a row is, plain and under a typed prefix, and
the parts of a row that take the mouse."
  (let ((rows (keymap-popup--parse-bindings
               (list "a" '("Apt" ignore :inapt-if ignore) "i" '("Inapt" ignore :inapt-if always)
                     "s" (list "Sub" :keymap (make-sparse-keymap))
                     "p" '("Prefixed" ignore :c-u "force")
                     :group '("Off" :inapt-if always) "g" '("Grouped" ignore))
               'runtime)))
    (pcase-dolist (`(,label ,plain ,prefixed ,mouse)
                   '(("Apt" nil shadow t) ("Inapt" keymap-popup-inapt keymap-popup-inapt nil)
                     ("Sub" keymap-popup-submenu shadow t) ("Prefixed" nil nil t)
                     ("(force)" shadow warning t)
                     ("Off" keymap-popup-inapt keymap-popup-inapt nil)
                     ("Grouped" keymap-popup-inapt keymap-popup-inapt nil)))
      (ert-info (label)
        (pcase-dolist (`(,prefix ,face) `((nil ,plain) (t ,prefixed)))
          (let* ((text (keymap-popup--render rows prefix))
                 (at (string-match (regexp-quote label) text)))
            (should (eq (get-text-property at 'face text) face))
            (should (eq (and (get-text-property at 'keymap-popup--entry text) t) mouse))
            (should (eq (and (get-text-property at 'mouse-face text) t) mouse))))))
    (let ((text (keymap-popup--render rows)))
      (should-not (get-text-property (1- (string-match "a  Apt" text))
                                     'keymap-popup--entry text)))))

(ert-deftest keymap-popup-descriptions-test-window-and-pages ()
  "Opening lays the rows out in the window's width without running a label
twice; a menu taller than its room shows every row on some page, and the
paging keys turn them."
  (let ((map (make-sparse-keymap)) (calls 0) (keys '("a" "b" "c" "d" "e" "f")))
    (dolist (key keys) (keymap-set map key #'ignore))
    (keymap-popup-attach
     map (mapcan (lambda (key)
                   (list :group (concat "Group " key)
                         key (list (lambda () (cl-incf calls) (concat "Row " key)) #'ignore)))
                 keys))
    (keymap-popup-descriptions-test--with-popup map
      (keymap-popup-dismiss)
      (setq calls 0)
      (let* ((popup (selected-window)) (room nil)
             (_ (split-window popup 25 'right))
             (keymap-popup-backend
              (lambda () (list :show (lambda (buf) (set-window-buffer popup buf))
                               :fit #'ignore :hide #'ignore)))
             (seen (lambda ()
                     (with-current-buffer (keymap-popup--popup-buffer)
                       (let ((text (buffer-string)) (from 0) (found nil))
                         (dolist (line (split-string text "\n"))
                           (should (<= (string-width line)
                                       (max 1 (1- (window-body-width popup))))))
                         (while (string-match "Row \\([a-f]\\)" text from)
                           (push (match-string 1 text) found)
                           (setq from (match-end 0)))
                         (sort found #'string<))))))
        (keymap-popup map)
        (should (= calls 6))
        (should (equal (funcall seen) '("a" "b" "c" "d" "e" "f")))
        (keymap-popup-dismiss)
        (cl-letf (((symbol-function 'keymap-popup--room) (lambda (&rest _) (or room '(20 . 8)))))
          (keymap-popup map)
          (let ((first (funcall seen)) (rest nil))
            (should (< 0 (length first) 6))
            (dotimes (_ 5)
              (execute-kbd-macro (kbd "C-v"))
              (setq rest (seq-union rest (funcall seen))))
            (should (equal (sort (seq-union first rest) #'string<) '("a" "b" "c" "d" "e" "f")))
            (should-not (seq-intersection first (funcall seen)))
            (dotimes (_ 5) (execute-kbd-macro (kbd "M-v")))
            (should (equal (funcall seen) first))))))))

(ert-deftest keymap-popup-descriptions-test-exit-hint ()
  "The way out is said once, as plain text: in the footer, or at the right
end of the title's row where both fit; Back in a submenu."
  (pcase-dolist (`(,title ,width ,nested . ,lines)
                 '((nil nil nil "  a  Act" "" "  q  Dismiss")
                   (nil nil t "  a  Act" "" "  q  Back")
                   (nil 8 nil "  a  Act" "" "q")
                   ("Menu" 40 nil "Menu   q  Dismiss" "" "  a  Act")
                   ("Menu" 14 nil "Menu" "" "  a  Act" "" "  q  Dismiss")))
    (ert-info ((format "%s %s %s" title width nested))
      (let ((map (keymap-popup-descriptions-test--map "a" #'ignore "Act")))
        (keymap-popup-attach map '("a" ("Act" ignore)) :description title)
        (keymap-popup-descriptions-test--with-popup map
          (keymap-popup-dismiss)
          (let ((keymap-popup-backend
                 (lambda () (list :show #'ignore :fit #'ignore :hide #'ignore :title t))))
            (cl-letf (((symbol-function 'keymap-popup--room) (lambda (&rest _) (cons width nil))))
              (keymap-popup map)
              (let ((buf (keymap-popup--popup-buffer)))
                (when nested (keymap-popup--push-submenu buf (copy-keymap map)))
                (with-current-buffer buf
                  (should (equal (split-string (string-trim-right (buffer-substring-no-properties
                                                                   (point-min) (point-max)))
                                               "\n")
                                 lines))
                  (goto-char (point-min))
                  (search-forward "q" nil t)
                  (dolist (property '(keymap-popup--entry mouse-face help-echo keymap))
                    (should-not (get-text-property (1- (point)) property)))
                  (when (and title (= width 40))
                    (should (equal (get-text-property 7 'display)
                                   '(space :align-to (- right 11))))))))))))))

(provide 'keymap-popup-descriptions-tests)
;;; keymap-popup-descriptions-tests.el ends here
