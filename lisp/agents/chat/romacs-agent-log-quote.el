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
(require 'romacs-ui-card)

(define-obsolete-variable-alias 'romacs-agent-log-rounds-other-lines 'romacs-agent-log-quote-lines "0.4.0")
(defcustom romacs-agent-log-quote-lines 4
  "How many lines of a message between sessions show; RET shows all."
  :type 'natnum
  :group 'romacs-agent)

(defconst romacs-agent-log-quote--width 280
  "Columns of a quote's line that show, where a long line wraps.")

(defconst romacs-agent-log-quote--read 4096
  "How many characters of a message are read for its quote.")

(defconst romacs-agent-log-quote--cut " <"
  "What follows a message cut for its quote as it is parsed: nothing a link
or its definition may end in or lead to.  One the cut runs through is
then none, as what it leads to is not all there.")

(defun romacs-agent-log-quote--start (text)
  "What of TEXT is read for its quote: all, or its start, cut at a space
when one is near."
  (if (<= (length text) romacs-agent-log-quote--read) text
    (let* ((end romacs-agent-log-quote--read)
           (space (string-match-p "[ \t\n][^ \t\n]*\\'" (substring text (- end 256) end))))
      (concat (substring text 0 (if space (+ (- end 256) space) end)) romacs-agent-log-quote--cut))))

(defun romacs-agent-log-quote--plain (text links)
  "The first part of TEXT as it reads, one document: a span or a fence
across its lines.  With LINKS, what those in it lead to is known, if that
part says so itself."
  (let ((start (romacs-agent-log-quote--start text)))
    (string-remove-suffix romacs-agent-log-quote--cut
                          (if links (romacs-markdown-plain-string-with-links start) (romacs-markdown-plain-string start)))))

(defun romacs-agent-log-quote-body (text)
  "TEXT without the blank ends a quote could show: the last one of a long
message is not read."
  (if (<= (length text) romacs-agent-log-quote--read) (string-trim text)
    (let ((start (or (string-match-p "[^ \t\n\r]" text) 0)))
      (if (zerop start) text (substring text start)))))

(defun romacs-agent-log-quote--shown (lines)
  "The first of LINES, as many as a quote shows, and whether the last ends
short of its line: (SHOWN . SHORT).  Only that one does, after a word."
  (let ((shown nil) (short nil) (left romacs-agent-log-quote-lines))
    (while (and lines (not short) (>= (cl-decf left) 0))
      (let* ((line (pop lines)) (fits (romacs-truncate-words line romacs-agent-log-quote--width)))
        (setq short (not (equal fits line)))
        (push fits shown)))
    (cons (nreverse shown) short)))

(defun romacs-agent-log-quote-first-line (text)
  "The first line of TEXT, a message, that says something, as it reads."
  (let ((body (romacs-agent-log-quote-body text)))
    (substring-no-properties (or (car (split-string (romacs-agent-log-quote--plain body nil) "\n" t "[ \t]*")) ""))))

(defun romacs-agent-log-quote (text &optional depth indent)
  "Quote the first nonempty lines of TEXT, a message, each after INDENT.
A cut quote shows how to open the full message when the view supports it.
DEPTH is the subagent nesting depth (default 0) to draw it anew at."
  (pcase-let* ((body (romacs-agent-log-quote-body text))
               (links (or (string-search "[" body) (string-search "<" body)))
               ;; A thematic break says nothing in a preview of a few lines.
               (lines (seq-remove (lambda (line) (string-match-p "\\`\\([-*_]\\)\\(?:[ \t]*\\1\\)\\{2,\\}\\'" line))
                                  (split-string (romacs-agent-log-quote--plain body links) "\n" t "[ \t]*")))
               (`(,shown . ,short) (romacs-agent-log-quote--shown lines))
               ;; How many lines it leaves out, when that is known.
               (more (and (not short) (<= (length body) romacs-agent-log-quote--read) (- (length lines) (length shown))))
               (quote (concat (mapconcat (lambda (line) (concat indent line)) shown "\n")
                              (unless (eql more 0) (concat "\n" indent (romacs-agent-log--omission more))))))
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
               ;; The box it is on, a card's, which the line's end has alone.
               (box (get-text-property end 'romacs-block))
               (fresh (romacs-agent-log-quote body depth indent)))
    (when box (setq fresh (romacs-ui-on-block fresh box)))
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
