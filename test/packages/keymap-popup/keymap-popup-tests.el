;;; keymap-popup-tests.el --- Describing keymaps -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; Declaring, checking, reloading and changing described keymaps, and
;; where their metadata is kept.  What a popup then shows and does is in
;; the suites beside this one.

;;; Code:

(require 'ert)
(require 'dired)
(require 'keymap-popup)

(defconst keymap-popup-test--directory
  (file-name-directory (or load-file-name buffer-file-name))
  "Directory of the suite and its fixtures.")

(defvar keymap-popup-test--map)
(defvar keymap-popup-test--child)
(defvar-local keymap-popup-test--switch nil)

(defmacro keymap-popup-test--with-popup (&rest body)
  "Run BODY in a scratch buffer with isolated, windowless popup state."
  (declare (indent 0) (debug t))
  `(let ((overriding-terminal-local-map nil)
         (pre-command-hook nil) (post-command-hook nil)
         (minibuffer-setup-hook nil) (minibuffer-exit-hook nil)
         (keymap-popup-backend
          (lambda () (list :show #'ignore :fit #'ignore :hide #'ignore))))
     (save-window-excursion
       (with-temp-buffer
         (switch-to-buffer (current-buffer))
         (unwind-protect (progn ,@body)
           (keymap-popup-dismiss))))))

(defun keymap-popup-test--text ()
  "Return the open popup's text."
  (with-current-buffer (keymap-popup--popup-buffer)
    (buffer-substring-no-properties (point-min) (point-max))))

(defun keymap-popup-test--rows (map)
  "Return the rows a popup for MAP shows, each \"KEY  LABEL\"."
  (keymap-popup-dismiss)
  (keymap-popup map)
  (prog1 (mapcar #'string-trim (butlast (split-string (keymap-popup-test--text) "\n" t)))
    (keymap-popup-dismiss)))

(defun keymap-popup-test--eval (form)
  "Evaluate FORM, a declaration, with its map unbound."
  (makunbound 'keymap-popup-test--map)
  (eval form t))

(defun keymap-popup-test--options (map)
  "Return effective popup options of MAP."
  (mapcar (lambda (property) (keymap-popup--meta map property))
          '(description exit-key persistent)))

;;; Declaring

(ert-deftest keymap-popup-test-define-journey ()
  "One definition with every kind of entry: its keys, its documentation,
its popup and what its keys do there.  The submenu is defined after it."
  (makunbound 'keymap-popup-test--child)
  (keymap-popup-test--eval
   '(keymap-popup-define keymap-popup-test--map
      "My commands."
      :popup-key "?" :exit-key "x" :parent special-mode-map
      :description (lambda () "Menu")
      :group "Edit"
      "a" ("Insert" (lambda () (interactive) (insert "A")) :stay-open)
      "b" ("Hidden" next-line :if (lambda () nil))
      :group (lambda () "State")
      "v" ("Verbose" :switch keymap-popup-test--switch)
      :row
      :group "More"
      "s" ("Sub" :keymap keymap-popup-test--child)
      "c" ("Commit" ignore :c-u "amend")
      :group ("Gone" :if (lambda () nil))
      "d" ("Never" previous-line)))
  (eval '(keymap-popup-define keymap-popup-test--child "f" ("Forward" forward-char)) t)
  (let ((map keymap-popup-test--map))
    (should (equal (documentation-property 'keymap-popup-test--map 'variable-documentation)
                   "My commands."))
    (should (eq (keymap-parent map) special-mode-map))
    (should (equal (mapcar (lambda (key) (keymap-lookup map key)) '("?" "h" "b" "c" "d"))
                   '(keymap-popup-test--map-popup describe-mode nil ignore nil)))
    (keymap-popup-test--with-popup
      (call-interactively (keymap-lookup map "?"))
      (should (equal (keymap-popup-test--text) "\
Edit                  State
  a  Insert             v  Verbose [off]

More
  s  Sub ›
  c  Commit (amend)

  x  Dismiss
"))
      (execute-kbd-macro "aav")
      (should (equal (buffer-string) "AA"))
      (should keymap-popup-test--switch)
      (should-not (default-value 'keymap-popup-test--switch))
      (should (string-search "v  Verbose [on]" (keymap-popup-test--text)))
      (goto-char 1)
      (execute-kbd-macro "sf")
      (should (= (point) 2))
      (should-not (keymap-popup--popup-buffer))
      (use-local-map map)
      (execute-kbd-macro "vs")
      (should-not keymap-popup-test--switch)
      (should (eq (keymap-popup--active-get (keymap-popup--popup-buffer) :keymap)
                  keymap-popup-test--child)))))

(ert-deftest keymap-popup-test-malformed-declarations ()
  "Every malformed part is refused by name, and changes nothing.  Rows:
how it is given, the binding or body, what the error says."
  (dolist (row '((define ("foobar" ("Bad key" ignore)) "invalid key \"foobar\"")
                 (define (ignore "Text") "definitions require a key string")
                 (define ("x" (42 ignore)) "description must be a string or function, got 42")
                 (define ("x" ("Alone")) "expected (DESCRIPTION COMMAND-OR-TYPE ...)")
                 (define ("x" ("Bad command" 42)) "invalid command 42")
                 (define ("x" ("No variable" :switch)) "switch needs a variable symbol")
                 (define ("x" ("No map" :keymap)) "submenu needs a keymap symbol")
                 (define ("x" ("Form" :keymap (make-sparse-keymap)))
                         "submenu needs a keymap symbol")
                 (define ("x" ("Typo" ignore :stay-opn t)) "unknown property :stay-opn")
                 (define ("x" ("Twice" ignore :if a :if b)) "duplicate property :if")
                 (define ("x" ("No value" ignore :if)) "property :if needs a value")
                 (define ("x" ("Not one" ignore :if t)) ":if needs a function")
                 (define (:group ("Bad" :stay-open t) "x" ("X" ignore))
                         "unknown property :stay-open")
                 (define (:grop "Bad" "x" ("X" ignore)) "unknown option :grop")
                 (define ("x" ("X" ignore) :grop "Bad") "unknown directive :grop")
                 (define (:popup-key "not-a-key" "x" ("X" ignore))
                         "\"not-a-key\" is not a valid key")
                 (define (:exit-key "x" :exit-key "y" "z" ("Z" ignore))
                         "duplicate option :exit-key")
                 (annotate (:parent parent ignore "Text") "unknown option :parent")
                 (attach ("x" ("Bad command" 42)) "invalid command 42")
                 (attach ("x" ("Switch" :switch variable)) ":switch requires `keymap-popup-define'")
                 (attach ("x" ("Not a map" :keymap 4)) "submenu needs a keymap or function")
                 (attach ("x" ("Not text" ignore :c-u 4)) ":c-u needs a string")
                 (attach ("x" ("Stay" ignore :stay-open 4)) ":stay-open needs a boolean")
                 (attach ("x" ("X" ignore)) "unknown option :unknown" :unknown t)
                 (attach ("x" ("X" ignore)) ":persistent needs a boolean" :persistent yes)
                 (attach ("x" ("X" ignore)) ":exit-key needs a key string" :exit-key x)))
    (pcase-let ((`(,how ,body ,message . ,options) row))
      (ert-info ((format "%S" row))
        (let* ((map (make-sparse-keymap))
               (failure (should-error
                         (pcase how
                           ('define (macroexpand-1 `(keymap-popup-define some-map ,@body)))
                           ('annotate (macroexpand-1 `(keymap-popup-annotate some-map ,@body)))
                           ('attach (apply #'keymap-popup-attach map body options))))))
          (should (string-suffix-p (concat ": " message) (error-message-string failure)))
          (should (equal map (make-sparse-keymap))))))))

