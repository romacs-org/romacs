;;; romacs-lint-live.el --- Check Elisp as it is written  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; A source of problems for a buffer of Emacs Lisp: a worker lints its text
;; as it is, saved or not, while the main VM goes on.  The linter runs none
;; of it, so an untrusted file is checked as any other.
;;
;; The worker knows the libraries its image holds, this session those it
;; has loaded.  What depends on that is judged again here before it is
;; shown (`romacs-lint-live--true-p').  The text may have changed while the
;; worker read it: what lies outside the change is still true, and moves
;; with its text.

;;; Code:

(require 'cl-lib)
(require 'flymake)
(require 'romacs-call)

(declare-function isolate-spawn "isolate" (function &rest args))
(declare-function isolate-on-done "isolate" (future callback))
(declare-function isolate-await "isolate" (future &optional timeout))
(defvar isolate-boot)

(defcustom romacs-lint-live t
  "Whether to check a file of Emacs Lisp as you edit it."
  :type 'boolean
  :group 'lisp)

(cl-defstruct romacs-lint-live--check
  "A buffer's check: where to REPORT, the TEXT a worker has, or nil when
none does, and whether to check AGAIN after it."
  report text again)

(defvar-local romacs-lint-live--check nil
  "This buffer's `romacs-lint-live--check', or nil before the first.
A major mode's `kill-all-local-variables' ends it.")

;;;; What is true here

(defun romacs-lint-live--loaded-p ()
  "Whether this session has loaded the file this buffer visits."
  (and buffer-file-name (load-history-filename-element (load-history-regexp buffer-file-name)) t))

(defun romacs-lint-live--true-p (finding loaded)
  "Whether FINDING, the lint worker's, is to be marked in this session.
LOADED says that the session has loaded the file, and so what it uses."
  (let ((name (intern-soft (plist-get finding :symbol)))
        (argc (plist-get finding :argc)))
    (and (not (equal (plist-get finding :level) "hint"))
         ;; Inside a macro's call, a list may be no call.
         (cl-every (lambda (head) (and (fboundp head) (not (macrop head)))) (plist-get finding :unknown))
         (pcase (plist-get finding :rule)
           ("undefined" (and loaded (not (fboundp name))))
           ("variable-as-function" (not (fboundp name)))
           ("arity" (or (null argc)
                        (let ((arity (and (fboundp name) (romacs-call-arity name))))
                          (or (not (consp arity)) (not (romacs-call-takes-p arity argc))))))
           (_ t)))))

(defun romacs-lint-live--message (finding)
  "What to say of FINDING where the reader sees no more of it than this."
  (pcase (plist-get finding :rule)
    ("read" (concat "Does not read: "
                    (string-remove-prefix (format "the form at line %d: " (plist-get finding :line))
                                          (plist-get finding :message))
                    "."))
    ("undefined" (format "%s: Not defined." (plist-get finding :symbol)))
    (_ (format "%s: %s" (plist-get finding :symbol) (plist-get finding :message)))))

;;;; Where it is now

(defun romacs-lint-live--common-suffix (old new limit)
  "How many characters, at most LIMIT, OLD and NEW both end with."
  (let ((low 0) (high limit))
    (while (< low high)
      (let ((middle (/ (+ low high 1) 2)))
        (if (eq t (compare-strings old (- (length old) middle) nil new (- (length new) middle) nil))
            (setq low middle)
          (setq high (1- middle)))))
    low))

(defun romacs-lint-live--mover (old new)
  "A function from a range (BEG END) of the text OLD to that in NEW.
It gives nil for one that the change from OLD to NEW touches or meets."
  (let ((compared (compare-strings old nil nil new nil nil)))
    (if (eq compared t)
        #'list
      (let* ((prefix (1- (abs compared)))
             (suffix (romacs-lint-live--common-suffix
                      old new (- (min (length old) (length new)) prefix)))
             (after (- (length old) suffix))
             (moved (- (length new) (length old))))
        (lambda (beg end)
          (cond ((<= end prefix) (list beg end))
                ((> (1- beg) after) (list (+ beg moved) (+ end moved)))))))))

;;;; Checking

(defun romacs-lint-live--head-end (beg)
  "Where the head of the form at BEG ends: a lone paren is easily missed."
  (save-excursion
    (goto-char beg)
    (skip-chars-forward "(")
    (skip-syntax-forward "w_")
    (max (point) (1+ beg))))

(defun romacs-lint-live--text ()
  "The whole text of this buffer."
  (save-restriction (widen) (buffer-substring-no-properties (point-min) (point-max))))

(defun romacs-lint-live--problems (findings text)
  "This buffer's Flymake diagnostics for FINDINGS, a worker's on TEXT."
  (let ((move (romacs-lint-live--mover text (romacs-lint-live--text)))
        (loaded (romacs-lint-live--loaded-p)))
    (cl-loop for finding in findings
             for beg = (plist-get finding :beg)
             for range = (and beg (romacs-lint-live--true-p finding loaded)
                              (funcall move beg (plist-get finding :end)))
             when range
             collect (flymake-make-diagnostic
                      (current-buffer) (car range)
                      (if (equal (plist-get finding :rule) "read")
                          (romacs-lint-live--head-end (car range))
                        (cadr range))
                      (if (equal (plist-get finding :level) "error") :error :warning)
                      (romacs-lint-live--message finding)))))

(defun romacs-lint-live--start (check)
  "Have a worker lint this buffer's text for CHECK."
  (let ((buffer (current-buffer))
        (text (romacs-lint-live--text))
        (isolate-boot (if (eq isolate-boot 'bare) 'source isolate-boot)))
    (setf (romacs-lint-live--check-text check) text
          (romacs-lint-live--check-again check) nil)
    (isolate-on-done
     (isolate-spawn 'romacs-lint-places
                    ;; A worker reads the libraries beside a local file only.
                    (if (and buffer-file-name (not (file-remote-p buffer-file-name)))
                        buffer-file-name
                      (buffer-name))
                    text :name "lint" :require '(romacs-lint-snippet))
     (lambda (future)
       (when (buffer-live-p buffer)
         (with-current-buffer buffer
           (when (eq check romacs-lint-live--check)
             (romacs-lint-live--done check future))))))))

(defun romacs-lint-live--done (check future)
  "Report what FUTURE found for CHECK, or that it failed."
  (let ((text (romacs-lint-live--check-text check))
        (report (romacs-lint-live--check-report check)))
    (setf (romacs-lint-live--check-text check) nil)
    (when flymake-mode
      (condition-case err
          (let ((problems (romacs-lint-live--problems (isolate-await future) text)))
            ;; One run may report twice: the region has each replace the last.
            (save-restriction
              (widen)
              (funcall report problems :region (cons (point-min) (point-max))))
            (when (romacs-lint-live--check-again check)
              (romacs-lint-live--start check)))
        (error
         (funcall report :panic :explanation (error-message-string err))
         (message "Elisp checks stopped in %s: %s" (buffer-name) (error-message-string err)))))))

;;;###autoload
(defun romacs-lint-live-flymake (report &rest _)
  "Check this Emacs Lisp buffer in a worker and REPORT its problems.
A member of `flymake-diagnostic-functions'.  A request that arrives while
a worker reads an earlier text is answered from that text at once it is
read, then from the text of then."
  (let ((check (or romacs-lint-live--check
                   (setq romacs-lint-live--check (make-romacs-lint-live--check)))))
    (setf (romacs-lint-live--check-report check) report)
    (if (romacs-lint-live--check-text check)
        (setf (romacs-lint-live--check-again check) t)
      (condition-case err
          (romacs-lint-live--start check)
        (error (setf (romacs-lint-live--check-text check) nil)
               (signal (car err) (cdr err)))))))
(put 'romacs-lint-live-flymake 'flymake-always-safe t)

;;;###autoload
(defun romacs-lint-live-setup ()
  "Check this buffer as it is edited, if `romacs-lint-live' says so."
  (when (and romacs-lint-live (not (bound-and-true-p global-flycheck-mode)))
    (flymake-mode 1)))

(provide 'romacs-lint-live)
;;; romacs-lint-live.el ends here
