;;; romacs-faces.el --- The faces of Romacs's chrome  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; The faces the panes, layers, toasts, the landing and the completion
;; panel are drawn in.  None carries a colour of its own: a theme sets
;; them (lisp/ui/themes/romacs-theme.el), and without one they inherit standard
;; faces or are derived from them (romacs-chrome.el
;; `romacs-chrome-derived-faces').

;;; Code:

(eval-when-compile (require 'cl-lib))

(defgroup romacs-faces nil
  "The faces of Romacs's chrome."
  :group 'faces)

(defface romacs-layer-glow '((t))
  "The theme's accent for a raised layer's glow and focus edge.")

(defface romacs-pane-header-mark '((t))
  "Romacs's R in a pane header: the mark's red where it shows on the
frame's background (`romacs-chrome-derived-faces'), else the default
foreground.")

(defface romacs-pane-focus '((t :inherit romacs-layer-glow))
  "The selected pane's edge: its foreground.")

(defface romacs-pane-border '((t))
  "The hairline round every other pane: its foreground.")

;; The pane headers' grounds and hairline, which
;; lisp/ui/romacs-pane-header.el derives with their text faces.
(defface romacs-pane-header-rule '((t :inherit romacs-pane-border))
  "The hairline across a `pill' pane header's room, and along a `strip'
one's bottom edge: its foreground.")

(defface romacs-pane-header-strip '((t :inherit mode-line-active))
  "The focused pane's header in the `strip' style.")

(defface romacs-pane-header-strip-inactive '((t :inherit mode-line-inactive))
  "Another pane's header in the `strip' style.")

(defface romacs-layer-glass '((t))
  "A glass layer's background.")

(defface romacs-layer-toast '((t :inherit romacs-layer-glass))
  "A message toast's text and background.")

(defface romacs-layer-toast-error '((t :inherit error))
  "An error toast: its foreground is the toast's glow.")

(defface romacs-layer-selection '((t :inherit region))
  "The band a layer's selected row is drawn on.")

(defface romacs-landing-mark '((t :inherit romacs-layer-glow))
  "The landing's mark: its key light.")

(defface romacs-landing-word '((t :inherit default))
  "The landing's wordmark.")

(defface romacs-landing-tutorial '((t :inherit romacs-layer-glow :weight bold))
  "The landing's tutorial hint, the one a newcomer should see first: bold,
in the theme's accent.")

(defface romacs-ui-rule-label '((t :inherit shadow :slant normal))
  "The label and meta text of a labelled rule.")

(defface romacs-menu-danger '((t :inherit error))
  "What destroys, an action's label and its icon: red in every theme, and
legible on glass and on the selected row.")

(defface romacs-complete-name '((t))
  "The name of a candidate on glass, stronger than its group label.")

(defface romacs-complete-note '((t :inherit shadow))
  "A completion annotation, legible on both glass and the selected row.")

(defface romacs-complete-group-title '((t :inherit romacs-ui-rule-label))
  "Title above a group of completion candidates.")

(defface romacs-complete-current '((t :inherit romacs-layer-selection :extend t))
  "Face used to highlight the currently selected candidate.")

(defface romacs-complete-match '((t :inherit romacs-layer-glow :weight bold))
  "Matched letters in completion and search results.")

(defface romacs-list-match '((t :inherit match :weight bold))
  "Filled hit in a line of search results.")

(defun romacs-faces-some (predicate face &optional seen)
  "Whether PREDICATE holds for a named face in FACE or its parents.
FACE can also be a list of faces or an anonymous face."
  (cond ((or (null face) (memq face seen)) nil)
        ((keywordp (car-safe face))
         (romacs-faces-some predicate (plist-get face :inherit) seen))
        ((and (consp face) (proper-list-p face))
         (cl-loop for part in face thereis (romacs-faces-some predicate part seen)))
        ((symbolp face)
         (or (funcall predicate face)
             (and (facep face)
                  (romacs-faces-some predicate (face-attribute face :inherit) (cons face seen)))))))

(defun romacs-faces--customized-p (face)
  "Whether the user changed FACE directly."
  (or (get face 'face-modified) (assq 'user (get face 'theme-face))
      (assq face face-remapping-alist)))

(defun romacs-faces-remap-matches (faces &optional filled)
  "Use the shared match face for FACES in this list, keeping user overrides.
FILLED gives hits a background so they stand out in long lines."
  (romacs-faces-remap faces (if filled 'romacs-list-match 'romacs-complete-match)))

(defun romacs-faces-remap (faces role)
  "Show FACES as the face ROLE in this buffer, keeping user overrides."
  (let ((remaps face-remapping-alist))
    (dolist (face faces)
      (unless (romacs-faces-some #'romacs-faces--customized-p face)
        (push (list face role) remaps)))
    (setq-local face-remapping-alist remaps)))

(defface romacs-complete-prompt '((t :inherit shadow))
  "Face of a completing prompt's label and count in the panel: the input
is what the panel shows first.")

(defun romacs-faces-copy-remapping (entry)
  "Copy ENTRY for the in-place edits of `face-remap-add-relative'.
Keep a bare property list together as one face and preserve the identity
of individual specs so existing remapping cookies still work."
  (let ((specs (cdr entry)))
    (cons (car entry) (cond ((atom specs) specs)
                            ((keywordp (car specs)) (list specs))
                            (t (copy-sequence specs))))))

(defun romacs-faces-derive (face attributes)
  "Make ATTRIBUTES, those with a value, FACE's default spec when that changed.
Without any, FACE keeps the spec it has.  A theme's spec for FACE still
wins (faces.el `face-spec-recalc')."
  (let* ((kept (cl-loop for (key value) on attributes by #'cddr
                        when value append (list key value)))
         (spec `((t ,@kept))))
    (when (and kept (facep face) (not (equal spec (get face 'face-defface-spec))))
      (face-spec-set face spec 'face-defface-spec))))

(provide 'romacs-faces)
;;; romacs-faces.el ends here
