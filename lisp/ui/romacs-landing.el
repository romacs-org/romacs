;;; romacs-landing.el --- The *Romacs* logo and workspace launcher  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; The startup page is shared by the panes showing *Romacs*.  Lay it out
;; for the narrowest pane.  The page owns selection and navigation, and
;; the user's landing hook owns the text after it.

;;; Code:

(require 'keymap-popup)
(require 'romacs-page)
(require 'romacs-key-hint)
(require 'romacs-editing-style)
(require 'romacs-input)
(require 'romacs-floater)
(require 'romacs-release)

(declare-function romacs-agent-show "romacs-agent-log" (session &optional action source))
(declare-function romacs-browser "romacs-browser-mode" (url))
(declare-function romacs-agent-start "romacs-agent-session" (cwd &optional prompt title provider options known))
(declare-function evil-local-mode "evil-core" (&optional arg))
(defvar evil-buffer-regexps)
(defvar romacs-evil-views-page-map)
(defvar romacs-pane-header)

(defvar romacs-landing-hook nil
  "Run once in *Romacs* with point after the page, for further content.")

(defvar-local romacs-landing--end nil "End of the page, before any user content.")
(defvar-local romacs-landing--release nil "Newer stable version, if known.")
(defvar-local romacs-landing--drawn nil "Last layout, editing style and key revision.")
(defvar-local romacs-landing--parent nil)
(defvar-local romacs-landing--pins nil)
(defvar-local romacs-landing--drafts nil)

(defface romacs-landing-headline '((t :family "Iosevka" :weight bold :height 1.55)) "The opening line.")
(defface romacs-landing-body '((t :family "Iosevka" :height 1.06)) "A line of introduction.")
(defface romacs-landing-label '((t :inherit romacs-ui-accent :weight bold :height 1.07)) "Section labels.")
(defface romacs-landing-key '((t :inherit romacs-ui-muted :height 1.0)) "Local shortcuts.")
(defface romacs-landing-name '((t :weight medium :height 1.0)) "An application.")
(defface romacs-landing-question '((t :inherit romacs-landing-body :height 1.0)) "An example request.")

(defconst romacs-landing--apps
  '(("a" romacs-agent-start "New agent" agent romacs-ui-hue-1)
    ("b" romacs-browser "Browser" web romacs-ui-hue-5)
    ("m" romacs-mail "Mail" mail romacs-ui-hue-3)
    ("l" library-ui "Library" library romacs-ui-hue-6)
    ("g" gnosis-dashboard "Study" gnosis romacs-ui-hue-1)
    ("s" romacs-term "Terminal" term romacs-ui-hue-4)
    ("o" project-switch-project "Open project" dired romacs-icons-blue)
    ("f" find-file "Open file" text romacs-ui-hue-5)))

(defconst romacs-landing--checkout
  (concat "Clone https://github.com/romacs-org/romacs.git into a fresh directory, "
          "or reuse a local clone without changing it. "))

(defconst romacs-landing--prompts
  (list
   (list 'galaxies 'python "Build me two spiral galaxies I can crash into each other." "Python + Elisp"
         (concat romacs-landing--checkout
                 "Read doc/external-surfaces.org. Build a Python extension that draws two spiral "
                 "galaxies in a Romacs buffer. Give them bright cores and long blue and amber tails. "
                 "Let me drag, pause and replay the collision. Wire the controls together in Elisp. "
                 "Test it, open it and show me the keys. Leave my init alone."))
   (list 'city 'javascript "Turn my Git history into a city I can fly over." "JavaScript + Elisp"
         (concat romacs-landing--checkout
                 "Use the Romacs repository as the first example. Make a local 3D city in JavaScript "
                 "with a district for each directory and a tower for each file. Height shows how often "
                 "a file changed. Light the windows as I scrub through commits. Let me fly down to a "
                 "building and see its path. Write an Elisp command called git-city that opens it in "
                 "the Romacs browser for any local repo. Test it and show me the city. Keep all data local."))
   (list 'trace 'rust "Clone Romacs and show me how a key turns into pixels." "Rust + Elisp"
         (concat romacs-landing--checkout
                 "Read ARCHITECTURE.md and trace one letter from my keyboard to the screen. "
                 "Make me a short, illustrated tour in an Org buffer with links to the actual "
                 "Elisp and Rust functions. Open it beside the code. Show me one place I can "
                 "change the behavior live and one change that would need a rebuild."))
   (list 'study 'study "Quiz me on the chapter I just read." "Library + Gnosis"
         (concat "Help me pick a book from my Library. Quiz me on the chapter I just read, "
                 "one question at a time. Draft Gnosis cards for what I miss."))))

(defun romacs-landing--key (command)
  "Return the current key for COMMAND."
  (when-let* ((key (romacs-key-hint-key command)))
    (propertize (romacs-key-hint-description key) 'face 'romacs-landing-key)))

(defun romacs-landing--glyph (role face)
  "The icon of ROLE in FACE, or nil while menus show none."
  (and (romacs-icons-show-p 'menu) (romacs-icon role face)))

(defun romacs-landing--icon (entry)
  "The icon of the shortcut ENTRY, or nil for none."
  (pcase-let ((`(,_ ,_ ,_ ,icon ,face) entry)) (romacs-landing--glyph icon face)))

(defun romacs-landing--name (entry)
  "The name of the shortcut ENTRY.  A command added may have a long one, which
is cut to leave its key whole."
  (let ((key (string-width (or (romacs-landing--key (cadr entry)) ""))))
    (propertize (truncate-string-to-width (nth 2 entry) (max 1 (min 30 (- romacs-page-chip-columns 1 key))) nil nil "…")
                'face 'romacs-landing-name)))

(defun romacs-landing--spare (entry width)
  "The pixels a shortcut for ENTRY with a text of WIDTH has before its key."
  (let ((icon (romacs-landing--icon entry)))
    (- width (string-pixel-width (concat icon (and icon " ") (romacs-landing--name entry) (romacs-landing--key (cadr entry)))
                                 (current-buffer)))))

(defun romacs-landing--share (n room)
  "The pixels the text of each of N shortcuts beside each other has in ROOM."
  (- (/ (- room (* (1- n) (romacs-ui-chip-gap))) n) (* 2 (romacs-ui-space 's))))

(defun romacs-landing--across (room entries)
  "How many of ENTRIES to put beside each other in ROOM pixels: as many as
leaves each of them clear of its key."
  (or (seq-find (lambda (n)
                  (let ((width (romacs-landing--share n room)))
                    (seq-every-p (lambda (entry) (>= (romacs-landing--spare entry width) (romacs-ui-space 'm))) entries)))
                '(4 2))
      1))

(defun romacs-landing--launcher (entry width last)
  "Draw ENTRY as a shortcut whose text is WIDTH pixels wide.
The LAST one of a row goes to the right edge, which windows of all but the same
width do not have at the same place."
  (let* ((key (or (romacs-landing--key (cadr entry)) ""))
         (space (if last `(:align-to (- right (,(+ (romacs-ui-space 's) (min (romacs-ui-chip-gap) (romacs-ui-space 'l)) (string-pixel-width key (current-buffer))))))
                  `(:width (,(max (romacs-ui-space 'm) (romacs-landing--spare entry width)))))))
    ;; The key is no note, which would take a space more before it.
    (romacs-page-item (cadr entry) (concat (romacs-landing--name entry) (propertize " " 'display (cons 'space space)) key)
                      :icon (romacs-landing--icon entry) :help (symbol-name (cadr entry)))))

(defun romacs-landing--grid (key entries room n)
  "The section KEY of ENTRIES, shortcuts N to a row of ROOM pixels."
  (let ((width (romacs-landing--share n room)))
    (romacs-page-section key nil 'chips
      (seq-map-indexed (lambda (entry i) (romacs-landing--launcher entry width (= (mod i n) (1- n)))) entries)
      :across n)))

(defconst romacs-landing--tools
  '(("v" romacs-landing-source "This screen" data romacs-ui-hue-5)
    ("d" romacs-landing-game "Doom in C" model romacs-ui-hue-1)
    ("e" romacs-landing-chat "Chat in Elixir" chat romacs-ui-hue-3)
    ("r" romacs-landing-core "Rust core" rust romacs-ui-hue-1)))

(defun romacs-landing-pin ()
  "Add a shortcut for the lifetime of this welcome buffer."
  (interactive)
  (let* ((command (read-command "Add a command to Home: "))
         (label (capitalize (subst-char-in-string ?- ?\s (symbol-name command)))))
    (when (seq-find (lambda (entry) (eq (cadr entry) command)) (append romacs-landing--apps romacs-landing--tools romacs-landing--pins))
      (user-error "That command is already on this page"))
    (push (list nil command label 'live 'romacs-ui-hue-3) romacs-landing--pins)
    (romacs-landing--draw)
    (romacs-page-goto 'open command)))

(defun romacs-landing-unpin ()
  "Remove the selected custom shortcut."
  (interactive)
  (let* ((command (cadr (romacs-page-selected-name)))
         (entry (seq-find (lambda (item) (eq (cadr item) command)) romacs-landing--pins)))
    (unless entry (user-error "Select a shortcut you added first"))
    (setq romacs-landing--pins (delq entry romacs-landing--pins))
    (romacs-landing--draw)
    (romacs-page-first)))

(defun romacs-landing-source ()
  "Read the Lisp that builds this page."
  (interactive)
  (find-function 'romacs-landing--sections))

(defun romacs-landing-game ()
  "See how the C extension draws its frames."
  (interactive)
  (romacs-browser "https://github.com/romacs-org/romacs-doom/blob/main/src/frames.c"))

(defun romacs-landing-chat ()
  "See how Jabber starts its Elixir application."
  (interactive)
  (romacs-browser "https://github.com/romacs-org/romacs-jabber/blob/main/daemon/lib/romacs_jabber/application.ex"))

(defun romacs-landing-core ()
  "See the garbage collector in the Rust core."
  (interactive)
  (romacs-browser "https://github.com/romacs-org/romacs/blob/master/crates/romacs-vm/src/gc.rs"))

(defun romacs-landing--draft (example)
  "Open an editable, unsent draft of EXAMPLE."
  (let* ((id (car example))
         (buffer (alist-get id romacs-landing--drafts)))
    (unless (buffer-live-p buffer)
      (setq buffer (generate-new-buffer (format " *Romacs draft %s*" id)))
      (setf (alist-get id romacs-landing--drafts) buffer)
      (with-current-buffer buffer
        (romacs-landing-draft-mode)
        (insert (nth 4 example))
        (buffer-enable-undo)
        (set-buffer-modified-p nil))
      (romacs-input-create :owner (current-buffer) :buffer buffer :min-lines 6 :max-lines 9
                           :side-inset 15 :bottom-inset 20 :foot-fn #'romacs-landing--draft-foot))
    (pcase-dolist (`(,_ . ,other) romacs-landing--drafts)
      (when-let* (((not (eq other buffer)))
                  (session (romacs-input-buffer-session other))
                  ((eq (romacs-input-session-window session) (selected-window))))
        (romacs-input-hide session)))
    (romacs-input-open (romacs-input-buffer-session buffer) (selected-window))))

(defun romacs-landing--draft-foot (width)
  "Describe draft keys within WIDTH columns."
  (concat (when (>= width 48) (propertize "  Agent draft      " 'face 'romacs-ui-muted))
          (romacs-key-hints '((romacs-landing-send . "Send") (romacs-input-session-quit . "Back")) nil width "     ")))

(defun romacs-landing-send ()
  "Start an agent with this draft after confirmation."
  (interactive nil romacs-landing-draft-mode)
  (let ((prompt (buffer-substring-no-properties (point-min) (point-max)))
        (directory default-directory))
    (when (string-blank-p prompt) (user-error "Write a request first"))
    (when (yes-or-no-p "Send this request to a new agent? ")
      (let ((session (romacs-agent-start directory prompt)))
        (romacs-input-session-dismiss)
        (romacs-agent-show session)))))

(defvar-keymap romacs-landing-draft-mode-map
  :parent romacs-floater-text-mouse-map
  "C-c C-c" #'romacs-landing-send
  "C-c C-k" #'romacs-input-session-dismiss)

(define-derived-mode romacs-landing-draft-mode text-mode "Agent draft"
  "Prepare a request without contacting a provider."
  (visual-line-mode 1))

(defun romacs-landing--open (action)
  "Run ACTION in the current window or open its prompt for editing."
  (if (consp action) (romacs-landing--draft action)
    (call-interactively (or (command-remapping action) action))))

(defun romacs-landing--line (key text &optional face air below)
  "Show TEXT as a quiet line in FACE, AIR pixels under what is over it and
BELOW over what is under it."
  (let ((text (if face (propertize text 'face face) text)))
    (romacs-page-section key nil 'chips
      (list (romacs-page-item key (if (or air below) (romacs-ui-block text :pad (list 0 (or air 0) 0 (or below 0))) text) :action nil)))))

(defun romacs-landing--panorama (whole)
  "The pixels that the panorama, WHOLE or the low one, is high when 540 wide."
  (if whole 170 136))

(defun romacs-landing--illustration (room air whole)
  "The static panorama for ROOM pixels, or a text title without images.
AIR pixels are over it.  One that is not WHOLE is a fifth lower."
  (let ((file (expand-file-name (if whole "images/romacs-landing.png" "images/romacs-landing-low.png") data-directory)))
    (if-let* (((display-images-p)) ((file-readable-p file))
              (image (create-image file 'png nil :scale 1 :width room
                                   :height (max 1 (round (* room (romacs-landing--panorama whole)) 540)) :ascent 'center)))
        (romacs-landing--line 'art (propertize " " 'display image) nil air)
      (romacs-landing--line 'art "ROMACS" 'romacs-landing-headline air))))

(defun romacs-landing--request (example wide)
  "One EXAMPLE with its language, using the full title on a WIDE page."
  (pcase-let ((`(,id ,role ,text ,path ,_draft) example))
    (romacs-page-item id (propertize (if wide text
                                      (pcase id
                                        ('galaxies "Crash two spiral galaxies.")
                                        ('city "Fly over my Git history.")
                                        ('trace "Trace a key to the screen.")
                                        ('study "Quiz me on a chapter.")))
                                    'face 'romacs-landing-question)
                      :action example :icon (romacs-landing--glyph role 'romacs-ui-accent)
                      :note path :help "Open an editable draft")))

(defvar-local romacs-landing--show-styles nil)

(defconst romacs-landing--styles
  '((emacs "Emacs" romacs-landing-use-emacs)
    (vim "Vim" romacs-landing-use-vim)
    (hybrid "Hybrid" romacs-landing-use-hybrid)))

(defvar-local romacs-landing--before nil
  "The windows as the styles opened, the one that was in first, each
\(WINDOW VIEW SCROLLED OVER): how it was, and how far it was then scrolled.")

(defun romacs-landing--high (window end)
  "The pixels the text up to END is high in WINDOW."
  (cdr (window-text-pixel-size window (point-min) end)))

(defun romacs-landing--over (window end)
  "The pixels that the text up to END is higher than WINDOW, or 0."
  (max 0 (- (romacs-landing--high window end) (window-body-height window t))))

(defun romacs-landing--settle (window new)
  "Show the page in WINDOW from its top if all of it fits, or scrolled from there
by no more than it lacks.  Any other scroll is the user's, but not of a NEW one:
its first margins had the display scroll."
  (let ((over (romacs-landing--over window (point-max))))
    (cond ((or new (= over 0)) (romacs-page-from-top window))
          ((and (= (window-start window) (point-min)) (> (window-vscroll window t) over)) (romacs-page-from-top window over)))))

(defun romacs-landing--make-room (window)
  "Scroll WINDOW by the pixels it lacks for the styles, and return how many.
By lines all of the panorama would be gone.  Where that takes what is selected
there out of sight it stays as it is, and the result is nil."
  (let ((over (romacs-landing--over window (or romacs-landing--end (point-max)))))
    (when (<= over (romacs-landing--high window (save-excursion (goto-char (window-point window)) (pos-bol))))
      (romacs-page-from-top window over)
      over)))

(defun romacs-landing--open-styles (window)
  "Select the editing style in use in WINDOW, with the styles in sight in all."
  (setq romacs-landing--before
        (mapcar (lambda (pane) (list pane (romacs-page-view pane) (window-vscroll pane t)))
                (cons window (remq window (romacs-landing--panes))))
        romacs-landing--show-styles t)
  (romacs-landing--draw)
  (romacs-page-goto 'styles (nth 2 (assq romacs-editing-style romacs-landing--styles)))
  (dolist (entry romacs-landing--before) (nconc entry (list (romacs-landing--make-room (car entry))))))

(defun romacs-landing--back (entry first)
  "Have the window of ENTRY, of `romacs-landing--before', show what it did.
One that is not the FIRST stays on its item, and where the user scrolled it."
  (pcase-let ((`(,window (,point ,start) ,scrolled ,over) entry))
    (when (and (window-live-p window) (eq (window-buffer window) (current-buffer))
               (or first (and over (= (window-start window) (point-min)) (= (window-vscroll window t) over))))
      (romacs-page-view-back window (list (if first point (car (romacs-page-view window))) start))
      (set-window-vscroll window scrolled t))))

(defun romacs-landing--close-styles (window)
  "Hide the editing styles from WINDOW, and have the page back where it was."
  (let ((before romacs-landing--before) (there (eq (car (romacs-page-selected-name window)) 'styles)))
    (setq romacs-landing--before nil romacs-landing--show-styles nil)
    (dolist (entry before) (romacs-landing--back entry (eq entry (car before))))
    (romacs-landing--draw)
    (when (and there (not (eq window (caar before)))) (romacs-page-first))))

(defun romacs-landing-key-style ()
  "Show or hide the editing styles on the welcome page."
  (interactive)
  (funcall (if romacs-landing--show-styles #'romacs-landing--close-styles #'romacs-landing--open-styles)
           (get-buffer-window)))

(defun romacs-landing--heading (id title air)
  "The heading TITLE of ID, AIR pixels under what is over it."
  (romacs-landing--line id
    (concat (propertize title 'face 'romacs-landing-label)
            (when (eq id 'ask)
              (concat "    " (romacs-key-hints '((romacs-page-open . "Edit prompt")) 'romacs-ui-caption))))
    nil air (romacs-ui-space 'xs)))

(defun romacs-landing--tall-p (height)
  "Whether windows HEIGHT pixels high have room for the page with its lines
spaced.  What the page shows has no part in it."
  (>= height (romacs-ui-zoomed 1140)))

(defun romacs-landing--roomy-p (height)
  "Whether windows HEIGHT pixels high have room for the whole panorama over two
shortcuts to a row, which make more rows than four."
  (>= height (romacs-ui-zoomed 1210)))

(defun romacs-landing--columns (columns width heights)
  "How many of COLUMNS, of WIDTH pixels, the page takes in windows HEIGHTS high.
With two shortcuts to a row it is no wider than leaves its panorama, which is
higher the wider it is, the room that the rest does not take, the key styles
with that whether they show or not.  A window too low for one of 56 columns,
under which more lines wrap, has no say in it, and scrolls."
  (let* ((unit (frame-char-width)) (sides (* 2 (romacs-ui-space 'l))) (lowest (apply #'min heights)) (roomy (romacs-landing--roomy-p lowest))
         (rest (romacs-ui-zoomed (cond (roomy 972) ((romacs-landing--tall-p lowest) 959) (t 820))))
         (fitting (mapcar (lambda (height) (/ (+ sides (/ (* 540 (- height rest)) (romacs-landing--panorama roomy))) unit)) heights)))
    (if (= 4 (romacs-landing--across (- width sides) (append romacs-landing--apps romacs-landing--tools))) columns
      (apply #'min columns (seq-filter (lambda (most) (>= most (romacs-ui-zoomed 56))) fitting)))))

(defun romacs-landing--release-line (version air)
  (when version
    (romacs-landing--line 'release (format "Romacs %s is available." version)
                          'romacs-ui-accent air)))

(defun romacs-landing--sections (room height)
  "The sections of the page for ROOM by HEIGHT pixels."
  (let* ((tall (romacs-landing--tall-p height)) (air (romacs-ui-space (if tall 'l 'm)))
         (wide (>= room (* 83 (max 1 (string-pixel-width "M" (current-buffer))))))
         (roomy (romacs-landing--roomy-p height))
         ;; A heading is nearer to what it is of than to what is over it.  There is
         ;; less of that for spaced lines, or the more rows of a narrow page.
         (apart (cond ((or roomy (and wide (not tall))) (max (romacs-ui-space 'xl) (* 2 (romacs-ui-chip-gap))))
                      (t (romacs-ui-zoomed (if tall 20 15)))))
         (whole (and tall (or wide roomy)))
         (apps (append romacs-landing--apps romacs-landing--pins))
         (across (romacs-landing--across room (append apps romacs-landing--tools))))
    (list (romacs-landing--illustration room air whole)
          (romacs-landing--release-line romacs-landing--release air)
          (romacs-landing--line 'title "Think of Romacs as the computer."
                                'romacs-landing-headline (romacs-ui-space 'l))
          (romacs-landing--line 'intro
                      (if wide "Your browser, mail client and agents run here. You can change Romacs while it runs."
                        "You and your agents can change Romacs while it runs.") 'romacs-landing-body)
          (romacs-landing--line 'extend
                      (concat (propertize (if wide "Write extensions in " "Extend it in ") 'face 'romacs-landing-body)
                              (propertize "any language" 'face '(bold romacs-landing-body))
                              (propertize (if wide " and glue them together with Elisp." ", with Elisp as the glue.")
                                          'face 'romacs-landing-body)))
          (romacs-landing--line 'core
                      (if wide
                          (concat "Even the Rust core is yours to change. Halfway through writing an email, "
                                  "you can have an agent rewrite the garbage collector, rebuild Romacs and restart it. "
                                  "You’re still halfway through the same email, undo history and all.")
                        (concat "Change the Rust core mid-email. Rebuild, restart and "
                                "finish the same email, undo history and all."))
                      'romacs-landing-body (and tall air))
          (romacs-landing--heading 'launch "Open" apart)
          (romacs-landing--grid 'open apps room across)
          (romacs-landing--heading 'ask "Ask an agent" apart)
          (romacs-page-section 'prompts nil 'rows
            (mapcar (lambda (item) (romacs-landing--request item wide)) romacs-landing--prompts))
          (romacs-landing--heading 'custom "Look inside" apart)
          (romacs-landing--grid 'look romacs-landing--tools room across)
          (romacs-landing--line 'hint (romacs-landing--hints (if wide "    " "  ")) nil air
                                (when romacs-landing--show-styles (romacs-ui-space 'xs)))
          (when romacs-landing--show-styles
            (romacs-page-section 'styles nil 'chips (mapcar #'romacs-landing--style-item romacs-landing--styles))))))

(defun romacs-landing--style-item (style)
  "Show STYLE and mark the active choice."
  (pcase-let ((`(,value ,name ,command) style))
    (romacs-page-item command (if (eq value romacs-editing-style) (concat "✓ " name) name)
                      :tone (when (eq value romacs-editing-style) 'accent)
                      :note (unless (eq value 'emacs) "Experimental"))))

(defun romacs-landing--hints (separator)
  "Welcome shortcuts in the active keymaps joined by SEPARATOR."
  (let ((menu (seq-find (lambda (k) (eq (key-binding k) 'romacs-mode-menu))
                        (where-is-internal 'romacs-mode-menu (current-global-map)))))
    (string-join
     (delq nil
           (list (romacs-key-hints
                  (append '((romacs-landing-pin . "Add shortcut"))
                          (when romacs-landing--pins '((romacs-landing-unpin . "Remove")))
                          '((romacs-tutorial . "Tutorial") (romacs-landing-key-style . "Key style")))
                  'romacs-ui-caption nil separator)
                 (when menu
                   (concat (propertize (romacs-key-hint-description menu) 'face 'help-key-binding)
                           (propertize " All keys" 'face 'romacs-ui-caption)))
                 (romacs-key-hints '((romacs-startup-screen-close . "Close")) 'romacs-ui-caption)))
     separator)))

(defun romacs-landing--panes ()
  "Return the visible top-level panes that share this launcher."
  (seq-remove (lambda (w) (frame-parent (window-frame w)))
              (get-buffer-window-list (current-buffer) 'nomini 'visible)))

(defvar-local romacs-landing--margins nil
  "Entries (WINDOW ORIGINAL APPLIED) for panes padded by this launcher.")

(defconst romacs-landing--min-margins (cons 0 0)
  "The `min-margins' of a window this page is centred in: it has room to be
split, as the margins get smaller.  A split gives the new window both.")

(defun romacs-landing--inherited-margin (window margins)
  "Find the padded pane split to create WINDOW with MARGINS."
  (when (eq (window-parameter window 'min-margins) romacs-landing--min-margins)
    (seq-find (lambda (entry) (equal (nth 2 entry) margins)) romacs-landing--margins)))

(defun romacs-landing--pane (window)
  "Return WINDOW, its unpadded width, its original margins, that width in pixels."
  (let* ((margins (window-margins window))
         (saved (or (assq window romacs-landing--margins)
                    (romacs-landing--inherited-margin window margins)))
         (base (if (equal margins (nth 2 saved)) (cadr saved) margins))
         (pad (cl-flet ((sum (margins) (+ (or (car margins) 0) (or (cdr margins) 0)))) (- (sum margins) (sum base)))))
    (list window (+ (window-body-width window) pad) base (+ (window-body-width window t) (* pad (frame-char-width))))))

(defun romacs-landing--set-min-margins (window on)
  "Have WINDOW say if ON that its margins may be smaller, else not any more.
What another has it say stays."
  (let ((now (window-parameter window 'min-margins)))
    (cond ((and on (not now)) (set-window-parameter window 'min-margins romacs-landing--min-margins))
          ((and (not on) (eq now romacs-landing--min-margins)) (set-window-parameter window 'min-margins nil)))))

(defun romacs-landing--release-windows ()
  "Take `min-margins' from the windows that show something else by now."
  (walk-windows (lambda (window)
                  (unless (buffer-local-value 'romacs-landing--drawn (window-buffer window)) (romacs-landing--set-min-margins window nil)))
                'nomini t))

(defun romacs-landing--centre (windows heights)
  "Centre the shared launcher in WINDOWS, which are HEIGHTS pixels high."
  (let* ((panes (mapcar #'romacs-landing--pane windows)) (most (min 100 (apply #'min (mapcar #'cadr panes))))
         (pixels (apply #'min (mapcar (pcase-lambda (`(,_ ,available ,_ ,pixels)) (- pixels (* (- available most) (frame-char-width)))) panes)))
         (width (romacs-landing--columns most pixels heights)))
    (setq romacs-landing--margins
          (seq-filter (lambda (entry)
                        (let ((w (car entry)))
                          (and (not (memq w windows)) (window-live-p w)
                               (eq (window-buffer w) (current-buffer)))))
                      romacs-landing--margins))
    (pcase-dolist (`(,window ,available ,base ,_) panes)
      (let* ((pad (- available width)) (left (/ pad 2))
             ;; The right has the odd one: the page is as wide in all of them.
             (desired (if (zerop pad) base
                        (cons (+ left (or (car base) 0)) (+ (- pad left) (or (cdr base) 0))))))
        (unless (equal desired (window-margins window))
          (set-window-margins window (car desired) (cdr desired)))
        (romacs-landing--set-min-margins window (> pad 0))
        (when (> pad 0)
          ;; As the window tells them: 0 as nil.
          (push (list window base (window-margins window)) romacs-landing--margins))))))

(defun romacs-landing--draw ()
  "Lay out the page once for all visible panes."
  (when-let* ((windows (romacs-landing--panes)))
    (with-selected-window (car windows)
      (unless (eq (cadr romacs-landing--drawn) romacs-editing-style) (romacs-landing--bind-style))
      (let* ((heights (mapcar (lambda (w) (window-body-height w t)) windows)) (height (apply #'min heights))
             (width (progn (romacs-landing--centre windows heights)
                           (apply #'min (mapcar (lambda (w) (window-body-width w t)) windows))))
             (room (max 1 (- width (* 2 (romacs-ui-space 'l))))))
        (setq-local line-spacing (if (romacs-landing--tall-p height) 0.22 0))
        (romacs-page-show (romacs-landing--sections room height) romacs-landing--end)
        (unless romacs-landing--end (romacs-landing--run-hook))
        (dolist (window windows) (romacs-landing--settle window (not (memq window (car romacs-landing--drawn)))))
        (setq romacs-landing--drawn (list windows romacs-editing-style (romacs-key-hint-generation)))))))

(defun romacs-landing--refresh-style (&rest _)
  "Update the visible launcher after a key, pane or editing style change."
  (when-let* ((window (get-buffer-window "*Romacs*" 'visible)))
    (with-current-buffer (window-buffer window)
      (when (and romacs-landing--parent
                 (or (not (eq (cadr romacs-landing--drawn) romacs-editing-style))
                     (not (eql (nth 2 romacs-landing--drawn) (romacs-key-hint-generation)))
                     (not (seq-set-equal-p (car romacs-landing--drawn) (romacs-landing--panes) #'eq))))
        (romacs-landing--draw)))))

(defun romacs-landing--refresh-icons ()
  "Draw the visible page again as icons show now; another is drawn once shown."
  (when-let* ((buffer (get-buffer "*Romacs*")) ((buffer-local-value 'romacs-landing--parent buffer)))
    (with-current-buffer buffer (romacs-landing--draw))))

(add-hook 'romacs-icons-refresh-hook #'romacs-landing--refresh-icons)

(defun romacs-landing--resize (window)
  "Reflow the page when WINDOW changes dimensions, or shows another buffer."
  (romacs-landing--release-windows)
  (when (and (window-live-p window) (eq (window-buffer window) (current-buffer)))
    (romacs-landing--draw)))

(defun romacs-landing--cleanup ()
  "Release the welcome page's hooks and draft buffers."
  (remove-hook 'post-command-hook #'romacs-landing--refresh-style)
  (dolist (window (get-buffer-window-list nil 'nomini t)) (romacs-landing--set-min-margins window nil))
  (dolist (entry romacs-landing--drafts)
    (when (buffer-live-p (cdr entry)) (kill-buffer (cdr entry)))))

(defun romacs-landing--choose (value)
  (romacs-save-editing-style value)
  (if romacs-landing--show-styles (romacs-landing-key-style)
    (romacs-landing--refresh-style)))

(defun romacs-landing-use-emacs ()
  "Switch to Emacs bindings now and remember them."
  (interactive)
  (romacs-landing--choose 'emacs))

(defun romacs-landing-use-vim ()
  "Switch to Evil's Vim bindings now and remember them."
  (interactive)
  (romacs-landing--choose 'vim))

(defun romacs-landing-use-hybrid ()
  "Use Vim navigation with Emacs-style insert bindings now and remember it."
  (interactive)
  (romacs-landing--choose 'hybrid))

(defvar-keymap romacs-landing-map
  :doc "Welcome commands in *Romacs*."
  "+" #'romacs-landing-pin
  "-" #'romacs-landing-unpin
  "k" #'romacs-landing-key-style
  "t" #'romacs-tutorial
  "<mouse-1>" #'romacs-page-open-clicked
  "<down-mouse-1>" #'ignore
  "<home>" #'romacs-page-first
  "<end>" #'romacs-page-last
  "E" #'romacs-landing-use-emacs
  "V" #'romacs-landing-use-vim
  "H" #'romacs-landing-use-hybrid)

(dolist (app (append romacs-landing--apps romacs-landing--tools))
  (keymap-set romacs-landing-map (car app) (cadr app)))

(defun romacs-landing--bind-style ()
  "Keep local overrides while the page takes its keys of the editing style.
A page's come after the letters of this one."
  (set-keymap-parent (current-local-map)
                     (make-composed-keymap
                      (if (eq romacs-editing-style 'emacs) romacs-landing-map
                        (require 'romacs-evil-views)
                        (list romacs-landing-map romacs-evil-views-page-map))
                      romacs-landing--parent)))

(defun romacs-landing--home-keymap ()
  (let ((map (make-sparse-keymap)))
    (keymap-popup-annotate map
      :description (lambda () (concat "Romacs · " (cadr (assq romacs-editing-style romacs-landing--styles))))
      :exit-key "C-g" :persistent nil
      :group "Workspace"
      romacs-agent-start "Start agent"
      find-file "Open file"
      project-switch-project "Open project"
      :group "Editing style"
      romacs-landing-use-emacs "Enlightened (Emacs)"
      romacs-landing-use-vim (lambda () (if (< (window-body-width) 45)
                                        "Vim · Experimental" "Evil (Vim) · Experimental"))
      romacs-landing-use-hybrid "Hybrid · Experimental"
      :group "Welcome"
      romacs-tutorial "Tutorial"
      romacs-landing-pin "Add shortcut"
      romacs-landing-unpin "Remove shortcut"
      romacs-startup-screen-close "Close")
    map))

(defun romacs-landing--command-p (_symbol buffer)
  "Whether BUFFER shows the welcome page."
  (buffer-local-value 'romacs-landing--parent buffer))

(dolist (command '(romacs-landing-key-style romacs-landing-pin romacs-landing-unpin romacs-landing-game romacs-landing-chat
                   romacs-landing-core romacs-landing-source romacs-landing-use-emacs romacs-landing-use-vim romacs-landing-use-hybrid))
  (put command 'completion-predicate #'romacs-landing--command-p))

(defun romacs-landing ()
  "Set up the startup page, retaining the startup keymap as its parent."
  (setq-local evil-buffer-regexps '(("")))
  (when (bound-and-true-p evil-local-mode) (evil-local-mode -1))
  (setq romacs-landing--parent (current-local-map))
  (use-local-map (romacs-landing--home-keymap))
  (romacs-landing--bind-style)
  (romacs-page-mode 1)
  (setq-local romacs-pane-header nil mode-line-format nil
              romacs-page-open-function #'romacs-landing--open
              romacs-page-draw-function #'romacs-landing--draw)
  (add-hook 'kill-buffer-hook #'romacs-landing--cleanup nil t)
  (add-hook 'post-command-hook #'romacs-landing--refresh-style)
  (add-hook 'window-size-change-functions #'romacs-landing--resize nil t)
  (add-hook 'window-buffer-change-functions #'romacs-landing--resize nil t)
  (when (romacs-landing--panes) (romacs-landing--draw)))

(defun romacs-landing--show-release (end version)
  "Show VERSION only on the page that still owns END."
  (when-let* ((buffer (marker-buffer end)))
    (with-current-buffer buffer
      (when (eq end romacs-landing--end)
        (setq romacs-landing--release version)
        (romacs-landing--draw)))))

(defun romacs-landing--run-hook ()
  "Give user hooks the area after the first drawing of the page."
  (let ((inhibit-read-only t))
    (save-excursion
      (goto-char (point-max))
      (setq romacs-landing--end (copy-marker (point)))
      (run-hooks 'romacs-landing-hook)
      (set-marker-insertion-type romacs-landing--end t))
    (when (and (not noninteractive) romacs-check-for-updates-at-startup)
      (run-at-time 0 nil #'romacs-release-check
                   (apply-partially #'romacs-landing--show-release romacs-landing--end)))
    (set-buffer-modified-p nil)))

(declare-function romacs-gui-loadup-startup-buffer "romacs-gui-command-line")
(declare-function romacs-gui-loadup-startup-screen "romacs-gui-command-line")

(defun romacs-landing-show (&optional concise)
  "Show the *Romacs* landing: in another window if CONCISE, else in the
selected one (`romacs-gui-loadup-startup-screen').  Reuse the buffer, or
build it again as startup does: q kills it."
  (interactive)
  (romacs-gui-loadup-startup-screen (romacs-gui-loadup-startup-buffer "*Romacs*") concise))

(defun romacs-landing--empty-session-p ()
  "Whether the session holds nothing yet: only what startup leaves.
Hidden buffers, *Messages*, the landing and an untouched *scratch*."
  (seq-every-p (lambda (buffer)
                 (let ((name (buffer-name buffer)))
                   (or (string-prefix-p " " name)
                       (member name '("*Messages*" "*Romacs*"))
                       (and (equal name "*scratch*") (not (buffer-modified-p buffer))))))
               (buffer-list)))

(defun romacs-landing-new-client ()
  "Show the landing to a client with nothing to visit, on an empty session.
Where startup would: not with `initial-buffer-choice' or
`inhibit-startup-screen' set; and not over a prompt or a search under way."
  (when (and (not initial-buffer-choice) (not inhibit-startup-screen)
             (not isearch-mode) (not (active-minibuffer-window))
             (romacs-landing--empty-session-p))
    (romacs-landing-show)))

(provide 'romacs-landing)
;;; romacs-landing.el ends here
