;;; vc-git-change-parse.el --- What git diff is asked, and what it answers  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
;; Purity: core

;;; Commentary:
;; The arguments that compare two endpoints of a change, and the reading of
;; git's answers: the files changed, their states, and the file a patch is
;; of.  Text in, values out; vc-git-change.el and the other backend files
;; run git.  Whole patches stay in git's output buffer, which is scanned
;; there: only a patch's header lines come here.

;;; Code:

(require 'subr-x)
(require 'vc-git)

;;;; The files changed

(defconst vc-git--change-diff '("diff" "--no-ext-diff" "--no-color" "-M" "--src-prefix=a/" "--dst-prefix=b/")
  "The diff command every change runs, whatever the user's configuration.")

(defun vc-git--change-rank (endpoint)
  "How far from the commits ENDPOINT is: a revision 0, the index 1, the files 2."
  (pcase endpoint (:worktree 2) (:index 1) (_ 0)))

;; SMELL(signal): only a caller of ours can name two endpoints that git cannot compare.
(defun vc-git--change-args (base target)
  "The arguments after `vc-git--change-diff' comparing BASE with TARGET."
  (let* ((reverse (> (vc-git--change-rank base) (vc-git--change-rank target)))
         (from (or (if reverse target base) vc-git--empty-tree))
         (to (if reverse base target)))
    (append (and reverse '("-R" "--src-prefix=b/" "--dst-prefix=a/")) ; -R swaps them back.
            (pcase (cons from to)
              (`(:index . :worktree) nil)
              (`(,(pred stringp) . :worktree) (list from))
              (`(,(pred stringp) . :index) (list "--cached" from))
              (`(,(pred stringp) . ,(pred stringp)) (list from to))
              (_ (error "Nothing to compare: %S with %S" base target))))))

(defun vc-git--change-status (letter)
  "The change status a --raw status LETTER names."
  (pcase letter
    (?A 'added) (?C 'copied) (?D 'deleted) (?R 'renamed) (?T 'typechange) (?U 'unmerged)
    (_ 'modified)))

(defun vc-git--change-oid (oid)
  "OID, or nil for git's all-zero name of no object."
  (unless (string-match-p "\\`0*\\'" oid) oid))

(defun vc-git--change-records (output)
  "OUTPUT of `git diff --raw --numstat -z' as change-files plists.
The raw records come first, then the numstat ones in the same order."
  (let ((tokens (split-string output "\0")) raws stats)
    (while tokens
      (let ((token (pop tokens)))
        (cond
         ((string-empty-p token))
         ((string-prefix-p ":" token)
          (let* ((fields (split-string (substring token 1) " "))
                 (status (vc-git--change-status (aref (nth 4 fields) 0)))
                 (paths (if (memq status '(renamed copied)) (list (pop tokens) (pop tokens)) (list (pop tokens)))))
            (push (list :file (car (last paths)) :old (and (cdr paths) (car paths)) :status status
                        :old-oid (vc-git--change-oid (nth 2 fields)) :new-oid (vc-git--change-oid (nth 3 fields)))
                  raws)))
         (t
          (pcase-let ((`(,added ,deleted . ,path) (split-string token "\t"))) ; A path may hold tabs.
            (when (equal path '("")) (pop tokens) (pop tokens)) ; A rename's two follow.
            (push (if (equal added "-") (list :added 0 :deleted 0 :binary t)
                    (list :added (string-to-number added) :deleted (string-to-number deleted) :binary nil))
                  stats))))))
    (cl-mapcar (lambda (raw stat) (append raw stat))
               (nreverse raws) (append (nreverse stats) (make-list (length raws) nil)))))

(defun vc-git--change-untracked (output)
  "OUTPUT of `git ls-files -z --others' as change-files plists."
  (mapcar (lambda (file) (list :file file :status 'untracked :added nil :deleted nil :binary nil))
          (split-string output "\0" t)))

;;;; A patch's file

(defun vc-git--unquote (text)
  "TEXT, a path as git writes it, without the quotes and escapes it may have.
Git escapes control characters, quotes and backslashes, here never a
byte of another character (core.quotepath)."
  (if (not (string-prefix-p "\"" text)) text
    (replace-regexp-in-string
     "\\\\\\(?:[0-7]\\{3\\}\\|.\\)"
     (lambda (escape)
       (let* ((code (substring escape 1)) (control (string-search code "abtnvfr")))
         (string (cond (control (+ ?\a control)) ; Their codes run on from ?\a.
                       ((> (length code) 1) (string-to-number code 8))
                       (t (aref code 0))))))
     (substring text 1 -1) t t)))

(defun vc-git--patch-path (text prefix)
  "The path in TEXT, a patch header's path field, without PREFIX (a/ or b/)."
  (string-remove-prefix prefix (vc-git--unquote (string-trim-right text "\t"))))

(defun vc-git--patch-field (start header)
  "The rest of the first line in HEADER that begins with START, or nil.
HEADER is a patch's; its own first line is not looked at."
  (when-let* ((at (string-search (concat "\n" start) header)) (from (+ at 1 (length start))))
    (substring header from (string-search "\n" header from))))

(defun vc-git--patch-file (header)
  "The file that a patch is of, from HEADER, its lines before the contents."
  (let ((moved (or (vc-git--patch-field "rename to " header) (vc-git--patch-field "copy to " header)))
        (new (vc-git--patch-field "+++ " header))
        (old (vc-git--patch-field "--- " header)))
    (cond (moved (vc-git--patch-path moved ""))
          ((and new (not (equal new "/dev/null"))) (vc-git--patch-path new "b/"))
          (old (vc-git--patch-path old "a/"))
          (t (let ((both (substring header (length "diff --git ") (string-search "\n" header))))
               ;; Both name one file, "a/FILE b/FILE".
               (vc-git--patch-path (substring both (if (string-suffix-p "\"" both) (1+ (string-search " \"b/" both))
                                                     (/ (1+ (length both)) 2)))
                                   "b/"))))))

(provide 'vc-git-change-parse)
;;; vc-git-change-parse.el ends here
