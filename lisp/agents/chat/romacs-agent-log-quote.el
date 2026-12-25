;;; romacs-agent-log-quote.el --- Messages between sessions, quoted in a chat  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A chat quotes what another session wrote to it
;; (romacs-agent-log-rounds.el) and what it sent one
;; (romacs-agent-log-blocks.el) alike: the first lines as they read, dim,
;; not the agent's words.  A quote with links keeps its Markdown, so it is
;; drawn anew when links are shown as written or as they read.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'romacs-agent-log-core)
(require 'romacs-markdown)
(require 'romacs-markdown-links)
(require 'romacs-truncate)

(define-obsolete-variable-alias 'romacs-agent-log-rounds-other-lines 'romacs-agent-log-quote-lines "0.4.0")
(defcustom romacs-agent-log-quote-lines 4
  "How many lines of a message between sessions show; RET shows all."
  :type 'natnum
  :group 'romacs-agent)

(defconst romacs-agent-log-quote--width 280
  "Columns of each line of a quote that show, where a long line wraps.")

(defconst romacs-agent-log-quote--read 4096
  "How many characters of a message are read for its quote.")

(defconst romacs-agent-log-quote--defined 65536
  "How many characters at a message's end are read for what its quote's
links name: definitions stand there, whatever is between.")

(defun romacs-agent-log-quote--labels (start)
  "What the links in START, a message's, may name, written [so]."
  (let ((labels nil) (at 0))
    (while (string-match "\\[\\([^][\n]+\\)\\]\\(?:[^(:]\\|\\'\\)" start at)
      (push (match-string 1 start) labels)
      (setq at (match-end 1)))
    (delete-dups labels)))

(defun romacs-agent-log-quote--definitions (text start)
  "The definitions at TEXT's end of what the links in START, its first
part, name; nil for none."
  (when-let* (((> (length text) (length start))) (labels (romacs-agent-log-quote--labels start)))
    (let ((wanted (concat "^ \\{0,3\\}\\[" (regexp-opt labels t) "\\]:[ \t]*\n?.+"))
          (case-fold-search t) (found nil)
          (at (max (length start) (- (length text) romacs-agent-log-quote--defined))))
      (while (string-match wanted text at)
        (push (match-string 0 text) found)
        (setq at (match-end 0)))
      (and found (string-join (nreverse found) "\n")))))

(defun romacs-agent-log-quote--plain (text links)
  "The first part of TEXT as it reads, one document: a span or a fence
across its lines.  With LINKS, what those in it lead to is known."
  (let ((start (substring text 0 (min (length text) romacs-agent-log-quote--read))))
    (if links (romacs-markdown-plain-string-with-links start (romacs-agent-log-quote--definitions text start))
      (romacs-markdown-plain-string start))))

(defun romacs-agent-log-quote-body (text)
  "TEXT without the blank ends a quote could show: the last one of a long
message is not read."
  (if (<= (length text) romacs-agent-log-quote--defined) (string-trim text)
    (let ((start (or (string-match-p "[^ \t\n\r]" text) 0)))
      (if (zerop start) text (substring text start)))))

(defun romacs-agent-log-quote (text &optional depth indent)
  "Quote the first nonempty lines of TEXT, a message, each after INDENT.
A cut quote shows how to open the full message when the view supports it.
DEPTH is the subagent nesting depth (default 0) to draw it anew at."
  (let* ((body (romacs-agent-log-quote-body text))
         (links (or (string-search "[" body) (string-search "<" body)))
         ;; A thematic break says nothing in a preview of a few lines.
         (lines (seq-remove (lambda (line) (string-match-p "\\`\\([-*_]\\)\\(?:[ \t]*\\1\\)\\{2,\\}\\'" line))
                            (split-string (romacs-agent-log-quote--plain body links) "\n" t "[ \t]*")))
         (shown (seq-take lines romacs-agent-log-quote-lines))
         ;; How many lines it leaves out, when all of it was read.
         (more (and (<= (length body) romacs-agent-log-quote--read) (- (length lines) (length shown))))
         (cut (or (not more) (> more 0) (seq-some (lambda (line) (> (string-width line) romacs-agent-log-quote--width)) shown)))
         (quote (concat (mapconcat (lambda (line) (concat indent (romacs-truncate line romacs-agent-log-quote--width))) shown "\n")
                        (and cut (concat "\n" indent (romacs-agent-log--omission more))))))
    (add-face-text-property 0 (length quote) 'romacs-agent-log-other t quote)
    (if links
        (propertize quote 'romacs-agent-log-quoted (list body romacs-markdown-link-descriptive (or depth 0) indent))
      quote)))

(defconst romacs-agent-log-quote--owned
  '(face invisible display fontified composition romacs-block romacs-agent-decor
         romacs-agent-log-quoted romacs-markdown-link-target
         romacs-agent-log-entry romacs-agent-log-round
         read-only front-sticky rear-nonsticky keymap)
  "Properties owned by a rendered quote.")

(defun romacs-agent-log-quote--replace (beg end fresh)
  "Replace BEG..END with FRESH via diff so point and markers stay in place."
  (romacs-agent-log--writing
    (let ((inhibit-quit t))
      (replace-region-contents beg end fresh)
      (let ((at 0))
        (while (< at (length fresh))
          (let ((next (next-property-change at fresh (length fresh))))
            (set-text-properties (+ beg at) (+ beg next) (text-properties-at at fresh))
            (setq at next)))))))

(defun romacs-agent-log-quote--again (at end)
  "The quote AT..END as links show now, with what the transcript marks there."
  (pcase-let* ((`(,body ,_ ,depth ,indent) (get-text-property at 'romacs-agent-log-quoted))
               ;; Its last character: always its own words, never a
               ;; subagent's bar, which holds less.
               (outer (cl-loop for (k v) on (text-properties-at (1- end)) by #'cddr
                               unless (memq k romacs-agent-log-quote--owned)
                               append (list k v)))
               (dimmed (or (plist-get outer 'romacs-agent-log-dimmed)
                           (get-text-property at 'romacs-agent-log-dimmed)))
               (fresh (romacs-agent-log-quote body depth indent)))
    (cl-remf outer 'romacs-agent-log-dimmed)
    (add-text-properties 0 (length fresh) outer fresh)
    (setq fresh (romacs-agent-log--indent fresh depth))
    (when dimmed
      (add-face-text-property 0 (length fresh) 'romacs-agent-log-note nil fresh)
      (put-text-property 0 (length fresh) 'romacs-agent-log-dimmed t fresh))
    (romacs-agent-log--sealed (romacs-agent-log--shared-faces fresh))))

(defun romacs-agent-log-quote-refresh ()
  "Draw this chat's quotes anew after link display changes."
  (when romacs-agent-log--end
    (save-restriction
      (widen)
      (let ((at (point-min)))
        (while (and (< at romacs-agent-log--end)
                    (setq at (text-property-not-all at romacs-agent-log--end 'romacs-agent-log-quoted nil)))
          (let ((end (next-single-property-change at 'romacs-agent-log-quoted nil romacs-agent-log--end)))
            (unless (eq (nth 1 (get-text-property at 'romacs-agent-log-quoted)) romacs-markdown-link-descriptive)
              (let ((fresh (romacs-agent-log-quote--again at end)))
                (romacs-agent-log-quote--replace at end fresh)
                (setq end (+ at (length fresh)))))
            (setq at end)))))))

(provide 'romacs-agent-log-quote)
;;; romacs-agent-log-quote.el ends here
