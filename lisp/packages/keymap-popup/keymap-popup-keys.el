;;; keymap-popup-keys.el --- The keys a popup takes for itself  -*- lexical-binding: t; -*-
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;; Copyright (C) 2026  Free Software Foundation, Inc.

;; Author: Thanos Apollo <public@thanosapollo.org>

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; When two key strings are one key, and the keys that control an open popup
;; whatever its keymap binds them to: those that leave it, those that turn its
;; pages and the prefix argument's.

;;; Code:

(require 'cl-lib)
(require 'seq)

(declare-function keymap-popup-next-page "keymap-popup" ())
(declare-function keymap-popup-previous-page "keymap-popup" ())
(declare-function keymap-popup--prefix-argument "keymap-popup" ())

(defun keymap-popup--alias-width (key)
  "Return the display width of KEY, ranking named keys first."
  (if (member key '("RET" "SPC" "DEL" "TAB")) 0 (string-width key)))

(defun keymap-popup-alias-key (keys &optional preferred)
  "Show up to two of KEYS requiring the fewest keystrokes.
Lead with PREFERRED when among them.
For a command only the label changes.  As an :exit-key the popup
takes both keys for itself and names only the first."
  (if (not (cdr keys)) (car keys)
    (let* ((strokes (lambda (key) (cl-count ?\s key)))
           (fewest (seq-min (mapcar strokes keys)))
           (short (seq-filter (lambda (key) (= (funcall strokes key) fewest)) keys))
           (sorted (sort short (lambda (a b)
                                 (let ((x (keymap-popup--alias-width a))
                                       (y (keymap-popup--alias-width b)))
                                   (if (= x y) (string-lessp a b) (< x y)))))))
      (when (member preferred sorted)
        (setq sorted (cons preferred (delete preferred sorted))))
      (if (or (null (cdr sorted)) (seq-some (lambda (key) (string-suffix-p "/" key)) (seq-take sorted 2)))
          (car sorted)
        (propertize (car sorted) 'keymap-popup-aliases (seq-take sorted 2))))))

(defun keymap-popup--compact-key (key)
  "Compact display string for KEY (arrows and backtab shortened)."
  (dolist (pair '(("<left>" . "←") ("<right>" . "→") ("<up>" . "↑")
                  ("<down>" . "↓") ("<backtab>" . "S-TAB") ("<escape>" . "ESC")))
    (when (string-search (car pair) key)
      (setq key (string-replace (car pair) (cdr pair) key))))
  (propertize key 'face 'keymap-popup-key))

(defun keymap-popup--display-key (key)
  "Show KEY and its alternative, distinguishing the latter from a sequence."
  (if-let* ((keys (get-text-property 0 'keymap-popup-aliases key)))
      (mapconcat #'keymap-popup--compact-key (if (member "C-SPC" keys) (remove "C-@" keys) keys)
                 (propertize " / " 'face 'romacs-popup-also))
    (keymap-popup--compact-key key)))

(defun keymap-popup--key-width (key)
  "Columns painted by KEY, including arrows wider than a cell."
  (if (and (display-graphic-p) (string-match-p "[^[:ascii:]]" key))
      (ceiling (string-pixel-width key) (max 1 (frame-char-width)))
    (string-width key)))

(defun keymap-popup--key-name (key)
  "KEY, a key description, normalized: \"C-m\" as \"RET\"."
  (key-description (key-parse key)))

(defun keymap-popup--key-events (key)
  "Return native keymap events for key string KEY, or nil for nil.
Expand Meta characters using `meta-prefix-char', as `define-key' does."
  (when key
    (cl-loop for event across (key-parse key)
             if (and (integerp event) (/= 0 (logand event #x8000000)))
             append (list meta-prefix-char (logand event (lognot #x8000000)))
             else collect event)))

(defun keymap-popup--same-key-p (a b)
  "Return non-nil when key strings A and B name the same native events."
  (and (stringp a) (stringp b)
       (equal (keymap-popup--key-events a) (keymap-popup--key-events b))))

(defun keymap-popup-exit-hint (key &optional back)
  "Label KEY with `cancel' or, when BACK returns to the parent menu, `back'."
  (concat (propertize key 'face 'keymap-popup-key) "  "
          (propertize (if back "back" "cancel")
                      'face (if (facep 'romacs-popup-also) 'romacs-popup-also 'shadow))))

(defconst keymap-popup-cancel-with-q (keymap-popup-alias-key '("C-g" "q") "C-g")
  "An :exit-key that advertises C-g and keeps q for dismissing the menu.")

(defun keymap-popup--exit-keys (key)
  "The popup exit KEY and its alias, if any."
  (when key (or (get-text-property 0 'keymap-popup-aliases key) (list key))))

(defun keymap-popup--fallback-exit (map default parent)
  "Use DEFAULT in MAP, preserving a command on C-g or a submenu's own q.
PARENT is the enclosing menu's explicit exit.  With no explicit exits,
both levels keep q for dismissal even when the underlying map binds it."
  (cond ((not (equal-including-properties default keymap-popup-cancel-with-q)) default)
        ((not (memq (keymap-lookup map "C-g") '(nil ignore keyboard-quit))) "q")
        ((and (equal parent "C-g") (keymap-lookup map "q")) "C-g")
        (t default)))

;; Romacs: Escape leaves every floating surface (doc/ui.org).  Unbound here it
;; would be read as ESC, the prefix of the Meta keys.
(defun keymap-popup--exits-p (key-str active)
  "Whether KEY-STR leaves the popup in state ACTIVE: its exit key or Escape."
  (or (equal key-str "<escape>")
      (seq-some (lambda (key) (keymap-popup--same-key-p key-str key))
                (keymap-popup--exit-keys (plist-get active :exit-key)))))

(defun keymap-popup--paging-keys (exit-key &optional all)
  "The keys that turn a popup's pages, those of C-v and M-v (with ALL,
C-M-v and C-M-S-v too) that neither begin EXIT-KEY nor begin with it
\(M-v is ESC v): the exit key wins."
  (let ((exits (mapcar #'keymap-popup--key-events (keymap-popup--exit-keys exit-key)))
        (prefix-p (lambda (a b) (equal a (seq-take b (length a))))))
    (seq-remove (lambda (key)
                  (let ((events (keymap-popup--key-events key)))
                    (seq-some (lambda (exit)
                                (or (funcall prefix-p events exit) (funcall prefix-p exit events)))
                              exits)))
                (if all '("C-v" "M-v" "C-M-v" "C-M-S-v") '("C-v" "M-v")))))

(defun keymap-popup--paging-hint (exit-key)
  "The paging keys a footer names: the first left for each direction."
  (let ((keys (keymap-popup--paging-keys exit-key t)))
    (delq nil (list (seq-find (lambda (k) (member k '("C-v" "C-M-v"))) keys)
                    (seq-find (lambda (k) (member k '("M-v" "C-M-S-v"))) keys)))))

(defun keymap-popup--core-overrides (exit-key)
  "Return alist of core overrides for EXIT-KEY and prefix toggle.
The exit key and Escape are bound to `ignore'; the keep-pred exits on the
key itself, so the binding only needs to exist and do nothing."
  (append (mapcar (lambda (key) (cons key #'ignore)) (keymap-popup--exit-keys exit-key))
          '(("<escape>" . ignore) ("C-u" . keymap-popup--prefix-argument))
          (mapcar (lambda (key)
                    (cons key (if (member key '("C-v" "C-M-v")) #'keymap-popup-next-page
                                #'keymap-popup-previous-page)))
                  (keymap-popup--paging-keys exit-key t))))

(provide 'keymap-popup-keys)
;;; keymap-popup-keys.el ends here
