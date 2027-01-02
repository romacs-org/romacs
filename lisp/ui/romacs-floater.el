;;; romacs-floater.el --- Floating surfaces: kinds, focus, hiding and menu keys  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A floater is a layer (romacs-layer.el) of one of the `7+1' kinds of
;; doc/ui.org: seven that never take focus, and `input', which does.  Its
;; kind and how it interacts are plain data, `romacs-floater-kinds' and
;; `romacs-floater-interactions', kept on its frame's parameters
;; (`romacs-popup-kind', `romacs-layer-interaction', and the window it is
;; anchored to, `romacs-layer-anchor').  Menus, inputs (`romacs-input')
;; and the completion layer hide through one seam,
;; `romacs-floater-hide-frame', which runs `romacs-floater-hide-functions'
;; and hands focus back to the window the user works in
;; (`romacs-layer-workspace-window') when the frame was the focused one
;; (`romacs-floater-focused-frame').
;;
;; A menu takes no focus, so the keys of its buffer reach it through a
;; transient map while it shows (`romacs-floater-take-keys'): a key its
;; buffer's local map binds runs there, the menu's window selected, so
;; point moves in the menu as in a window of its own, and its buffer's own
;; `post-command-hook' runs after (`hl-line-mode' follows point).  A global
;; help key runs in the workspace window with the menu's buffer current,
;; so it describes the menu's keys and shows its help in the root frame.
;; `quit-window' hides the menu, and a buffer one of its commands shows
;; goes to the workspace window (`romacs-floater-outside-display-function'),
;; the menu hidden.  Any other key hides the menu and runs as if it had
;; never shown.  One menu takes keys at a time.

;;; Code:

(eval-when-compile (require 'cl-lib))
(require 'seq)
(require 'romacs-layer)

(defgroup romacs-floater nil
  "Floating surfaces over the frame: their kinds, focus and keys."
  :group 'romacs-layer)

(defcustom romacs-floater-interactions
  '((passive (no-accept-focus . t) (no-focus-on-map . t) (romacs-layer-interaction . passive))
    (transient (no-accept-focus . t) (no-focus-on-map . t) (romacs-layer-interaction . transient))
    (focusable (no-accept-focus . nil) (no-focus-on-map . nil) (romacs-layer-interaction . focusable)))
  "Each interaction's frame parameters, (MODE . PARAMETERS).  `passive'
takes neither focus nor keys; `transient' takes its buffer's keys without
focus while it shows (`romacs-floater-take-keys'); `focusable' is
selected while open (`romacs-input')."
  :type '(alist :key-type symbol :value-type (alist :key-type symbol :value-type sexp)))

(defcustom romacs-floater-kinds
  '((panel :radius 8 :padding 10 :interaction passive)
    (palette :radius 8 :padding 10 :interaction passive)
    (cursor :radius 6 :padding 4 :interaction passive)
    (hints :radius 8 :padding 10 :interaction passive)
    (card :radius 8 :padding 12 :interaction passive)
    (viewer :radius 10 :padding 12 :interaction passive)
    (drawer :radius 10 :padding 12 :interaction passive)
    (input :radius 12 :padding 14 :interaction focusable))
  "Each floater kind's look and interaction, (KIND . PLIST): `:radius' and
`:padding' in pixels, and `:interaction', a mode of
`romacs-floater-interactions'.  `romacs-popup-look' is this table."
  :type '(alist :key-type symbol :value-type (plist :value-type sexp)))

(defconst romacs-floater-card-gap 8 "Pixels between a prompt and its card.")

(defvar romacs-floater-show-functions nil
  "Functions called with a floater's FRAME and KIND each time it shows, and
as a drawer in view moves or changes size with the frame it is on.")

(defvar romacs-floater-hide-functions nil
  "Functions called with a floater's FRAME and BUFFER as it hides
\(`romacs-floater-hide-frame').")

(defun romacs-floater--toasts-beside (frame _what)
  "Place the toasts anew as FRAME, a card they keep off, shows or hides.
Those over another top-level frame stay as they are."
  (when (and romacs-layer--toasts (eq (frame-parameter frame 'romacs-popup-kind) 'card))
    (let ((root (romacs-chrome-root-frame frame)))
      (when (and (eq root (romacs-chrome-root-frame)) (romacs-layer--frame-of (caar romacs-layer--toasts) root)
                 (romacs-layer--asked root frame))
        (romacs-layer--toast-stack)))))

(add-hook 'romacs-floater-show-functions #'romacs-floater--toasts-beside)
(add-hook 'romacs-floater-hide-functions #'romacs-floater--toasts-beside)

(defcustom romacs-floater-outside-display-function #'romacs-floater-display-in-workspace
  "How a buffer a menu's command shows, other than the menu's own, is
shown: called with BUFFER, the `display-buffer' ALIST, the
WORKSPACE-WINDOW the user works in and LEAVE, a function that hides the
menu; returning the window used, or nil for `display-buffer''s other
actions to show it."
  :type 'function)

(defcustom romacs-floater-help-prefix-predicate #'romacs-floater-help-prefix-p
  "Whether a key sequence, called with it, starts with a global help
prefix: a menu taking keys runs such a sequence's help command in the
workspace window, its own buffer current."
  :type 'function)

(defcustom romacs-floater-help-buffer-arguments
  '((describe-key . 1) (describe-key-briefly . 2))
  "Help commands that look keys up in the selected window's buffer unless
given one, (COMMAND . INDEX), INDEX the place of that buffer among their
arguments: run from a menu taking keys, they are given the menu's."
  :type '(alist :key-type symbol :value-type natnum))

(defvar-local romacs-floater-row-function nil
  "In a menu's buffer, a function of a POSITION returning where the row
there is, for `romacs-floater-select-function', or nil where there is
none: a click on a row then selects it and does what RET does.  Nil when
the menu's rows take no click.")

(defvar-local romacs-floater-select-function #'goto-char
  "How a click selects a row of this menu: called with its place.")

(defvar romacs-floater--keys-buffer nil "The buffer whose menu takes keys.")
(defvar romacs-floater--keys-exit nil "What ends its transient map.")

(defvar-local romacs-floater-own-keys nil
  "Non-nil in the buffer of a menu that takes its keys and clicks by means
of its own, not `romacs-floater-take-keys'.")

(defvar-keymap romacs-floater-text-mouse-map
  :doc "The mouse in a floater's text one types in: the left button places
the cursor and selects, the middle one pastes what was last selected, the
wheel scrolls.  A floater runs no command of the
global map, so a map for such text has this one for its parent."
  "<down-mouse-1>" #'mouse-drag-region "<mouse-1>" #'mouse-set-point "<drag-mouse-1>" #'mouse-set-region
  "<mouse-2>" #'mouse-yank-primary
  "<wheel-up>" #'mwheel-scroll "<wheel-down>" #'mwheel-scroll)

(defun romacs-floater-interaction-parameters (kind &optional buffer)
  "The frame parameters of KIND's interaction (`romacs-floater-kinds'):
`transient''s while BUFFER's menu takes keys."
  (alist-get (cond ((and buffer (or (eq buffer romacs-floater--keys-buffer)
                                    (buffer-local-value 'romacs-floater-own-keys buffer)))
                    'transient)
                   ((plist-get (alist-get kind romacs-floater-kinds) :interaction))
                   (t 'passive))
             romacs-floater-interactions))

;;;; Focus

(defvar romacs-floater--logical-frame nil
  "The frame a menu's command was typed in, while it runs with another
window selected (`romacs-floater--menu-run').")

(defun romacs-floater-focused-frame ()
  "The frame the user is in: the one a menu's running command was typed
in, else the selected frame."
  (if (frame-live-p romacs-floater--logical-frame) romacs-floater--logical-frame (selected-frame)))

(defalias 'romacs-floater-frame-shown-p #'romacs-frame-shown-p)

(defun romacs-floater-window-shown-p (window)
  "Non-nil when WINDOW is live on a shown frame (`romacs-floater-frame-shown-p')."
  (and (window-live-p window) (romacs-floater-frame-shown-p (window-frame window))))

(defun romacs-floater-should-return-focus-p (return-focus frame &optional focused-frame)
  "Non-nil when hiding FRAME hands focus back: RETURN-FOCUS asks it, or
FRAME is FOCUSED-FRAME (by default `romacs-floater-focused-frame')."
  (or return-focus (and frame (eq (or focused-frame (romacs-floater-focused-frame)) frame))))

(defun romacs-floater-return-focus (frame &optional anchor owner)
  "Focus the root frame of ANCHOR, a window, or of FRAME when it is shown,
and select ANCHOR when it is shown and, OWNER given, shows OWNER.  A dead
or invisible frame is never selected."
  (let ((root (romacs-chrome-root-frame (if (window-live-p anchor) anchor (and (frame-live-p frame) frame)))))
    (when (romacs-floater-frame-shown-p root)
      (select-frame-set-input-focus root)
      (when (and (romacs-floater-window-shown-p anchor)
                 (or (null owner) (and (buffer-live-p owner) (eq (window-buffer anchor) owner))))
        (select-window anchor)))))

;;;; Hiding

(cl-defun romacs-floater-hide-frame (frame &key return-focus anchor owner keep-focus)
  "Hide FRAME, a floater's: the one seam floaters hide through.
Whether focus goes back is decided first: unless KEEP-FOCUS (the caller
hands it back itself), when RETURN-FOCUS is non-nil or FRAME is the
focused frame (`romacs-floater-should-return-focus-p'),
`romacs-floater-return-focus' runs with ANCHOR and OWNER once it is
hidden.  A visible FRAME runs `romacs-floater-hide-functions' with its
buffer.  Return non-nil when FRAME was visible."
  (let ((return-p (and (not keep-focus) (romacs-floater-should-return-focus-p return-focus frame)))
        (shown (and (frame-live-p frame) (frame-visible-p frame) t)))
    (when shown
      (romacs-gesture-end (window-buffer (frame-root-window frame)))
      (make-frame-invisible frame)
      (run-hook-with-args 'romacs-floater-hide-functions frame (window-buffer (frame-root-window frame))))
    (when return-p (romacs-floater-return-focus frame anchor owner))
    shown))

(cl-defun romacs-floater-hide (buffer &key return-focus anchor owner)
  "Hide the floater showing BUFFER, keeping its frame for the next show:
`romacs-floater-hide-frame' with RETURN-FOCUS, ANCHOR and OWNER."
  (let ((buffer (get-buffer buffer)))
    (romacs-floater-hide-frame (and buffer (gethash buffer romacs-layer--frames))
                               :return-focus return-focus :anchor anchor :owner owner)))

(defun romacs-floater-info (frame-or-buffer)
  "The state of the floater FRAME-OR-BUFFER is or shows, a plist of its
:frame, :buffer, :kind, :interaction, :anchor, :visible, :taking-keys,
:minibuffer, :position and :size; nil when it has none."
  (let* ((buffer (and (or (stringp frame-or-buffer) (bufferp frame-or-buffer)) (get-buffer frame-or-buffer)))
         (frame (if buffer (gethash buffer romacs-layer--frames) frame-or-buffer)))
    (when (and (frame-live-p frame) (frame-parent frame))
      (let ((buffer (window-buffer (frame-root-window frame))))
        (list :frame frame :buffer buffer
              :kind (frame-parameter frame 'romacs-popup-kind)
              :interaction (or (frame-parameter frame 'romacs-layer-interaction) 'passive)
              :anchor (frame-parameter frame 'romacs-layer-anchor)
              :visible (eq (frame-visible-p frame) t)
              :taking-keys (eq buffer romacs-floater--keys-buffer)
              :minibuffer (eq frame (romacs--minibuffer-host frame))
              :position (frame-position frame)
              :size (cons (frame-text-cols frame) (frame-text-lines frame)))))))

(defun romacs-floater-select-row (frame row)
  "Set FRAME's `romacs-layer-selection' parameter to ROW when it differs.
Does nothing when FRAME is not a frame."
  (when (and (framep frame) (not (eq (frame-parameter frame 'romacs-layer-selection) row)))
    (set-frame-parameter frame 'romacs-layer-selection row)))

;;;; Menus that take keys

(defvar romacs-floater--keys-map
  (let ((map (make-sparse-keymap))) (define-key map [t] #'romacs-floater-menu-key) map)
  "Every key, while a menu takes keys.")

(defvar romacs-popup-hints-inhibit nil
  "Non-nil around a `set-transient-map' whose keys another menu shows
\(romacs-popup.el's hints).")

(defun romacs-floater--keys-window ()
  "The window of the menu taking keys, while it shows."
  (when-let* ((buffer romacs-floater--keys-buffer) ((buffer-live-p buffer)) (window (get-buffer-window buffer t))
              ((frame-visible-p (window-frame window))))
    window))

(defun romacs-floater-takes-keys-p (buffer)
  "Whether BUFFER owns the keys of a visible menu, even under a popup."
  (and (eq buffer romacs-floater--keys-buffer) (romacs-floater--keys-window)))

(defun romacs-floater-keys-buffer ()
  "The buffer of the floater currently taking keys, or nil."
  (and (buffer-live-p romacs-floater--keys-buffer) romacs-floater--keys-buffer))

(defun romacs-floater--sync-interaction (buffer)
  "Give BUFFER's live floater frame its interaction's parameters now
\(`romacs-floater-interaction-parameters')."
  (when-let* ((frame (and (buffer-live-p buffer) (gethash buffer romacs-layer--frames))) ((frame-live-p frame)))
    (modify-frame-parameters frame (romacs-floater-interaction-parameters
                                    (frame-parameter frame 'romacs-popup-kind) buffer))))

(defun romacs-floater-help-prefix-p (keys)
  "Non-nil when KEYS starts with `help-char' or a key the global map binds
to `help-command'."
  (and (> (length keys) 0)
       (or (eql (aref keys 0) help-char)
           (eq (lookup-key (current-global-map) (vector (aref keys 0))) 'help-command))))

(defun romacs-floater--function-key (keys)
  "KEYS, one function key event, as the command loop reads it through
`local-function-key-map' (<return> is RET, M-<return> M-RET), or nil."
  (let* ((event (and (= (length keys) 1) (aref keys 0)))
         ;; Its modifiers first: they parse a symbol `event-basic-type' reads.
         (modifiers (and (symbolp event) (event-modifiers event)))
         (plain (and (symbolp event) (lookup-key local-function-key-map (vector (event-basic-type event))))))
    (and (vectorp plain) (= (length plain) 1) (integerp (aref plain 0))
         (vector (seq-reduce (lambda (char modifier)
                               (if-let* ((shift (alist-get modifier '((meta . 27) (control . 26) (shift . 25)
                                                                      (hyper . 24) (super . 23) (alt . 22)))))
                                   (event-apply-modifier char modifier shift "")
                                 char))
                             modifiers (aref plain 0))))))

(defun romacs-floater--menu-command (keys map)
  "The binding of KEYS in MAP, a global remap, a help prefix, or function key."
  (let ((own (and map (lookup-key map keys)))
        (global (and map (lookup-key (current-global-map) keys))))
    (cond ((or (commandp own) (keymapp own)) own)
          ;; Dismiss before translating Escape to the Meta prefix.
          ((eq (aref keys (1- (length keys))) 'escape) #'quit-window)
          ((not map) nil)
          ((and (symbolp global) global (command-remapping global nil (list map))))
          ((and (or (commandp global) (keymapp global)) (funcall romacs-floater-help-prefix-predicate keys))
           global)
          ((when-let* ((plain (romacs-floater--function-key keys)))
             (romacs-floater--menu-command plain map))))))

(defun romacs-floater--help-key-p (keys map)
  "Non-nil when KEYS run a global help command for a menu whose local map
is MAP: MAP neither binds them nor remaps their command, and they start
with a help prefix (`romacs-floater-help-prefix-predicate')."
  (let ((own (lookup-key map keys)) (global (lookup-key (current-global-map) keys)))
    (and (not (commandp own)) (not (keymapp own))
         (not (and (symbolp global) global (command-remapping global nil (list map))))
         (funcall romacs-floater-help-prefix-predicate keys))))

(defun romacs-floater-take-keys (buffer &optional on-exit hide-fn)
  "Make the menu showing BUFFER take the keys its local map binds, until
it hides or another key is typed, then hide it with HIDE-FN called with
BUFFER (by default `romacs-floater-hide') and call ON-EXIT, if given (the
menu's own layers hide with it); a minibuffer is the menu's only while
one of its commands reads it (its map set aside): one opened over the
menu ends it.  Its layer's interaction is `transient' meanwhile."
  (unless (romacs-floater-takes-keys-p buffer)
    (when romacs-floater--keys-exit (funcall romacs-floater--keys-exit))
    (setq romacs-floater--keys-buffer buffer)
    (let ((depth (minibuffer-depth)) (romacs-popup-hints-inhibit t))
      (setq romacs-floater--keys-exit
            (set-transient-map romacs-floater--keys-map
                               ;; On, its [t] takes any key no map above it binds.
                               (lambda () (if (memq romacs-floater--keys-map overriding-terminal-local-map)
                                              (and (<= (minibuffer-depth) depth) (romacs-floater--keys-window))
                                            (> (minibuffer-depth) depth)))
                               (lambda ()
                                 (when (eq romacs-floater--keys-buffer buffer)
                                   (setq romacs-floater--keys-buffer nil romacs-floater--keys-exit nil)
                                   (funcall (or hide-fn #'romacs-floater-hide) buffer)
                                   (romacs-floater--sync-interaction buffer)
                                   (when on-exit (funcall on-exit))))))))
  (romacs-floater--sync-interaction buffer))

(defun romacs-floater-menu-key ()
  "Run the key just typed in the menu taking keys, or hide it and replay it."
  (declare (completion ignore))
  (interactive)
  (romacs-floater--menu-key (this-command-keys-vector)))

(defun romacs-floater--keys-done ()
  "End the menu taking keys, keeping a successor's map, or pop a map left over."
  (if romacs-floater--keys-exit (funcall romacs-floater--keys-exit)
    (internal-pop-keymap romacs-floater--keys-map 'overriding-terminal-local-map)))

(defun romacs-floater-dismiss (&optional buffer hide-fn)
  "Dismiss BUFFER's floater, ending key-taking when it owns the keys, else
hiding it with HIDE-FN (by default `romacs-floater-hide').  When BUFFER
is nil, dismiss the menu taking keys."
  (when-let* ((buf (if buffer (get-buffer buffer) romacs-floater--keys-buffer)))
    (if (eq buf romacs-floater--keys-buffer) (romacs-floater--keys-done)
      (funcall (or hide-fn #'romacs-floater-hide) buf))))

(defun romacs-floater--keys-restore (below)
  "Put the menu's map back above BELOW, the map it lay on: a map its command
pushed takes keys first and suspends it (`set-transient-map'); else on top."
  (let ((cell overriding-terminal-local-map))
    (while (and (consp (cdr cell)) (not (memq (cadr cell) (list below 'add-keymap-witness)))) (pop cell))
    (cond ((memq romacs-floater--keys-map overriding-terminal-local-map))
          ((consp (cdr cell)) (setcdr cell (cons romacs-floater--keys-map (cdr cell))))
          (t (internal-push-keymap romacs-floater--keys-map 'overriding-terminal-local-map)))))

(defun romacs-floater-display-in-workspace (buffer alist workspace leave)
  "Show BUFFER in WORKSPACE, the window the user works in, as ALIST asks,
and call LEAVE: the menu is to hide.  Nil when WORKSPACE is strongly
dedicated, for `display-buffer''s other actions to show BUFFER."
  (funcall leave)
  (unless (eq (window-dedicated-p workspace) t)
    (window--display-buffer buffer workspace 'reuse alist)))

(defun romacs-floater--outside (workspace menu leave)
  "A `display-buffer' action for the commands of MENU, the window of the
menu taking keys: a buffer of its own stays, any other goes to WORKSPACE
through `romacs-floater-outside-display-function', LEAVE hiding the menu."
  (lambda (buffer alist)
    (unless (eq buffer (window-buffer menu))
      (funcall romacs-floater-outside-display-function buffer alist workspace leave))))

(defun romacs-floater--outside-mouse-p (keys window)
  "Whether KEYS is a pointer or wheel event targeting a window other than WINDOW."
  (let* ((ev (and (= (length keys) 1) (aref keys 0)))
         (target (and (consp ev) (posnp (event-start ev)) (posn-window (event-start ev)))))
    (and (windowp target) (not (eq target window)))))

(defun romacs-floater--menu-row (window at)
  "The row at AT of the menu WINDOW shows, or nil off its rows."
  (with-current-buffer (window-buffer window)
    (and romacs-floater-row-function (integerp at) (funcall romacs-floater-row-function at))))

(defun romacs-floater--menu-shown (window)
  "What the menu in WINDOW shows, as `romacs-gesture-hold' takes it."
  (list (window-start window) (buffer-chars-modified-tick (window-buffer window))))

(defun romacs-floater--menu-select (event)
  "Put the menu's point on the row EVENT presses, and start a click there."
  (interactive (list last-input-event))
  (let* ((window (posn-window (event-start event))) (at (posn-point (event-start event))))
    (when-let* ((row (romacs-floater--menu-row window at)))
      (funcall romacs-floater-select-function row)
      ;; Selecting may draw the menu anew.
      (when (equal row (romacs-floater--menu-row window at))
        (romacs-gesture-hold event row (romacs-floater--menu-shown window))))))

(defun romacs-floater--mouse-command (event window)
  "What EVENT, the mouse's in WINDOW, the menu taking keys, runs there:
a press selects its row, its release on that very row does what RET does
\(`romacs-gesture-choose-p'), a wheel scrolls and another event is its
map's.  The menu stays."
  (let ((map (with-current-buffer (window-buffer window) (current-local-map))))
    (pcase (event-basic-type event)
      ((or 'wheel-up 'wheel-down) #'mwheel-scroll)
      ('mouse-1 (cond ((memq 'down (event-modifiers event)) #'romacs-floater--menu-select)
                      ((romacs-gesture-choose-p
                        event (romacs-floater--menu-row window (posn-point (event-start event)))
                        (romacs-floater--menu-row window (window-point window))
                        (romacs-floater--menu-shown window))
                       (romacs-floater--menu-command (kbd "RET") map))))
      (_ (romacs-floater--menu-command (vector (car event)) map)))))

(defun romacs-floater-wheel-lines (event)
  "How many rows the wheel EVENT scrolls a panel, less than none upwards."
  (let* ((step (car mouse-wheel-scroll-amount))
         (lines (* (if (integerp step) step 1) (event-line-count event)
                   (if mouse-wheel-progressive-speed (event-click-count event) 1))))
    (if (eq (event-basic-type event) 'wheel-up) (- lines) lines)))

(defun romacs-floater-spend-click (event)
  "Use up EVENT when it is a mouse button's, its release too: it only ends
a menu it is outside of.  Nil for any other event, a wheel's among them."
  (when (or (mouse-event-p event)
            ;; The side buttons, which GNU's predicate leaves out.
            (and (consp event) (symbolp (car event))
                 (string-match-p "\\`mouse-[0-9]+\\'" (symbol-name (event-basic-type event)))))
    (romacs--pointer-spend event)
    t))

(defun romacs-floater--menu-mouse (event window)
  "Take the mouse's EVENT for the menu taking keys, shown in WINDOW.  Outside
it a wheel goes on to what it is over, and a click ends the menu and is
used up (`romacs-floater-spend-click')."
  (if (not (romacs-floater--outside-mouse-p (vector event) window))
      (when-let* ((command (romacs-floater--mouse-command event window)))
        (romacs-floater--menu-run command window nil))
    (romacs-floater--keys-done)
    (unless (romacs-floater-spend-click event)
      (push (cons 'no-record event) unread-command-events))))

(defun romacs-floater--menu-key (keys)
  "Run KEYS in the menu or dismiss it, replaying unbound keys except Escape."
  (let ((window (romacs-floater--keys-window)) (event (aref keys (1- (length keys)))))
    (if (and window (consp event) (posnp (event-start event))
             ;; A click on a header or a mode line comes after its area's name.
             (or (= (length keys) 1) (eq (aref keys 0) (posn-area (event-start event)))))
        (romacs-floater--menu-mouse event window)
      (romacs-floater--menu-type keys window))))

(defun romacs-floater-read-keys (buffer)
  "Read and run keys for the menu showing BUFFER, which takes them, until it
ends: for a caller that waits for its answer."
  (unwind-protect
      (while (romacs-floater-takes-keys-p buffer)
        (romacs-floater--menu-key (read-key-sequence-vector nil)))
    (when (eq buffer romacs-floater--keys-buffer) (romacs-floater--keys-done))))

(defun romacs-floater--menu-type (keys window)
  "Run KEYS, typed, in the menu taking keys, shown in WINDOW, or hide it
and requeue them unrecorded unless Escape dismissed the menu."
  (let* ((map (and window (with-current-buffer (window-buffer window) (current-local-map))))
         (takes (lambda (before) (lambda (key) (romacs-floater--menu-command (vconcat before (vector key)) map))))
         (typed keys)
         (command (when window
                    (when (length= keys 1)
                      (setq keys (vector (romacs-latin-if-taken (aref keys 0) (funcall takes nil)))))
                    (romacs-floater--menu-command keys map))))
    (while (keymapp command)
      (let ((key (read-event (concat (key-description keys) "-"))))
        (setq typed (vconcat typed (vector key))
              keys (vconcat keys (vector (romacs-latin-if-taken key (funcall takes keys))))
              command (romacs-floater--menu-command keys map))))
    (if command (romacs-record-keys-as (append typed nil) (append keys nil)) (setq keys typed))
    (cond ((not command)
           (romacs-floater--keys-done)
           (setq unread-command-events (nconc (mapcar (lambda (ev) (cons 'no-record ev)) (listify-key-sequence keys)) unread-command-events)))
          (t (romacs-floater-run-command command window (romacs-floater--help-key-p keys map))))))

(defun romacs-floater-run-command (command window &optional help)
  "Run COMMAND for the menu in WINDOW, from its keys or a popup over it.
A global HELP command runs in the workspace with the menu buffer current."
  (if (eq command #'quit-window) (romacs-floater--keys-done)
    (romacs-floater--menu-run command window help)))

(defvar romacs-floater--help-buffer nil
  "The menu's buffer while a help command typed in it runs, for the help
commands that one calls (`romacs-floater--help-advice').")

(defun romacs-floater--help-run (command buffer)
  "Call COMMAND, a help command, interactively for BUFFER, the menu's:
BUFFER current, and given as COMMAND's argument where
`romacs-floater-help-buffer-arguments' says and COMMAND takes one.  Its
interactive spec reads keys under BUFFER's maps, no help pending (a
minibuffer it opens runs its own commands); its body may call another
help command (`help--help-screen'), which runs so too."
  (with-current-buffer buffer
    (let ((index (alist-get command romacs-floater-help-buffer-arguments))
          (most (cdr (func-arity command)))
          (args (let ((romacs-floater--help-buffer nil))
                  (advice-eval-interactive-spec (cadr (interactive-form command))))))
      (when (and index (or (not (numberp most)) (> most index)))
        (setq args (append args (make-list (max 0 (- (1+ index) (length args))) nil)))
        (setf (nth index args) buffer))
      (let ((romacs-floater--help-buffer buffer))
        (apply #'funcall-interactively command args)))))

(defun romacs-floater--help-advice (call function &rest args)
  "`call-interactively' (CALL) while a menu's help command runs: FUNCTION,
a command of `help-map', runs for the menu's buffer
\(`romacs-floater--help-run'); anything else, with ARGS, as ever."
  (let ((buffer romacs-floater--help-buffer))
    (if (and (buffer-live-p buffer) (symbolp function) (where-is-internal function help-map t))
        (romacs-floater--help-run function buffer)
      (apply call function args))))

(defun romacs-floater--call-help (command buffer)
  "Call COMMAND, a global help command, interactively for BUFFER, the
menu's, as are the help commands it calls (`romacs-floater--help-advice',
advising `call-interactively' only meanwhile)."
  (let ((added (not (advice-member-p #'romacs-floater--help-advice 'call-interactively))))
    (when added (advice-add 'call-interactively :around #'romacs-floater--help-advice))
    (unwind-protect
        (let ((romacs-floater--help-buffer buffer))
          (call-interactively command))
      (when added (advice-remove 'call-interactively #'romacs-floater--help-advice)))))

(defun romacs-floater--menu-call (command menu workspace help)
  "Call COMMAND, typed in the menu shown in MENU: a global HELP command
in WORKSPACE, the workspace window, so the root frame is selected, the
menu's buffer current; else in MENU, then its buffer's `post-command-hook'."
  (save-current-buffer
    (select-window (if help workspace menu) 'norecord)
    (set-buffer (window-buffer menu))
    (setq this-command command)
    (if help
        (romacs-floater--call-help command (current-buffer))
      (call-interactively command)
      (when (and (eq (window-buffer) (current-buffer)) (local-variable-p 'post-command-hook))
        (dolist (hook (remq t post-command-hook)) (funcall hook))))))

(defun romacs-floater--settle (orig workspace menu leave left)
  "Select where the user is after a menu's command, its buffer current.
When the menu LEFT (it showed a buffer outside, LEAVE, or closed
itself), the window the command selected, unless that is MENU or hidden;
else ORIG, the window the command was typed in, unless LEAVE or hidden;
else WORKSPACE, or the workspace window now."
  (let ((now (selected-window)))
    (select-window (cond ((and left (not (eq now menu)) (romacs-floater-window-shown-p now)) now)
                         ((and (not leave) (romacs-floater-window-shown-p orig)) orig)
                         ((romacs-floater-window-shown-p workspace) workspace)
                         (t (romacs-layer-workspace-window)))
                   'norecord)
    (set-buffer (window-buffer (selected-window)))))

(defun romacs-floater--menu-run (command menu help)
  "Run COMMAND for the menu taking keys, shown in MENU, as
`romacs-floater--menu-call' does with HELP, the frame it was typed in
the focused one meanwhile (`romacs-floater-focused-frame'); a buffer it
shows goes to the workspace window and hides the menu.  The selection
settles before the menu's map is back or the menu hides
\(`romacs-floater--settle')."
  (let* ((orig (selected-window))
         (workspace (romacs-layer-workspace-window (window-frame orig)))
         (below (cadr (memq romacs-floater--keys-map overriding-terminal-local-map)))
         (leave nil))
    ;; Popped, not let-bound: a dismissal or a map COMMAND pushes outlives it.
    (internal-pop-keymap romacs-floater--keys-map 'overriding-terminal-local-map)
    (unwind-protect
        (let ((romacs-floater--logical-frame (window-frame orig))
              (display-buffer-overriding-action
               (list (romacs-floater--outside workspace menu (lambda () (setq leave t))))))
          (romacs-floater--menu-call command menu workspace help))
      (let ((left (or leave (not (romacs-floater--keys-window)))))
        (romacs-floater--settle orig workspace menu leave left)
        (if left (romacs-floater--keys-done) (romacs-floater--keys-restore below))))))

(provide 'romacs-floater)
;;; romacs-floater.el ends here