(ert-deftest keymap-popup-test-attach-takes-functions-defined-later ()
  "A runtime description, predicate or command may be a symbol whose
function comes after the menu."
  (let ((names (mapcar #'make-symbol '("title" "group" "if" "label" "inapt" "command")))
        (map (make-sparse-keymap)))
    (pcase-let ((`(,title ,group ,if ,label ,inapt ,command) names))
      (keymap-set map "x" #'ignore)
      (keymap-popup-attach map (list :group (list group :if if)
                                     "x" (list label #'ignore :inapt-if inapt))
                           :description title)
      (keymap-popup-add-entry map "y" "Later" command)
      (dolist (name (list title group label))
        (fset name (lambda () (symbol-name name))))
      (fset if #'always)
      (fset inapt #'ignore)
      (fset command (lambda () (interactive) (insert "ran")))
      (keymap-popup-test--with-popup
        (should (equal (keymap-popup-test--rows map) '("group" "x  label" "y  Later")))
        (call-interactively (keymap-lookup map "y"))
        (should (equal (buffer-string) "ran"))))))

(ert-deftest keymap-popup-test-options ()
  "Each way to describe a map stores the options given, keeps an explicit
nil `:persistent' against the default, and clears those left out."
  (let ((map (make-sparse-keymap)) (keymap-popup-persistent t))
    (keymap-set map "a" #'ignore)
    (setq keymap-popup-test--child map)
    (dolist (describe
             (list (lambda (&rest options)
                     (should (eq (apply #'keymap-popup-attach map '("a" ("A" ignore)) options)
                                 map)))
                   (lambda (&rest options)
                     (eval `(keymap-popup-annotate keymap-popup-test--child ,@options ignore "A")
                           t))))
      (funcall describe :exit-key "x" :description "Doc" :persistent t)
      (should (equal (keymap-popup-test--options map) '("Doc" "x" yes)))
      (funcall describe :persistent nil)
      (should (equal (keymap-popup-test--options map) '(nil nil no)))
      (should-not (plist-get (keymap-popup--make-session map) :persistent))
      (funcall describe)
      (should (equal (keymap-popup-test--options map) '(nil nil nil)))
      (should (plist-get (keymap-popup--make-session map) :persistent)))))

(ert-deftest keymap-popup-test-launcher-never-replaces-a-binding ()
  "The popup's own key is refused where the map binds it, even through a
filter that hides it now; the default key is read when the map is made,
and one the parent binds is only shadowed."
  (let ((keymap-popup-default-popup-key "h"))
    (pcase-dolist (`(,name ,body)
                   '((default ("h" ("Help" forward-char)))
                     (given (:popup-key "?" "?" ("Help" forward-char)))
                     (filtered ("h" ("Help" forward-char :if (lambda () nil))))))
      (ert-info ((format "%s" name))
        (should (string-suffix-p
                 "is already bound"
                 (error-message-string
                  (should-error (keymap-popup-test--eval
                                 `(keymap-popup-define keymap-popup-test--map ,@body))))))))
    (dolist (meta-prefix-char '(27 24))
      (dolist (on '(t nil))
        (let ((map (make-sparse-keymap)))
          (keymap-set map "M-h" `(menu-item "" forward-char
                                            :filter ,(lambda (command) (and on command))))
          (setq keymap-popup-test--map map)
          (let ((before (copy-keymap map)))
            (should-error (eval '(keymap-popup-annotate keymap-popup-test--map
                                   :popup-key "M-h" forward-char "Forward")
                                t))
            (should (equal map before))))))
    (let ((expansion (macroexpand-1 '(keymap-popup-define keymap-popup-test--map
                                       :parent special-mode-map "x" ("X" ignore)))))
      (dolist (keymap-popup-default-popup-key '("h" "!"))
        (keymap-popup-test--eval expansion)
        (should (eq (keymap-lookup keymap-popup-test--map keymap-popup-default-popup-key)
                    'keymap-popup-test--map-popup)))
      (should (eq (keymap-lookup keymap-popup-test--map "h") #'describe-mode)))))

(ert-deftest keymap-popup-test-if-and-inapt-if ()
  "A key is bound only while its group's and its own `:if' allow it, in
compiled and interpreted definitions; `:inapt-if' never unbinds it."
  (let ((form '(lambda (group-p entry-p)
                 (keymap-popup-define keymap-popup-test--map
                   :group ("Group" :if group-p :inapt-if (lambda () t))
                   "a" ("Action" forward-char :if entry-p)
                   "b" ("Other" ignore :inapt-if (lambda () t))))))
    (dolist (factory (list (eval form t) (byte-compile form)))
      (pcase-dolist (`(,group ,entry) '((t t) (nil t) (t nil) (nil nil)))
        (ert-info ((format "group=%s entry=%s" group entry))
          (makunbound 'keymap-popup-test--map)
          (funcall factory (lambda () group) (lambda () entry))
          (let ((map keymap-popup-test--map))
            (should (equal (mapcar (lambda (key) (keymap-lookup map key)) '("a" "b"))
                           (list (and group entry #'forward-char) (and group #'ignore))))
            (keymap-popup-test--with-popup
              (should (equal (keymap-popup-test--rows map)
                             (and group (append '("Group") (and entry '("a  Action"))
                                                '("b  Other")))))
              (keymap-popup map))
            (when (and group entry)
              (should (equal (where-is-internal #'forward-char map t) [97])))))))))

(ert-deftest keymap-popup-test-reload-keeps-commands ()
  "Evaluating a definition again keeps the map, its anonymous commands and
the user's bindings, and changes the labels.  A user's own function is
not described, even one equal to the original."
  (dolist (compile (list #'identity #'byte-compile))
    (let ((define (funcall compile
                           (eval '(lambda (value label state)
                                    (keymap-popup-define keymap-popup-test--map
                                      "a" (label (lambda () (interactive) (insert value)))
                                      "f" ("Filtered"
                                           (progn (cl-incf (car state))
                                                  (lambda () (interactive) (insert value)))
                                           :if (lambda () (cadr state)))))
                                 t)))
          (state (list 0 nil)))
      (makunbound 'keymap-popup-test--map)
      (funcall define "first" "Original" state)
      (let* ((map keymap-popup-test--map) (original (keymap-lookup map "a")))
        (keymap-set map "u" #'ignore)
        (funcall define "second" "Reloaded" state)
        (should (eq keymap-popup-test--map map))
        (should (eq (keymap-lookup map "a") original))
        (should (eq (keymap-lookup map "u") #'ignore))
        ;; The hidden command was made once.
        (should (= (car state) 1))
        (should-not (keymap-lookup map "f"))
        (keymap-popup-test--with-popup
          (should (equal (keymap-popup-test--rows map) '("a  Reloaded")))
          (setcar (cdr state) t)
          (should (equal (keymap-popup-test--rows map) '("a  Reloaded" "f  Filtered")))
          (call-interactively (keymap-lookup map "a"))
          (should (equal (buffer-string) "first"))
          (let ((replacement (eval '(lambda () (interactive) (insert value))
                                   '((value . "first")))))
            (keymap-set map "a" replacement)
            (funcall define "third" "Reloaded" state)
            (should (eq (keymap-lookup map "a") replacement))
            (should (equal (keymap-popup-test--rows map) '("f  Filtered")))
            (keymap-set map "z" original)
            (funcall define "fourth" "Reloaded" state)
            (should (equal (keymap-popup-test--rows map)
                           '("z  Reloaded" "f  Filtered")))))))))

(defun keymap-popup-test--aliases ()
  "Return pairs of spellings of one key, for `meta-prefix-char'."
  (let ((prefix (single-key-description meta-prefix-char)))
    `(("TAB" "C-i") ("RET" "C-m") ("M-f" ,(concat prefix " f"))
      (,(concat prefix " f") "M-f")
      ("C-c M-f M-b" ,(format "C-c %s f %s b" prefix prefix)))))

(ert-deftest keymap-popup-test-changes-know-a-key-by-any-spelling ()
  "Reloading, replacing and removing an entry find it under another
spelling of its key, and leave a key that only looks alike."
  (dolist (meta-prefix-char '(27 24))
    (pcase-dolist (`(,first ,second) (keymap-popup-test--aliases))
      (ert-info ((format "%s %s" first second))
        (keymap-popup-test--with-popup
          (let ((form (lambda (key label)
                        `(keymap-popup-define keymap-popup-test--map
                           ,key (,label (lambda () (interactive) (insert ,label)))))))
            (keymap-popup-test--eval (funcall form first "Original"))
            (let ((original (keymap-lookup keymap-popup-test--map first)))
              (eval (funcall form second "Reloaded") t)
              (should (eq (keymap-lookup keymap-popup-test--map first) original))))
          (let ((map keymap-popup-test--map))
            (should (equal (keymap-popup-test--rows map) (list (concat second "  Reloaded"))))
            (keymap-popup-add-entry map first "New" #'ignore)
            (should (equal (keymap-popup-test--rows map) (list (concat first "  New"))))
            (should (eq (keymap-lookup map second) #'ignore))
            (keymap-popup-add-entry map "z" "Kept" #'ignore)
            (keymap-popup-remove-entry map second)
            (should-not (keymap-lookup map first))
            (should (equal (keymap-popup-test--rows map) '("z  Kept"))))))))
  (pcase-dolist (`(,meta-prefix-char ,first ,second)
                 '((27 "TAB" "<tab>") (27 "M-<left>" "ESC <left>") (24 "M-f" "ESC f")))
    (let ((map (make-sparse-keymap)))
      (keymap-set map first #'ignore)
      (keymap-popup-attach map (list first '("First" ignore)))
      (keymap-popup-add-entry map second "Second" #'ignore)
      (keymap-popup-remove-entry map first)
      (should-not (keymap-lookup map first))
      (should (eq (keymap-lookup map second) #'ignore)))))

;;; Changing a menu

(ert-deftest keymap-popup-test-add-entry ()
  "An added entry goes into the named group, else the first, takes that
group's `:if' and no other, and replaces the entry of its key."
  (let* ((enabled t) (map (make-sparse-keymap))
         (test (lambda () enabled)))
    (dolist (key '("a" "b" "c")) (keymap-set map key #'ignore))
    (keymap-popup-attach
     map (list :group (list "One" :if test) "a" '("A" ignore)
               :group "Two" "b" '("B" ignore)
               :row :group "Two" "c" '("C" ignore)))
    (keymap-popup-test--with-popup
      (pcase-dolist (`(,group ,bound-off ,shown)
                     '(("One" nil ("One       Two" "a  A      b  B" "x  Added" "Two" "c  C"))
                       (nil nil ("One       Two" "a  A      b  B" "x  Added" "Two" "c  C"))
                       ("None" nil ("One       Two" "a  A      b  B" "x  Added" "Two" "c  C"))
                       ("Two" forward-char ("One    Two" "a  A   b  B" "x  Added" "Two" "c  C"))))
        (ert-info ((format "group %s" group))
          (keymap-popup-add-entry map "x" "Added" #'forward-char group)
          (should (equal (mapcar (lambda (line) (string-join (split-string line) " "))
                                 (keymap-popup-test--rows map))
                         (mapcar (lambda (line) (string-join (split-string line) " ")) shown)))
          (should (eq (keymap-lookup map "x") #'forward-char))
          (setq enabled nil)
          (should (eq (keymap-lookup map "x") bound-off))
          (setq enabled t)))
      (should-error (keymap-popup-add-entry map "y" "Bad" 42))
      (should-not (keymap-lookup map "y"))
      (let ((child (make-sparse-keymap)))
        (keymap-set child "f" #'forward-char)
        (keymap-popup-attach child '("f" ("Forward" forward-char)))
        (keymap-popup-add-entry map "x" "Navigate" child "Two")
        (should (eq (keymap-lookup map "x f") #'forward-char))
        (keymap-popup map)
        (execute-kbd-macro "x")
        (should (string-search "f  Forward" (keymap-popup-test--text)))))
    (let ((plain (make-sparse-keymap)))
      (should-error (keymap-popup-add-entry plain "x" "X" #'ignore) :type 'user-error)
      (should (equal plain (make-sparse-keymap))))))

(ert-deftest keymap-popup-test-remove-entry ()
  "Removing an entry unbinds its key and keeps its group; removing the
last leaves nothing to show; a map without a menu is left alone."
  (let ((map (make-sparse-keymap)) (enabled t))
    (dolist (key '("a" "b")) (keymap-set map key #'ignore))
    (keymap-popup-attach map (list :group (list "One" :if (lambda () enabled))
                                   "a" '("A" ignore) "b" '("B" ignore)))
    (keymap-popup-remove-entry map "a")
    (should-not (keymap-lookup map "a"))
    (keymap-popup-add-entry map "c" "C" #'forward-char "One")
    (keymap-popup-test--with-popup
      (should (equal (keymap-popup-test--rows map) '("One" "b  B" "c  C"))))
    (setq enabled nil)
    (should-not (keymap-lookup map "c"))
    (keymap-popup-remove-entry map "b")
    (keymap-popup-remove-entry map "c")
    (should-error (keymap-popup map) :type 'user-error)
    (keymap-set map "x" #'ignore)
    (should-error (keymap-popup-remove-entry map "x") :type 'user-error)
    (should (eq (keymap-lookup map "x") #'ignore))))

;;; Where the metadata is kept

(ert-deftest keymap-popup-test-metadata-is-no-key ()
  "Native help shows a described map's keys and nothing of its menu."
  (setq keymap-popup-test--map (make-sparse-keymap))
  (keymap-set keymap-popup-test--map "a" #'forward-char)
  (keymap-popup-attach keymap-popup-test--map '("a" ("Action" forward-char)) :description "Title")
  (let ((text (substitute-command-keys "\\{keymap-popup-test--map}")))
    (should (string-search "forward-char" text))
    (should-not (string-match-p "keymap-popup>\\|Keyboard Macro\\|:entries" text))))

(ert-deftest keymap-popup-test-copies-are-independent ()
  "Changing a copy of a map, or its original, changes no menu but its own."
  (let ((original (make-sparse-keymap)))
    (keymap-set original "a" #'ignore)
    (keymap-popup-attach original '("a" ("Action" ignore)) :exit-key "x")
    (let ((copy (copy-keymap original)))
      (keymap-popup-attach original '("a" ("Reattached" ignore)))
      (keymap-popup-add-entry copy "c" "Copied" #'ignore)
      (keymap-popup-test--with-popup
        (should (equal (keymap-popup-test--rows original) '("a  Reattached")))
        (should (equal (keymap-popup-test--rows copy) '("a  Action" "c  Copied"))))
      (should-not (keymap-lookup original "c"))
      (should (equal (mapcar #'keymap-popup-test--options (list original copy))
                     '((nil nil nil) (nil "x" nil)))))))

(ert-deftest keymap-popup-test-options-follow-inheritance ()
  "A map without an option takes its first component's or its parent's; a
change to the child reaches neither, and clears only its own."
  (let* ((parent (make-sparse-keymap)) (first (make-sparse-keymap)) (child (make-sparse-keymap))
         (composed (make-composed-keymap (list first) parent)))
    (keymap-set parent "a" #'ignore)
    (keymap-popup-attach parent '("a" ("A" ignore))
                         :description "Parent" :exit-key "C-g" :persistent t)
    (set-keymap-parent child parent)
    (let ((before (copy-keymap parent)))
      (keymap-popup-add-entry child "b" "Added" #'ignore)
      (keymap-popup-attach first '("b" ("First" ignore)))
      (dolist (map (list child composed))
        (should (equal (keymap-popup-test--options map) '("Parent" "C-g" yes))))
      (keymap-popup-attach composed '("b" ("First" ignore))
                           :description "Local" :exit-key "x" :persistent nil)
      (should (equal (keymap-popup-test--options composed) '("Local" "x" no)))
      (should (equal (keymap-popup-test--options first) '("Local" "x" no)))
      (keymap-popup-attach composed '("b" ("First" ignore)))
      (should (equal (keymap-popup-test--options composed) '("Parent" "C-g" yes)))
      (should (equal parent before)))))

(ert-deftest keymap-popup-test-metadata-goes-where-define-key-writes ()
  "In a composed map, menus are stored in the cell `define-key' itself
picks for the metadata event, through every change, and nowhere else."
  (pcase-dolist (`(,shape ,full ,symbolic ,copied ,change)
                 '((plain nil nil nil add) (plain t t nil remove) (before nil nil nil attach)
                   (between t nil t add) (after nil t nil remove) (symbols nil nil nil add)
                   (nested nil nil t remove) (nested t t nil attach) (local nil nil nil add)
                   (local t nil t attach)))
    (ert-info ((format "%S" (list shape full symbolic copied change)))
      (let* ((first (if full (make-keymap) (make-sparse-keymap)))
             (later (make-sparse-keymap)) (parent (make-sparse-keymap))
             (inner (make-sparse-keymap)) (name (make-symbol "embedded"))
             (raw (progn
                    (fset name inner)
                    (pcase shape
                      ('plain first)
                      ('before (make-composed-keymap (list name first later)))
                      ('between (make-composed-keymap (list first name later)))
                      ('after (make-composed-keymap (list first later name)))
                      ('symbols (make-composed-keymap (list name name)))
                      ('nested (make-composed-keymap
                                (list name (make-composed-keymap (list name first name later))
                                      later)))
                      ('local (list 'keymap (cons 'keymap-popup nil) name first)))))
             (map (if copied (copy-keymap raw) raw))
             (marker (list 'menu-item "" nil)))
        (keymap-set parent "p" #'ignore)
        (dolist (each (list raw map)) (set-keymap-parent each parent))
        (let ((untouched (list inner parent (and copied raw)))
              (before (list (copy-keymap inner) (copy-keymap parent)
                            (and copied (copy-keymap raw))))
              (root map))
          (when symbolic
            (setq root (make-symbol "root"))
            (fset root map))
          (define-key root [keymap-popup] marker)
          ;; The cons native `define-key' chose; it may copy the menu item.
          (let ((cell (cl-labels ((locate (value)
                                    (when (consp value)
                                      (if (equal (cdr value) marker) value
                                        (or (locate (car value)) (locate (cdr value)))))))
                        (locate map))))
            (should cell)
            (keymap-set root "q" #'forward-char)
            (keymap-set root "a" #'ignore)
            (let ((describe (lambda (label)
                              (keymap-popup-attach
                               root (list "q" (list label 'forward-char) "a" '("Other" ignore))
                               :description label :exit-key "C-g" :persistent nil))))
              (funcall describe "First")
              (pcase change
                ('add (keymap-popup-add-entry root "b" "Added" #'ignore))
                ('remove (keymap-popup-remove-entry root "a"))
                ('attach (funcall describe "Again"))))
            (let ((properties (nthcdr 3 (cdr cell)))
                  (label (if (eq change 'attach) "Again" "First")))
              (should (plist-get properties 'descriptions))
              (should (equal (mapcar (lambda (property) (plist-get properties property))
                                     '(description exit-key persistent))
                             (list label "C-g" 'no)))
              (cl-mapc (lambda (now then) (should (equal now then))) untouched before)
              (keymap-popup-test--with-popup
                (should (equal (keymap-popup-test--rows root)
                               (append (list (concat "q  " label))
                                       (unless (eq change 'remove) '("a  Other"))
                                       (when (eq change 'add) '("b  Added")))))))))))))

(ert-deftest keymap-popup-test-maps-of-an-older-release ()
  "A map described by the release that kept its menu in a pseudo-key
submap shows, copies, inherits, reloads and changes like any other."
  (let ((form '(keymap-popup-define keymap-popup-test--map
                 :popup-key "?" :exit-key "x" :persistent t :description "Old"
                 "a" ("Anonymous" (lambda () (interactive) (insert "a")))
                 "b" ("Other" (lambda () (interactive) (insert "b")))))
        (child (make-sparse-keymap)))
    (cl-letf (((symbol-function 'keymap-popup--set-meta)
               (lambda (map property value)
                 (define-key map (vector 'keymap-popup property) value))))
      (keymap-popup-test--eval form))
    (let* ((map keymap-popup-test--map) (command (keymap-lookup map "a"))
           (copy (copy-keymap map)))
      (set-keymap-parent child map)
      (keymap-popup-test--with-popup
        (dolist (each (list child copy map))
          (should (equal (keymap-popup-test--rows each) '("a  Anonymous" "b  Other")))
          (should (equal (keymap-popup-test--options each) '("Old" "x" yes)))))
      (keymap-set map "b" #'ignore)
      (eval form t)
      (should (eq keymap-popup-test--map map))
      (should (eq (keymap-lookup map "a") command))
      (should (eq (keymap-lookup map "b") #'ignore))
      (keymap-popup-add-entry copy "c" "Added" #'ignore)
      (keymap-popup-remove-entry copy "b")
      (keymap-popup-test--with-popup
        (should (equal (keymap-popup-test--rows map) '("a  Anonymous")))
        (should (equal (keymap-popup-test--rows copy) '("a  Anonymous" "c  Added"))))
      (keymap-popup-attach copy '("c" ("Alone" ignore)))
      (should (equal (keymap-popup-test--options copy) '(nil nil nil))))))

(ert-deftest keymap-popup-test-manual-dired-example ()
  "The manual's Dired example opens its menu and replaces no Dired key."
  (let ((dired-mode-map (copy-keymap dired-mode-map)))
    (with-temp-buffer
      (insert-file-contents
       (expand-file-name "fixtures/dired-example.eld" keymap-popup-test--directory))
      (search-forward "(keymap-popup-annotate dired-mode-map\n")
      (goto-char (match-beginning 0))
      (eval (read (current-buffer)) t))
    (should (eq (keymap-lookup dired-mode-map "?") #'dired-summary))
    (keymap-popup-test--with-popup
      (call-interactively (keymap-lookup dired-mode-map "C-c C-p"))
      (should (string-search "Open" (keymap-popup-test--text))))))

(provide 'keymap-popup-tests)
;;; keymap-popup-tests.el ends here
