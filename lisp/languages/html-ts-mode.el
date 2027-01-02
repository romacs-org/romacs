;;; html-ts-mode.el --- tree-sitter support for HTML  -*- lexical-binding: t; -*-

;; Copyright (C) 2023-2026 Free Software Foundation, Inc.

;; Author     : Theodor Thornhill <theo@thornhill.no>
;; Maintainer : Theodor Thornhill <theo@thornhill.no>
;; Created    : January 2023
;; Keywords   : html languages tree-sitter

;; This file is part of Romacs.

;; Romacs is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; Romacs is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with Romacs.  If not, see <https://www.gnu.org/licenses/>.

;;; Tree-sitter language versions
;;
;; html-ts-mode has been tested with the following grammars and version:
;; - tree-sitter-html: v0.23.2-1-gd9219ad
;;
;; We try our best to make builtin modes work with latest grammar
;; versions, so a more recent grammar has a good chance to work too.
;; Send us a bug report if it doesn't.

;;; Commentary:
;;

;;; Code:

(require 'treesit)
(require 'sgml-mode)

(declare-function treesit-parser-create "treesit.c")
(declare-function treesit-node-type "treesit.c")
(declare-function treesit-search-subtree "treesit.c")

(add-to-list
 'treesit-language-source-alist
 '(html "https://github.com/tree-sitter/tree-sitter-html"
        :commit "d9219ada6e1a2c8f0ab0304a8bd9ca4285ae0468")
 t)

(define-obsolete-variable-alias 'html-ts-mode-indent-offset
  'html-ts-indent-offset "31")
(defcustom html-ts-indent-offset 2
  "Number of spaces for each indentation step in `html-ts-mode'."
  :version "29.1"
  :type 'integer
  :safe 'integerp
  :group 'html)

(defun html-ts-mode--next-preformatted (from limit &optional error-node)
  "Find the next whitespace-sensitive body between FROM and LIMIT.
With ERROR-NODE, only consider unclosed tags directly under that node."
  (save-restriction
    (widen)
    (save-excursion
      (save-match-data
        (goto-char from)
        (let ((case-fold-search t)
              (regexp (concat "<" (regexp-opt sgml-whitespace-sensitive-tags)
                              "[ \t\r\n>]"))
              body)
          (while (and (not body) (re-search-forward regexp limit t))
            ;; Check candidates against the HTML tree to exclude comments,
            ;; attribute values and embedded source.
            (let* ((node (treesit-node-at (match-beginning 0) treesit-primary-parser))
                   (tag (treesit-node-parent node))
                   (parent (treesit-node-parent tag)))
              (when (and (equal (treesit-node-type tag) "start_tag")
                         (or (not error-node) (treesit-node-eq parent error-node)))
                (let ((last (treesit-node-child parent -1)))
                  (setq body (cons (treesit-node-end tag)
                                   (if (equal (treesit-node-type last) "end_tag")
                                       (treesit-node-start last)
                                     (treesit-node-end parent))))))))
          body)))))

(defun html-ts-mode--indent-region (beg end)
  "Indent BEG to END, advancing through preformatted bodies once.
Only the next body needs markers as earlier batches change indentation."
  (let ((body (html-ts-mode--next-preformatted (point-min) end))
        (indent treesit-indent-function))
    (if (not body)
        (treesit-indent-region beg end)
      (let* ((start (copy-marker (car body)))
             (stop (copy-marker (cdr body)))
             (limit (copy-marker end t))
             (treesit-indent-function
              (lambda (node parent bol)
                (while (and body (> bol stop))
                  (setq body (html-ts-mode--next-preformatted stop limit))
                  (when body
                    (move-marker start (car body))
                    (move-marker stop (cdr body))))
                (if (and body (<= start bol))
                    (cons nil nil)
                  (funcall indent node parent bol)))))
        (unwind-protect (treesit-indent-region beg end)
          (dolist (marker (list start stop limit))
            (move-marker marker nil)))))))

(defvar-local html-ts-mode--unclosed-body nil
  "Last error span searched for an unclosed tag and its body start, if any.")

(defun html-ts-mode--unclosed-start (node)
  "Find the first sensitive body directly under error NODE.
Electric indentation asks about both sides of a newline.  Keep only
positions, so an edit cannot leave a previous parse tree pinned."
  (let* ((beg (treesit-node-start node))
         (end (treesit-node-end node))
         (key (list (buffer-chars-modified-tick) treesit-primary-parser
                    beg end
                    (regexp-opt sgml-whitespace-sensitive-tags))))
    (unless (equal key (car html-ts-mode--unclosed-body))
      (setq html-ts-mode--unclosed-body
            (cons key (car (html-ts-mode--next-preformatted beg end node)))))
    (cdr html-ts-mode--unclosed-body)))

(defun html-ts-mode--preformatted-p (pos)
  "Whether POS lies in whitespace-sensitive HTML content."
  (save-restriction
    (widen)
    (treesit-parent-until
     (treesit-node-at pos treesit-primary-parser)
     (lambda (node)
       (pcase (treesit-node-type node)
         ("element"
          (let ((tag (treesit-node-child node 0))
                (end (treesit-node-child node -1)))
            (and (equal (treesit-node-type tag) "start_tag")
                 (<= (treesit-node-end tag) pos)
                 (or (not (equal (treesit-node-type end) "end_tag"))
                     (<= pos (treesit-node-start end)))
                 (assoc-string (treesit-node-text (treesit-node-child tag 0 t) t)
                               sgml-whitespace-sensitive-tags t))))
         ;; With an unclosed tag the parser may leave its body as siblings.
         ("ERROR"
          (let ((start (html-ts-mode--unclosed-start node)))
            (and start (<= start pos))))))
     t)))

(defun html-ts-mode--indent-line ()
  "Leave preformatted lines alone."
  (let* ((indent treesit-indent-function)
         (treesit-indent-function
          (lambda (node parent bol)
            (if (html-ts-mode--preformatted-p bol)
                (cons nil nil)
              (funcall indent node parent bol)))))
    (treesit-indent)))

(defun html-ts-mode--electric-indent (char)
  "Keep electric indentation from stripping spaces before a newline."
  (when (and (eq char ?\n)
             (memq (char-before (1- (point))) '(?\s ?\t))
             (html-ts-mode--preformatted-p (1- (point))))
    'no-indent))

(defun html-ts-mode--setup ()
  "Set up tree-sitter with HTML-aware line and region indentation."
  (treesit-major-mode-setup)
  (setq-local indent-region-function #'html-ts-mode--indent-region)
  (setq-local indent-line-function #'html-ts-mode--indent-line))

(defvar html-ts-mode--indent-rules
  `((html
     ((parent-is "fragment") column-0 0)
     ((node-is "/>") parent-bol 0)
     ((node-is ">") parent-bol 0)
     ((node-is "end_tag") parent-bol 0)
     ((parent-is "comment") prev-adaptive-prefix 0)
     ((parent-is "element") parent-bol html-ts-indent-offset)
     ((parent-is "script_element") parent-bol html-ts-indent-offset)
     ((parent-is "style_element") parent-bol html-ts-indent-offset)
     ((parent-is "start_tag") parent-bol html-ts-indent-offset)
     ((parent-is "self_closing_tag") parent-bol html-ts-indent-offset)))
  "Tree-sitter indent rules.")

(defvar html-ts-mode--font-lock-settings
  (treesit-font-lock-rules
   :language 'html
   :override t
   :feature 'comment
   `((comment) @font-lock-comment-face)
   :language 'html
   :override t
   :feature 'keyword
   `("doctype" @font-lock-keyword-face)
   :language 'html
   :override t
   :feature 'definition
   `((tag_name) @font-lock-function-name-face)
   :language 'html
   :override t
   :feature 'string
   `((quoted_attribute_value) @font-lock-string-face)
   :language 'html
   :override t
   :feature 'property
   `((attribute_name) @font-lock-variable-name-face))
  "Tree-sitter font-lock settings for `html-ts-mode'.")

(defvar html-ts-mode--treesit-things-settings
  `((html
     (sexp (not (or (and named
                         ,(rx bos (or "document" "tag_name") eos))
                    (and anonymous
                         ,(rx (or "<!" "<" ">" "</"))))))
     (list ,(rx (or "doctype"
                    ;; Also match script_element and style_element
                    "element"
                    ;; HTML comments have the element syntax
                    "comment")))
     (sentence ,(rx (and bos (or "tag_name" "attribute") eos)))
     (text ,(regexp-opt '("comment" "text")))))
  "Settings for `treesit-thing-settings'.")

(defvar html-ts-mode--treesit-font-lock-feature-list
  '((comment keyword definition)
    (property string)
    () ())
  "Settings for `treesit-font-lock-feature-list'.")

(defvar html-ts-mode--treesit-simple-imenu-settings
  '((nil "element" nil nil))
  "Settings for `treesit-simple-imenu'.")

(defvar html-ts-mode--treesit-defun-type-regexp
  "element"
  "Settings for `treesit-defun-type-regexp'.")

(defun html-ts-mode--defun-name (node)
  "Return the defun name of NODE.
Return nil if there is no name or if NODE is not a defun node."
  (when (string-match-p "element" (treesit-node-type node))
    (treesit-node-text
     (treesit-search-subtree node "\\`tag_name\\'" nil nil 2)
     t)))

(declare-function treesit-node-end "treesit.c")
(declare-function treesit-node-start "treesit.c")

(defun html-ts-mode--outline-predicate (node)
  "Limit outlines to multi-line elements."
  (when (string-match-p "element" (treesit-node-type node))
    (< (save-excursion
         (goto-char (treesit-node-start node))
         (pos-bol))
       (save-excursion
         (goto-char (treesit-node-end node))
         (skip-chars-backward " \t\n")
         (pos-bol)))))

(defun html-ts-mode--show-paren-data ()
  ;; Exclude unbalanced tags when the closing tag is missing.
  (let ((default (treesit-show-paren-data)))
    (when (= (length default) 4)
      (let ((pos1 (min (nth 0 default) (nth 2 default)))
            (pos2 (max (nth 0 default) (nth 2 default))))
        (when (and (equal (treesit-node-type
                           (treesit-node-at pos1))
                          "<")
                   (not (equal (treesit-node-type
                                (treesit-node-at pos2))
                               "</")))
          (setq default nil))))
    default))

;;;###autoload
(define-derived-mode html-ts-mode html-mode "HTML"
  "Major mode for editing Html, powered by tree-sitter."
  :group 'html

  (when (treesit-ready-p nil)
    (unless (treesit-ensure-installed 'html)
      (error "Tree-sitter for HTML isn't available"))

    (setq treesit-primary-parser (treesit-parser-create 'html))

    ;; Indent.
    (add-hook 'electric-indent-functions #'html-ts-mode--electric-indent nil t)
    (setq-local treesit-simple-indent-rules html-ts-mode--indent-rules)

    ;; Navigation.
    (setq-local treesit-defun-type-regexp html-ts-mode--treesit-defun-type-regexp)

    (setq-local treesit-defun-name-function #'html-ts-mode--defun-name)

    (setq-local treesit-thing-settings html-ts-mode--treesit-things-settings)

    ;; Font-lock.
    (setq-local treesit-font-lock-settings html-ts-mode--font-lock-settings)
    (setq-local treesit-font-lock-feature-list html-ts-mode--treesit-font-lock-feature-list)

    ;; Imenu.
    (setq-local treesit-simple-imenu-settings html-ts-mode--treesit-simple-imenu-settings)

    ;; Outline minor mode.
    (setq-local treesit-outline-predicate #'html-ts-mode--outline-predicate)
    ;; `html-ts-mode' inherits from `html-mode' that sets
    ;; regexp-based outline variables.  So need to restore
    ;; the default values of outline variables to be able
    ;; to use `treesit-outline-predicate' above.
    (kill-local-variable 'outline-regexp)
    (kill-local-variable 'outline-heading-end-regexp)
    (kill-local-variable 'outline-level)

    (html-ts-mode--setup)

    (setq-local show-paren-data-function #'html-ts-mode--show-paren-data)))

(derived-mode-add-parents 'html-ts-mode '(html-mode))

;; No `auto-mode-alist' associations are defined here
;; to give preference to `mhtml-ts-mode'.

(provide 'html-ts-mode)

;;; html-ts-mode.el ends here
