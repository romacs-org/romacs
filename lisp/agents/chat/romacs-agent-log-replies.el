;;; romacs-agent-log-replies.el --- Which words of a turn stay on the page  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later AND MIT
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;; The rule is T3 Code's, packages/shared/src/turnFoldReplies.ts and
;; orchestrationV2Timeline.ts, under this licence:
;;
;; MIT License
;;
;; Copyright (c) 2026 T3 Tools Inc.
;;
;; Permission is hereby granted, free of charge, to any person obtaining a copy
;; of this software and associated documentation files (the "Software"), to deal
;; in the Software without restriction, including without limitation the rights
;; to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
;; copies of the Software, and to permit persons to whom the Software is
;; furnished to do so, subject to the following conditions:
;;
;; The above copyright notice and this permission notice shall be included in all
;; copies or substantial portions of the Software.
;;
;; THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
;; IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
;; FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
;; AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
;; LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
;; OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
;; SOFTWARE.

;;; Commentary:
;; An agent says a sentence before nearly every call, and most harnesses do
;; not mark which of its words are for the user.  This says which stay when
;; the turn's work folds.  When in doubt they stay.
;;
;; A turn is a list of entries, the first first:
;;
;;   (says ID TEXT . COMMENTARY)  words, COMMENTARY when their harness marks
;;                                them as said between calls
;;   (asks)                       the user wrote while the turn went on
;;   (wakes)                      another session reported to it
;;   (waits)                      a question or a plan, the user's to answer
;;   (work)                       a call
;;   (thinks)                     a thought or a note, which stands between nothing

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)

(defconst romacs-agent-log-replies--long 480
  "The characters past which words are no sentence between two calls.")

(defconst romacs-agent-log-replies-read 600
  "The characters of an entry's TEXT this reads: all it asks is said by them.")

(defconst romacs-agent-log-replies--rich "^#\\{1,6\\}[ \t]+[^ \t\n]\\|^```\\|^|.+|[ \t]*$"
  "A heading, fenced code or a table.")

(defconst romacs-agent-log-replies--item "^[ \t]*\\(?:[-*+]\\|[0-9]+\\.\\)[ \t]+[^ \t\n]"
  "A list's item.")

(defconst romacs-agent-log-replies--narrates
  (let ((verbs '("check" "read" "look" "inspect" "run" "search" "edit" "update" "fix" "test" "verify" "start" "open"
                 "create" "write" "build" "investigate" "fetch" "pull" "push" "commit" "wait" "watch" "review" "compare"
                 "trace" "find" "grep" "scan" "query" "continue" "proceed" "try" "clean" "kill" "stop"))
        (doing '("checking" "reading" "looking" "inspecting" "running" "searching" "editing" "updating" "fixing" "testing"
                 "verifying" "starting" "opening" "creating" "writing" "building" "investigating" "fetching" "pulling"
                 "pushing" "committing" "waiting" "watching" "reviewing" "comparing" "tracing" "finding" "grepping"
                 "scanning" "querying" "continuing" "proceeding" "trying" "cleaning" "killing" "stopping")))
    (concat "\\`\\(?:now \\)?\\(?:let me"
            "\\|i\\(?:['’]ll\\| will\\| am\\|['’]m\\) \\(?:now \\|going to \\)?" (regexp-opt verbs)
            "\\|i\\(?:['’]m\\| am\\) \\(?:now \\|still \\|currently \\)?" (regexp-opt doing) "\\)\\b"))
  "How a sentence that says what the agent does next begins, in English.")

(defconst romacs-agent-log-replies--answers
  (concat "\\`\\(?:now \\)?let me[ \t\n]+\\(?:just \\|briefly \\)?\\(?:take a \\(?:moment\\|second\\) to \\)?"
          "\\(?:know\\|be \\(?:clear\\|honest\\|direct\\|upfront\\|explicit\\)"
          "\\|summari[sz]e\\|explain\\|clarify\\|recap\\|answer\\|restate\\|reiterate\\)\\b")
  "How an answer begins that reads as such a sentence.")

(defun romacs-agent-log-replies--narration-p (text)
  "Whether TEXT, trimmed, is a short English sentence of what is done next.
Words of any other language are never known for one."
  (let ((case-fold-search t))
    (and (< (length text) 320)
         (not (string-search "\n\n" text))
         (not (string-match-p romacs-agent-log-replies--rich text))
         (not (string-match-p romacs-agent-log-replies--item text))
         (string-match-p romacs-agent-log-replies--narrates text)
         (not (string-match-p romacs-agent-log-replies--answers text)))))

