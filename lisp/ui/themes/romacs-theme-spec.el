;;; romacs-theme-spec.el --- Palette rules and face specifications  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A palette names base colours and may pin any derived slot.
;; `romacs-theme-rules' gives the defaults, shared with the extra
;; roles in romacs-theme-roles.el.  `romacs-theme--delta' combines
;; contrast adjustments with the author's overrides, in that order.

;;; Code:

;;;; Palette expressions

(defun romacs-color--lch (hex)
  "HEX as (L CHROMA HUE), Oklab's polar form."
  (let ((lab (romacs-color-oklab hex)))
    (list (nth 0 lab) (sqrt (+ (* (nth 1 lab) (nth 1 lab)) (* (nth 2 lab) (nth 2 lab))))
          (atan (nth 2 lab) (nth 1 lab)))))

(defun romacs-color-at-hue (degrees bg fg contrast)
  "An Oklch colour at DEGREES, moving from BG toward FG to reach CONTRAST."
  (let* ((fl (car (romacs-color-oklab fg)))
         (bl (car (romacs-color-oklab bg)))
         (step (if (> fl bl) 0.01 -0.01))
         (hue (* degrees (/ 3.141592653589793 180)))
         (lightness (+ bl (* 0.4 (- fl bl))))
         (colour nil))
    ;; Lightness alone moves, in Oklch, so the chroma that tells hues
    ;; apart stays as far as the gamut allows.  Stop short of white when
    ;; the background is too light for the requested contrast.
    (while (progn (setq colour (romacs-color-from-oklab (romacs-color--oklch lightness 0.13 hue)))
                  (and (< (romacs-color-contrast colour bg) contrast) (< 0 lightness 0.92)))
      (setq lightness (+ lightness step)))
    colour))

(defun romacs-color-grey-p (colour)
  "Whether COLOUR has too little Oklch chroma for its hue to be useful."
  (< (nth 1 (romacs-color--lch colour)) 0.02))

(defun romacs-color-hues-apart-p (a b)
  "Whether colours A and B are at least 30 degrees apart in Oklch."
  (let ((turn (abs (- (nth 2 (romacs-color--lch a)) (nth 2 (romacs-color--lch b)))))
        (pi 3.141592653589793))
    (>= (min turn (- (* 2 pi) turn)) (/ pi 6))))

(defun romacs-theme-lighten (color amount)
  "COLOR with its Oklab lightness raised by AMOUNT (0 to 1)."
  (romacs-color-lift color amount))

(defun romacs-theme-darken (color amount)
  "COLOR with its Oklab lightness lowered by AMOUNT (0 to 1)."
  (romacs-color-lift color (- amount)))

(defun romacs-theme-blend (a b amount)
  "The colour AMOUNT (0 to 1) of the way from A to B, in Oklab."
  (romacs-color-mix a b amount))

(defvar romacs-theme--reading nil
  "The slots a theme being defined has so far, as (SLOT . VALUE).")

(defun romacs-theme--eval-palette (rows)
  "ROWS, `def-romacs-theme''s PALETTE, as a palette: a row's form is
evaluated with the slots before it bound."
  (let ((env nil) (palette nil))
    (dolist (row rows (reverse palette))
      (let* ((given (nth 1 row))
             (value (if (consp given)
                        (let ((romacs-theme--reading env)) (eval given env))
                      given)))
        (setq palette (cons (list (car row) value) palette)
              env (cons (cons (car row) (if (symbolp value) (cdr (assq value env)) value)) env))))))

