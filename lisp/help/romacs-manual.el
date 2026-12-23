;;; romacs-manual.el --- The Romacs manual, for people and agents  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; One manual, etc/manual.org, read two ways: `romacs-manual' shows it,
;; and `romacs-manual-answer' gives an agent the sections on a topic (the
;; MCP tool romacs_help).  The text names commands and options in ~tildes~
;; and never their keys: `romacs-manual--with-keys' adds the key each
;; command has now.  help.el, which binds the commands, autoloads them.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-key-hint)

(defvar org-hide-emphasis-markers)
(declare-function evil-local-mode "evil-core" (&optional arg))
(declare-function org-fold-show-all "org-fold" (&optional types))

(defconst romacs-manual--symbol "~\\([^~ \t\n]+\\)~"
  "A command or option as the manual names it.")

(defconst romacs-manual--common-words
  '("about" "an" "and" "are" "at" "be" "can" "do" "does" "for" "from" "how"
    "if" "in" "is" "it" "my" "of" "on" "or" "romacs" "the" "to" "use" "we"
    "what" "when" "where" "with" "work" "you")
  "Words of a question that say nothing of its topic.")

;;;; Sections: pure text

(defun romacs-manual--sections (text)
  "The sections of Org TEXT, each (TITLE . BODY), in order.
A section ends where the next heading starts, at any level."
  (cl-loop for part in (cdr (split-string (concat "\n" text) "\n\\*+ "))
           for end = (or (string-search "\n" part) (length part))
           collect (cons (substring part 0 end) (string-trim (substring part end)))))

(defun romacs-manual--words (query)
  "The words of QUERY that name a topic, each a regexp for a word like it.
A word is known by its first six letters, without a plural s, so
\"configuration\" finds \"configure\"."
  (cl-loop for word in (split-string (downcase query) "[^[:alnum:]-]+" t)
           unless (or (< (length word) 2) (member word romacs-manual--common-words))
           collect (concat "\\(?:\\`\\|[^[:alnum:]]\\)"
                           (regexp-quote (truncate-string-to-width
                                          (if (> (length word) 3) (string-remove-suffix "s" word) word)
                                          6)))))

(defun romacs-manual--score (words section)
  "How well SECTION covers WORDS: 3 for each in its title, else 1 or 2 for
each its body has once or more often."
  (let ((title (downcase (car section))) (body (downcase (cdr section))))
    (cl-loop for word in words
             sum (cond ((string-match-p word title) 3)
                       (t (min 2 (1- (length (split-string body word)))))))))

(defun romacs-manual--matches (query sections)
  "The SECTIONS that best answer QUERY, best first, three at most."
  (let* ((words (romacs-manual--words query))
         (scored (cl-loop for section in sections
                          for score = (romacs-manual--score words section)
                          when (> score 0) collect (cons score section)))
         (sorted (sort scored (lambda (a b) (> (car a) (car b)))))
         (best (or (caar sorted) 0)))
    (cl-loop for (score . section) in (take 3 sorted)
             when (>= (* 2 score) best) collect section)))

;;;; What the machine adds

(defun romacs-manual--text (&optional file)
  "The manual as it is written, or etc/FILE."
  (with-temp-buffer
    (insert-file-contents (expand-file-name (or file "manual.org") data-directory))
    (buffer-string)))

(defun romacs-manual--by-name (name)
  "What the reader types to run command NAME by its name."
  (concat (key-description (romacs-key-hint-key 'execute-extended-command)) " " name))

(defun romacs-manual--command (name)
  "How the reader runs command NAME: its key, or by name."
  (if-let* ((key (romacs-key-hint-key (intern name))))
      (format "=%s= (~%s~)" (key-description key) name)
    (format "=%s=" (romacs-manual--by-name name))))

(defun romacs-manual--in-plain-buffer (function)
  "Call FUNCTION where keys are those of a plain buffer.
They are the reader's editing style's, whichever buffer is current."
  (with-temp-buffer
    (when (bound-and-true-p evil-mode) (evil-local-mode 1))
    (funcall function)))

(defun romacs-manual--with-keys (text)
  "TEXT with each command it names shown with the key that runs it."
  (romacs-manual--in-plain-buffer
   (lambda ()
     (replace-regexp-in-string
      romacs-manual--symbol
      (lambda (match)
        (let ((name (substring match 1 -1)))
          (if (commandp (intern-soft name)) (romacs-manual--command name) match)))
      text t t))))

(defun romacs-manual--fact (name)
  "One line on the command or option NAME.
An option's value is given only when it is an atom: a list may hold
account names."
  (let ((symbol (intern-soft name)))
    (cond ((commandp symbol)
           (format "%s: %s" name (car (split-string (or (documentation symbol) "") "\n"))))
          ((and symbol (custom-variable-p symbol) (boundp symbol))
           (let ((value (symbol-value symbol)))
             (format "%s = %s" name (if (atom value) (prin1-to-string value) "(a list)"))))
          (t (format "%s: not loaded yet" name)))))

(defun romacs-manual--facts (text)
  "A line for each command and option that TEXT names."
  (let ((start 0) names)
    (while (string-match romacs-manual--symbol text start)
      (setq start (match-end 0))
      (push (match-string 1 text) names))
    (mapcar #'romacs-manual--fact (seq-uniq (nreverse names)))))

(defun romacs-manual--section-text (section)
  "SECTION as an agent reads it: its prose, then what it names, as of now."
  (string-join (cons (format "* %s\n%s" (car section) (romacs-manual--with-keys (cdr section)))
                     (romacs-manual--facts (cdr section)))
               "\n"))

(defun romacs-manual-answer (query)
  "The manual's sections on QUERY as text, with current keys and options.
When none matches, say so and list the manual's sections."
  (let* ((sections (romacs-manual--sections (romacs-manual--text)))
         (found (romacs-manual--matches query sections)))
    (if found
        (mapconcat #'romacs-manual--section-text found "\n\n")
      (format "Nothing on %S in the manual. For a Lisp function ask romacs_dev_guide. Its sections: %s."
              query (mapconcat #'car sections ", ")))))

;;;; Reading it

(defun romacs-manual--fill ()
  "Fill the current buffer with the manual, read-only in Org."
  (let ((inhibit-read-only t))
    (erase-buffer)
    (insert (romacs-manual--with-keys (romacs-manual--text))))
  ;; Before the mode's hooks: Flyspell leaves a read-only buffer alone.
  (setq buffer-read-only t)
  (org-mode)
  (setq-local org-hide-emphasis-markers t)
  (font-lock-flush)
  (org-fold-show-all)
  (set-buffer-modified-p nil)
  (view-mode 1))

(defun romacs-manual (&optional section)
  "Read the Romacs manual, at the heading SECTION when given.
Each command is shown with the key that runs it now."
  (interactive)
  (pop-to-buffer (get-buffer-create "*Romacs manual*"))
  (romacs-manual--fill)
  (goto-char (point-min))
  (when (and section
             (re-search-forward (format "^\\*+ %s$" (regexp-quote section)) nil t))
    (forward-line 0)
    (recenter 0)))

(provide 'romacs-manual)
;;; romacs-manual.el ends here
