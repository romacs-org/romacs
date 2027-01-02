;;; romacs-browser-keys.el --- Emacs keys as a page's key presses  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Emacs `kbd' input events encoded as Chrome DevTools Protocol key
;; presses, backed by `romacs-browser-encode-key' in
;; crates/romacs-vm/src/browser_keys.rs.

;;; Code:

(declare-function romacs-browser-encode-key "prims/browser.rs" (event))

(defun romacs-browser-keys (text)
  "The events of TEXT, keys in `kbd' notation, or a `user-error'."
  (let ((keys (condition-case nil (key-parse text) (error nil))))
    (if (and keys (> (length keys) 0)) (append keys nil) (user-error "Not keys in `kbd' notation: %s" text))))

(defun romacs-browser-key-press (event)
  "EVENT, a key, as a page's key press, as browser_keys.rs presses it:
\(KEY CODE TEXT MODIFIERS), KEY the page's name of it, CODE its Windows
key code, TEXT what it types or nil, MODIFIERS DevTools' bits (1 Alt for
Meta, 2 Control, 8 Shift); or a `user-error' for a key pages lack."
  (or (condition-case nil
          (romacs-browser-encode-key event)
        (error (user-error "Pages have no key %s" (single-key-description event))))
      (user-error "Pages have no key %s: it stays Romacs's" (single-key-description event))))

(defun romacs-browser-key-presses (text)
  "The key presses TEXT, keys in `kbd' notation, makes."
  (mapcar #'romacs-browser-key-press (romacs-browser-keys text)))

(provide 'romacs-browser-keys)
;;; romacs-browser-keys.el ends here