(defun romacs-agent-log-replies--thin-p (text)
  "Whether TEXT, trimmed, is a short sign-off."
  (and (<= (length text) 260)
       (not (string-match-p romacs-agent-log-replies--rich text))
       (let ((first (string-match romacs-agent-log-replies--item text)))
         (not (and first (string-match-p romacs-agent-log-replies--item text (match-end 0)))))))

(defun romacs-agent-log-replies--text (says)
  "The words of SAYS, trimmed."
  (string-trim (nth 2 says)))

(defun romacs-agent-log-replies--commentary-p (says)
  "Whether the harness of SAYS marks it as said between calls."
  (nthcdr 3 says))

(defun romacs-agent-log-replies--substantive-p (says)
  "Whether SAYS is long enough for an answer, and reads as one."
  (let ((text (romacs-agent-log-replies--text says)))
    (and (>= (length text) 120) (not (romacs-agent-log-replies--narration-p text)))))

(defun romacs-agent-log-replies--before (before skip)
  "The words nearest in BEFORE, entries the last first, past thoughts and
what SKIP, a function, takes; nil when something else comes first."
  (let ((entry (seq-find (lambda (entry) (not (or (eq (car entry) 'thinks) (funcall skip entry)))) before)))
    (and (eq (car entry) 'says) entry)))

(defun romacs-agent-log-replies--waited-on (before)
  "The words in BEFORE that a question or a plan came of, its own call
between them."
  (let ((calls 0))
    (romacs-agent-log-replies--before before (lambda (entry) (and (eq (car entry) 'work) (<= (cl-incf calls) 1))))))

(defun romacs-agent-log-replies--answered (before)
  "The words in BEFORE that the user, who wrote after them, answered: any
that a question followed, else those that read as an answer."
  (let* ((waited nil)
         (says (romacs-agent-log-replies--before before (lambda (entry) (and (eq (car entry) 'waits) (setq waited t))))))
    (and says (or waited (romacs-agent-log-replies--substantive-p says)) says)))

(defun romacs-agent-log-replies--reported-on (before)
  "The words in BEFORE that stood as the answer when a session reported."
  (when-let* ((says (romacs-agent-log-replies--before before #'ignore)))
    (and (romacs-agent-log-replies--substantive-p says) says)))

(defun romacs-agent-log-replies--signed-off (last before)
  "The answer in BEFORE that LAST, a short sign-off, followed: with no call
between them, or a long one with one."
  (let* ((end (romacs-agent-log-replies--text last)) (calls 0)
         (says (and (romacs-agent-log-replies--thin-p end)
                    (romacs-agent-log-replies--before
                     before (lambda (entry)
                              (pcase (car entry)
                                ('wakes t)
                                ('says (< (length (romacs-agent-log-replies--text entry)) 180))
                                ('work (<= (cl-incf calls) 1)))))))
         (text (and says (romacs-agent-log-replies--text says))))
    (and text (>= (length text) (max (if (> calls 0) 400 0) (* 1.5 (length end))))
         (not (romacs-agent-log-replies--narration-p text))
         says)))

(defun romacs-agent-log-replies-kept (entries &optional over)
  "The IDs of the words among ENTRIES that stay on the page, the first first.
With OVER the turn is, and its last words are the answer; else they are
not among them unless another reason keeps them."
  (let ((kept (make-hash-table :test #'eq)) (before nil) (asked nil) (last nil))
    (cl-flet ((keep (says) (when (and says (not (romacs-agent-log-replies--commentary-p says))) (puthash (cadr says) t kept))))
      (dolist (entry entries)
        (pcase (car entry)
          ('says
           ;; What is said first after the user wrote answers them, however
           ;; its harness marks it.
           (when asked (puthash (cadr entry) t kept))
           (setq asked nil last (cons entry before))
           (when (> (length (romacs-agent-log-replies--text entry)) romacs-agent-log-replies--long) (keep entry)))
          ('waits (keep (romacs-agent-log-replies--waited-on before)))
          ('asks (setq asked t) (keep (romacs-agent-log-replies--answered before)))
          ('wakes (keep (romacs-agent-log-replies--reported-on before))))
        (push entry before))
      (when (and over last)
        (keep (romacs-agent-log-replies--signed-off (car last) (cdr last)))
        (puthash (cadar last) t kept)))
    (cl-loop for entry in entries when (and (eq (car entry) 'says) (gethash (cadr entry) kept)) collect (cadr entry))))

(provide 'romacs-agent-log-replies)
;;; romacs-agent-log-replies.el ends here