(defun romacs-theme--infer-mode (palette)
  "`light' if PALETTE's `bg' is, else `dark'."
  (if (> (nth 0 (romacs-color-oklab (nth 1 (assq 'bg palette)))) 0.6) 'light 'dark))

;;;; Base slots and derived colours

(defconst romacs-theme-base-slots
  '(mode bg bg-dark bg-darker bg-alt fg fg-dim fg-light fg-bright accent selection muted
    red yellow orange green cyan blue magenta brown
    bright-red bright-yellow bright-green bright-cyan bright-blue bright-magenta)
  "The base slots of a palette, Omarchy colors.toml's keys: `mode' (`dark'
or `light') and colours.  Only `bg', `fg' and the six hues `red' `green'
`yellow' `blue' `magenta' `cyan' are required; `romacs-theme-rules'
derives the others.")

(defun romacs-theme--accent-alt (get)
  "The secondary accent: `blue', or `magenta' when `accent' is a blue
(their Oklab hues within 40 degrees).  GET reads a slot."
  (let ((da (- (nth 2 (romacs-color--lch (funcall get 'accent)))
               (nth 2 (romacs-color--lch (funcall get 'blue))))))
    (if (< (abs (atan (sin da) (cos da))) (* 40 (/ 3.141592653589793 180))) (funcall get 'magenta) (funcall get 'blue))))

(defun romacs-theme--document-hue (ink &optional chroma)
  "Oklch hue of INK in degrees, nil at or below CHROMA."
  (let ((lch (romacs-color--lch ink)))
    (when (> (nth 1 lch) (or chroma 0.035))
      (mod (* (nth 2 lch) (/ 180 3.141592653589793)) 360))))

(defun romacs-theme--document-text (get)
  "Body ink, quieting a strongly coloured foreground like Manegarm's green."
  (let* ((fg (funcall get 'fg)) (hue (romacs-theme--document-hue fg 0.06)))
    (if (and hue (not (<= 190 hue 310)))
        (romacs-color-chroma fg 0.2)
      fg)))

(defun romacs-theme--document-accent (get)
  "Use the cool accent, or turn the accent towards blue.
Even blue can signal an error, as in Omarchy Lumon."
  (let ((alarm (romacs-theme--document-hue (funcall get 'error)))
        (accent (funcall get 'accent)) found)
    (dolist (slot '(accent accent-alt blue cyan))
      (unless found
        (let* ((ink (funcall get slot)) (hue (romacs-theme--document-hue ink)))
          (when (or (null hue)
                    (and (<= 190 hue 310) (or (null alarm) (> (abs (- hue alarm)) 40))))
            (setq found ink)))))
    (or found (romacs-color-rotate accent (if (and alarm (<= 240 alarm 320)) 200 280) 180))))

(defun romacs-color-alike-p (a b)
  "Whether A and B are too close in Oklab to tell apart, even for greys."
  (let ((a (romacs-color-oklab a)) (b (romacs-color-oklab b)) (sum 0))
    (while a
      (let ((apart (- (pop a) (pop b)))) (setq sum (+ sum (* apart apart)))))
    (< (sqrt sum) 0.05)))

(defun romacs-theme--warning (get)
  "Keep GET's yellow for grey errors or when the two hues are distinct."
  (let ((yellow (funcall get 'yellow)) (alarm (funcall get 'error)))
    (if (or (romacs-color-grey-p alarm) (romacs-color-hues-apart-p yellow alarm)) yellow
      (let ((bg (funcall get 'bg)) (fg (funcall get 'fg))
            (floor (if (eq (funcall get 'mode) 'light) 4.5 9.5))
            (success (funcall get 'success))
            ;; Modus uses info for the visible success face.  Prefer a warm
            ;; hue clear of both, then one clear of the face itself.
            (visible (funcall get 'info))
            (hues '(75 100 105 54 40)) clear distinct best)
        (while (and hues (not best))
          (let ((ink (romacs-color-at-hue (pop hues) bg fg floor)))
            (when (romacs-color-hues-apart-p ink alarm)
              (unless clear (setq clear ink))
              (when (romacs-color-hues-apart-p ink visible)
                (unless distinct (setq distinct ink))
                (when (romacs-color-hues-apart-p ink success) (setq best ink))))))
        (or best distinct clear yellow)))))

(defun romacs-theme--link (get)
  "The secondary accent, unless a reader would take it for an error, as in
Omarchy Matte Black, whose magenta is its red: then the accent, or what
headings have for one.  A theme whose errors are grey keeps grey links."
  (let ((alarm (funcall get 'error)) (ink (funcall get 'accent-alt)) (accent (funcall get 'accent)))
    (cond ((not (and (romacs-theme--document-hue alarm) (romacs-color-alike-p ink alarm))) ink)
          ((romacs-color-alike-p accent alarm) (funcall get 'document-accent))
          (t accent))))

(defun romacs-theme--shared-aa-p (a b)
  "Whether one colour reads at WCAG AA's 4.5:1 on both A and B: black
or white does, if any colour does."
  (or (>= (min (romacs-color-contrast "#000000" a) (romacs-color-contrast "#000000" b)) 4.5)
      (>= (min (romacs-color-contrast "#ffffff" a) (romacs-color-contrast "#ffffff" b)) 4.5)))

(defun romacs-theme--list-match (get)
  "Lift a hit above a list's row, keeping readable letters under Hl-Line."
  (let* ((hit (funcall get 'bg-match))
         (fill (romacs-color--floor-on hit (list (funcall get 'bg)) 1.8)))
    (if (romacs-theme--shared-aa-p fill (funcall get 'bg-highlight)) fill hit)))

(defun romacs-theme--match-ink (get &optional tint)
  "First accent distinct from GET's text after flooring on every row.
When trying a selection TINT, return nil if it leaves no such colour."
  (let* ((bg (funcall get 'bg))
         (text (romacs-color--floor-on (funcall get 'fg) (list bg) 4.5))
         (grounds (list bg (funcall get 'selection) (funcall get 'glass)
                        (or tint (funcall get 'glass-selection))))
         (roles '(accent accent-alt cyan magenta yellow green))
         ink)
    (while (and roles (not ink))
      (let ((colour (romacs-color--floor-on (funcall get (pop roles)) grounds 4.5)))
        (unless (romacs-color-alike-p colour text) (setq ink colour))))
    (or ink (unless tint (romacs-color--floor-on (funcall get 'accent) grounds 4.5)))))

(defun romacs-theme--glass-selection (get)
  "A selected row on glass: the glass tinted toward the accent, by at
most 22%, leaving a readable match distinct from the text on both the
glass and the row.  GET reads a slot."
  (let* ((glass (funcall get 'glass)) (accent (funcall get 'accent))
         (amounts '(0.22 0.18 0.14 0.1 0.06 0.03)) found)
    (while (and amounts (not found))
      (let ((tint (romacs-color--floor-on (romacs-color-mix glass accent (pop amounts)) (list glass) 1.33)))
        (when (and (romacs-theme--shared-aa-p glass tint) (romacs-theme--match-ink get tint))
          (setq found tint))))
    ;; If a lighter band leaves no readable ink, darken it (and conversely).
    (or found
        (romacs-color--floor-on (romacs-color-lift glass (if (eq (funcall get 'mode) 'light) 0.1 -0.1))
                                (list glass) 1.33))))

(defconst romacs-theme-rules
  '(;; The base slots a short palette leaves out.
    (bg-dark lift-away bg -0.025)
    (bg-darker lift-away bg -0.045)
    (bg-alt lift-away bg 0.05)
    (fg-dim mix fg bg 0.45)
    (fg-light mix fg bg 0.12)
    (fg-bright lift-away fg 0.06)
    (accent . blue)
    (selection mix bg accent 0.3)
    (muted mix bg fg 0.35)
    (bright-red lift-away red 0.06)
    (bright-yellow lift-away yellow 0.06)
    (bright-green lift-away green 0.06)
    (bright-cyan lift-away cyan 0.06)
    (bright-blue lift-away blue 0.06)
    (bright-magenta lift-away magenta 0.06)
    (cursor . fg-bright)
    (accent-alt call romacs-theme--accent-alt)
    (orange mix yellow red 0.5)
    (brown mix fg-dim red 0.5)
    (document-text call romacs-theme--document-text)
    (document-title lift-away document-text 0.06)
    (document-accent call romacs-theme--document-accent)
    ;; Chrome.
    (border mix bg fg 0.15)
    ;; Glass: the background lifted the same Oklab lightness on every
    ;; theme, so a layer stands off a mid-grey one (zenburn) as well.
    (glass lift-away bg 0.055)
    ;; A selected row on glass, tinted toward the accent from the glass
    ;; itself: a theme's own `selection' is for the editor's background
    ;; and may be darker than the glass.
    (glass-selection call romacs-theme--glass-selection)
    (match-ink call romacs-theme--match-ink)
    (hover lift-away bg-alt 0.06)
    (glow . accent)
    (glow-soft chroma accent 0.6)
    ;; Text that must stay readable.
    (fg-muted floor muted bg 3.0)
    (fg-dim* floor fg-dim bg 4.5)
    (prompt . accent)
    ;; A key in help, popups and the completion layer: a cool blue, as
    ;; Modus keys are, floored on each of their backgrounds
    ;; (`help-key-binding').
    (keybind . blue)
    ;; Bands, highlights, search, diff.
    (bg-mode-line . bg-alt)
    (bg-mode-line-inactive . bg-dark)
    (fg-mode-line-inactive . fg-muted)
    (bg-region . selection)
    (bg-highlight mix bg selection 0.5)
    (bg-search mix bg yellow 0.35)
    (bg-search-current mix bg accent 0.5)
    (bg-match mix bg accent 0.3)
    (bg-list-match call romacs-theme--list-match)
    (bg-paren mix bg magenta 0.5)
    (diff-add mix bg green 0.2)
    (diff-remove mix bg red 0.2)
    (diff-change mix bg yellow 0.2)
    (diff-add-refine mix bg green 0.35)
    (diff-remove-refine mix bg red 0.35)
    (diff-change-refine mix bg yellow 0.35)
    ;; Meanings.
    (error . red)
    (warning call romacs-theme--warning)
    (success . green)
    (info . blue)
    (link call romacs-theme--link)
    ;; Font-lock roles.
    (keyword . magenta)
    (function . bright-magenta)
    (variable . cyan)
    (type . bright-cyan)
    (constant . bright-blue)
    (string . green)
    (comment . fg-muted)
    (builtin . bright-magenta)
    (doc . fg-light)
    (preprocessor . orange)
    (negation . red)
    (fl-warning . warning)
    (regexp . accent)
    ;; The terminal's sixteen, Omarchy's own mapping.
    (ansi-0 . bg) (ansi-1 . red) (ansi-2 . green) (ansi-3 . yellow)
    (ansi-4 . blue) (ansi-5 . magenta) (ansi-6 . cyan) (ansi-7 . fg)
    (ansi-8 . muted) (ansi-9 . bright-red) (ansi-10 . bright-green) (ansi-11 . bright-yellow)
    (ansi-12 . bright-blue) (ansi-13 . bright-magenta) (ansi-14 . bright-cyan) (ansi-15 . fg-bright))
  "How each slot a palette leaves out is derived: (SLOT . OTHER) takes
OTHER's colour; (SLOT OP ARGS...) applies OP to ARGS, slot names or
numbers: `mix' A B AMOUNT (`romacs-color-mix'), `floor' FG BG MINIMUM
\(`romacs-color-floor'), `chroma' C FACTOR, `rotate' C TARGET STEP
\(`romacs-color-rotate'), `lift-away' C DELTA (lighter on a dark palette,
darker on a light one), and `call' FUNCTION, called with a slot reader.")

(defconst romacs-theme-slots
  (let ((slots (reverse romacs-theme-base-slots)))
    (dolist (rule romacs-theme-rules (reverse slots))
      (unless (memq (car rule) slots) (setq slots (cons (car rule) slots)))))
  "Every slot a resolved palette holds.")

(defconst romacs-theme--rule-index
  (let ((table (make-hash-table :test 'eq)))
    (dolist (rule romacs-theme-rules table)
      (unless (gethash (car rule) table) (puthash (car rule) (cdr rule) table))))
  "Hash table of `romacs-theme-rules' for O(1) slot lookup.")

(defun romacs-theme--binding-index (bindings)
  "Index resolved BINDINGS, an alist of (NAME . VALUE) pairs, by name."
  (let ((index (make-hash-table :test 'eq :size (length bindings))))
    (dolist (entry bindings index)
      (puthash (car entry) (cdr entry) index))))

;;;; Modus settings

(defun romacs-theme--modus-palette (modus)
  "The palette MODUS describes, Modus's every entry (overrides first, as
Modus merges them): MODUS is a plist of :base, :preference, :core (a
`romacs-theme-modus-' core palette's symbol), :overrides and :user."
  (append (plist-get modus :overrides) romacs-theme-common-palette-overrides
          (plist-get modus :user)
          (romacs-theme-modus-generate-palette (plist-get modus :base) (plist-get modus :preference)
                                               (symbol-value (plist-get modus :core)))))

(defconst romacs-theme--modus-constants
  '((fg-table-dim "gray50") (term-dim "#595959") (term-light "#a6a6a6"))
  "The literal colours of Modus's table, under the names
romacs-theme-modus.el gives them, as Modus has them: a theme with its own
roles sets these names, one on Modus's palette gets Modus's values.")

(defun romacs-theme--modus-bindings (palette)
  "PALETTE's names, each with its colour, as (NAME . VALUE): the first row
of a name wins, a name in its place is followed, and a value that is
neither gives `unspecified', as `romacs-theme-modus-retrieve-palette-value'
does."
  (let ((index (make-hash-table :test 'eq)) (names nil))
    (dolist (row palette)
      (when (eq (gethash (car row) index 'absent) 'absent)
        (puthash (car row) (nth 1 row) index)
        (setq names (cons (car row) names))))
    (mapcar (lambda (name)
              (let ((value (gethash name index)) (steps 0))
                (while (and value (symbolp value) (not (eq value 'unspecified)))
                  (when (> (setq steps (1+ steps)) 64) (error "Palette name `%s' refers to itself" name))
                  (setq value (gethash value index)))
                (cons name (if (stringp value) value 'unspecified))))
            (reverse names))))

(defvar romacs-theme--table nil
  "Modus's table as a function of a vector of its names' values and a mode,
built once: a world holds it, so a session's first theme does not pay for
it.  (`romacs-theme--table-names' lists the names.)")

(defvar romacs-theme--table-names nil
  "The names `romacs-theme--table''s vector holds, in order.")

(defun romacs-theme--table ()
  "`romacs-theme--table', built on first use."
  (or romacs-theme--table
      (let ((names (mapcar #'car (append romacs-theme-modus-vivendi-palette romacs-theme--modus-constants)))
            (slot -1))
        (setq romacs-theme--table-names names
              romacs-theme--table
              (eval `(lambda (values mode)
                       (let* ((c t)
                              ,@(mapcar (lambda (name) (list name `(aref values ,(setq slot (1+ slot))))) names))
                         (cons (list ,@romacs-theme-modus-faces)
                               (list ,@romacs-theme-modus-custom-variables
                                     (list 'frame-background-mode (list 'quote mode))))))
                    t)))))

(defun romacs-theme--table-settings (bindings mode &optional index)
  "The faces and variables Modus's table gives BINDINGS, (NAME . VALUE),
for a theme of MODE, as (FACES . VARIABLES): `modus-themes-theme''s
evaluation.  VARIABLES are (VARIABLE VALUE), evaluated.  Optional INDEX
is an `eq' hash table of BINDINGS."
  (let* ((table (romacs-theme--table))
         (index (or index (romacs-theme--binding-index bindings)))
         (vec (make-vector (length romacs-theme--table-names) 'unspecified))
         (i 0))
    (dolist (name romacs-theme--table-names)
      (aset vec i (gethash name index 'unspecified))
      (setq i (1+ i)))
    (let ((settings (funcall table vec mode)) vars)
      (dolist (row (cdr settings))
        (push (list (car row) (eval (nth 1 row) t)) vars))
      (cons (car settings) (nreverse vars)))))

(defun romacs-theme--modus-settings (modus mode)
  "The faces and variables Modus's table gives the palette MODUS
describes, for a theme of MODE, as (FACES . VARIABLES)."
  (romacs-theme--table-settings
   (romacs-theme--modus-bindings (append (romacs-theme--modus-palette modus) romacs-theme--modus-constants))
   mode))

;;;; Face overrides

(defconst romacs-theme--colour-attributes
  '(:foreground :background :distant-foreground :underline :overline :strike-through :box)
  "The face attributes whose values may name a palette slot.")

(defun romacs-theme--face-value (value env)
  "VALUE of a colour attribute under ENV, (NAME . VALUE): a slot's name
reads the colour, a `romacs-theme-' form evaluates, a list maps."
  (cond ((and (symbolp value) (stringp (cdr (assq value env)))) (cdr (assq value env)))
        ((and (consp value) (symbolp (car value)) (string-prefix-p "romacs-theme-" (symbol-name (car value))))
         (eval value env))
        ((consp value) (mapcar (lambda (each) (romacs-theme--face-value each env)) value))
        (t value)))

(defconst romacs-theme-typography-attributes '(:family :foundry :height :width :font :fontset)
  "The face attributes a theme's own rows may not set: text size and
family are the user's, and every theme shows the typography Modus's table
gives (`romacs-theme-headings' and its other options).")

(defconst romacs-theme--pitch-faces '(fixed-pitch fixed-pitch-serif variable-pitch)
  "The faces whose inheritance changes a face's family.")

(defun romacs-theme--without-pitch (inherit)
  "INHERIT, an `:inherit' value, without `romacs-theme--pitch-faces'."
  (if (listp inherit)
      (let ((kept nil))
        (dolist (face inherit) (unless (memq face romacs-theme--pitch-faces) (push face kept)))
        (if (cdr kept) (nreverse kept) (car kept)))
    (and (not (memq inherit romacs-theme--pitch-faces)) inherit)))

(defun romacs-theme--override (row mode env)
  "ROW of `def-romacs-theme''s FACES as (FACE . ATTRIBUTES) for a theme of
MODE, or nil where it has no branch for MODE.  A font attribute
\(`romacs-theme-typography-attributes', or inheriting a pitch face) is
dropped: a theme sets colours and styles."
  (let ((attributes (if (memq (nth 1 row) '(&dark &light))
                        (plist-get (cdr row) (if (eq mode 'light) '&light '&dark))
                      (cdr row)))
        (out nil))
    (while attributes
      (let* ((key (car attributes))
             (given (nth 1 attributes))
             (value (cond ((memq key romacs-theme--colour-attributes)
                           (romacs-theme--face-value given env))
                          ((eq key :inherit) (romacs-theme--without-pitch given))
                          (t given))))
        (unless (or (memq key romacs-theme-typography-attributes)
                    (and (eq key :inherit) given (null value)))
          (push key out)
          (push value out))
        (setq attributes (cdr (cdr attributes)))))
    (and out (cons (car row) (nreverse out)))))

(defun romacs-theme--delta (floors faces mode env)
  "The attributes FLOORS' moves and FACES, `def-romacs-theme''s rows, set for
a theme of MODE, as (FACE . ATTRIBUTES), the rows last so they win."
  (let ((out nil))
    (dolist (move floors) (push (list (car move) :foreground (nth 2 move)) out))
    (dolist (row faces (nreverse out))
      (let ((ov (romacs-theme--override row mode env)))
        (when ov (push ov out))))))

;;;; Merging face specifications

(defun romacs-theme--clause-attributes (clause)
  "The attributes of face spec CLAUSE, a property list."
  (if (consp (car (cdr clause))) (car (cdr clause)) (cdr clause)))

(defun romacs-theme--plist-set (plist key val)
  "Copy of PLIST with KEY set to VAL, sharing its tail after KEY."
  (let (prefix)
    (while (and plist (not (eq (car plist) key)))
      (push (car plist) prefix)
      (push (car (cdr plist)) prefix)
      (setq plist (cdr (cdr plist))))
    (nconc (nreverse prefix) (cons key (cons val (cdr (cdr plist)))))))

(defun romacs-theme--merge-plist (own attributes)
  "Copy of plist OWN with ATTRIBUTES merged over it."
  (if (and attributes (null (cdr (cdr attributes))))
      (romacs-theme--plist-set own (car attributes) (car (cdr attributes)))
    (let ((merged (copy-sequence own)) (rest attributes))
      (while rest
        (setq merged (plist-put merged (car rest) (car (cdr rest)))
              rest (cdr (cdr rest))))
      merged)))

(defun romacs-theme--with-attributes (spec attributes)
  "Face SPEC with ATTRIBUTES, a property list, set in every clause a
display can select: a `default' clause only underlies those.  A spec with
no such clause for all displays gains one."
  (if (and (null (cdr spec)) (eq (car (car spec)) t))
      (list (cons t (romacs-theme--merge-plist (romacs-theme--clause-attributes (car spec)) attributes)))
    (let ((out nil) (has-t nil))
      (dolist (clause spec)
        (let ((disp (car clause)))
          (if (eq disp 'default)
              (push clause out)
            (when (eq disp t) (setq has-t t))
            (push (cons disp (romacs-theme--merge-plist (romacs-theme--clause-attributes clause) attributes)) out))))
      (unless has-t (push (cons t (romacs-theme--merge-plist nil attributes)) out))
      (nreverse out))))

(defun romacs-theme--merge-rows (rows over)
  "ROWS, (FACE SPEC), with OVER's rows in their place, each face once."
  (let ((replaced (make-hash-table :test 'eq :size (length over))) (out nil))
    (dolist (row over) (puthash (car row) t replaced))
    (dolist (row rows) (unless (gethash (car row) replaced) (push row out)))
    (nconc (nreverse out) (copy-sequence over))))

(defun romacs-theme--apply-delta (rows delta)
  "ROWS with DELTA's attributes, (FACE . ATTRIBUTES), merged over them, a
face with no row gaining one."
  (if (null delta)
      rows
    (let ((index (make-hash-table :test 'eq :size (length delta)))
          (seen (make-hash-table :test 'eq :size (length delta))) (faces nil) (out nil) (extra nil))
      (dolist (entry delta)
        (let* ((face (car entry)) (known (gethash face index)))
          (if known (puthash face (append known (cdr entry)) index)
            (puthash face (cdr entry) index)
            (push face faces))))
      (dolist (row rows)
        (let* ((face (car row)) (attributes (gethash face index)))
          (if attributes
              (progn (puthash face t seen)
                     (push (list face (romacs-theme--with-attributes (car (cdr row)) attributes)) out))
            (push row out))))
      (dolist (face (nreverse faces))
        (unless (gethash face seen) (push (list face (list (cons t (gethash face index)))) extra)))
      (if extra (nconc (nreverse out) (nreverse extra)) (nreverse out)))))

(provide 'romacs-theme-spec)
;;; romacs-theme-spec.el ends here
