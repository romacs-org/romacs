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
(require 'romacs-help-index)
(require 'romacs-lint-read)

(declare-function isolate-spawn "isolate" (function &rest args))
(declare-function isolate-on-done "isolate" (future callback))
(declare-function isolate-await "isolate" (future &optional timeout))
(defvar isolate-boot)

(defcustom romacs-lint-live t
  "Whether to check a file of Lisp as you edit it."
  :type 'boolean
  :safe #'booleanp
  :group 'lisp)

(cl-defstruct romacs-lint-live--check
  "A check of BUFFER: where to REPORT, the TEXT a worker has, or nil when
none does, the buffer's TICK then, whether to check AGAIN after it, and
why the last one FAILED."
  buffer report text tick again failed)

(defvar-local romacs-lint-live--check nil
  "This buffer's `romacs-lint-live--check', or nil before the first.
A major mode's `kill-all-local-variables' ends it; an indirect clone
starts with its base's, which is not its own.")

;;;; What is true here

(defun romacs-lint-live--loaded-p ()
  "Whether this session has loaded the file this buffer visits."
  (and buffer-file-name (load-history-filename-element (load-history-regexp buffer-file-name)) t))

(defun romacs-lint-live--mentioned-p (name text)
  "Whether TEXT has NAME other than as a function used: a macro may define it."
  (let ((case-fold-search nil))
    (string-match-p (concat "\\(?:\\`\\|[^#]'\\|[] \t\n`,\"[]\\)" (regexp-quote name)
                            "\\(?:[] \t\n()'`\"[]\\|\\'\\)")
                    text)))

(defun romacs-lint-live--unloaded-p (text)
  "Whether TEXT requires a library this session has not loaded."
  (let ((start 0) (case-fold-search nil) found)
    (while (and (not found) (string-match "(require '\\([^] \t\n()'\"]+\\)" text start))
      (setq start (match-end 0)
            found (not (featurep (intern-soft (match-string 1 text))))))
    found))

(defun romacs-lint-live--undefined (text)
  "A function telling whether a name used in TEXT is surely no function's.
It is nil unless this session has loaded the file and all it requires:
only then does it know what the file uses."
  (when (and (romacs-lint-live--loaded-p) (not (romacs-lint-live--unloaded-p text)))
    (let ((buffer (current-buffer)) (index 'unread))
      (lambda (name)
        (and (not (fboundp (intern-soft name)))
             (not (romacs-lint-live--mentioned-p name text))
             (progn
               (when (eq index 'unread)
                 (setq index (romacs-help-index-then
                              (lambda ()
                                (when (buffer-live-p buffer)
                                  (with-current-buffer buffer (when flymake-mode (romacs-problems-start))))))))
               ;; Without the index, a library may define it.
               (and (hash-table-p index) (not (gethash name index)))))))))

(defun romacs-lint-live--true-p (finding undefined)
  "Whether FINDING, the lint worker's, is to be marked in this session.
UNDEFINED is as `romacs-lint-live--undefined' returns it."
  (let* ((symbol (plist-get finding :symbol))
         (name (intern-soft symbol))
         (argc (plist-get finding :argc)))
    (and (not (equal (plist-get finding :level) "hint"))
         ;; The worker read such a name as it is written.
         (not (cl-some (lambda (shorthand) (string-prefix-p (car shorthand) symbol)) read-symbol-shorthands))
         ;; Inside a macro's call, a list may be no call.
         (cl-every (lambda (head) (and (fboundp head) (not (macrop head)))) (plist-get finding :unknown))
         (pcase (plist-get finding :rule)
           ("undefined" (and undefined (funcall undefined symbol)))
           ("variable-as-function" (not (fboundp name)))
           ("arity" (or (plist-get finding :own) (null argc)
                        (let ((arity (and (fboundp name) (romacs-call-arity name))))
                          (or (not (consp arity)) (not (romacs-call-takes-p arity argc))))))
           (_ t)))))

(defun romacs-lint-live--draft-arguments (symbol text)
  "The arguments TEXT defines SYMBOL, a name, to take, in a list, or nil."
  (let ((case-fold-search nil))
    (when (string-match (concat "^[ \t]*(\\(?:cl-\\)?def\\(?:un\\|subst\\|macro\\|generic\\)[ \t\n]+" (regexp-quote symbol) "[ \t\n]+(") text)
      (ignore-errors (list (car (read-from-string text (1- (match-end 0)))))))))

(defun romacs-lint-live--arguments (finding text)
  "The arguments the function of FINDING, an \"arity\" one, takes, in a list.
Nil where neither TEXT nor this session tells."
  (let ((name (intern-soft (plist-get finding :symbol))))
    (if (plist-get finding :own)
        (romacs-lint-live--draft-arguments (plist-get finding :symbol) text)
      (when-let* (((fboundp name)) (arguments (help-function-arglist name t)) ((listp arguments)))
        (list arguments)))))

(defun romacs-lint-live--message (finding text name)
  "What to say of FINDING in TEXT, marked at NAME, where the reader sees no
more of it than this."
  (let ((argc (plist-get finding :argc)) (said (plist-get finding :message)))
    (concat
     (propertize name 'face 'bold)
     (pcase (plist-get finding :rule)
       ("read"
        (let ((why (string-remove-prefix (format "the form at line %d: " (plist-get finding :line)) said)))
          (if (equal why "the file ends inside it")
              (concat " is not closed"
                      (when-let* ((next (romacs-lint-read-next-name text (plist-get finding :beg))))
                        (concat " before " (propertize next 'face 'bold)))
                      ".")
            (format " does not read: %s." why))))
       ("undefined" " is not defined.")
       ((and "arity" (guard argc) (let `(,arguments) (romacs-lint-live--arguments finding text)))
        (format " got %d argument%s, takes %s." argc (if (= argc 1) "" "s")
                (if arguments (format "%S" (cdr (help--make-usage name arguments))) "none")))
       (_ (concat ": " said))))))

;;;; Where it is now

(defun romacs-lint-live--common-suffix (old new limit)
  "How many characters, at most LIMIT, OLD and NEW both end with."
  ;; A single insertion or deletion leaves the entire remainder equal.
  (let ((low 0) (high limit) (size limit)
        (a (length old)) (b (length new)))
    (while (< low high)
      (let ((result (compare-strings old (- a size) (- a low)
                                     new (- b size) (- b low))))
        (if (eq t result)
            (setq low size)
          (setq high (- size (abs result)))))
      (setq size (/ (+ low high 1) 2)))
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

(defun romacs-lint-live--head (beg)
  "What to mark of the form at BEG, as (BEG END NAME): its paren and all up
to NAME, the name it defines, else its first."
  (save-excursion
    (goto-char beg)
    (if (or (looking-at "(+[a-z-]*def[a-z-]*[ \t\n]+'?\\(\\(?:\\sw\\|\\s_\\)+\\)")
            (looking-at "(*\\(\\(?:\\sw\\|\\s_\\)+\\)"))
        (list beg (match-end 1) (match-string-no-properties 1))
      (list beg (1+ beg) (string (char-after beg))))))

(defun romacs-lint-live--text ()
  "The whole text of this buffer."
  (save-restriction (widen) (buffer-substring-no-properties (point-min) (point-max))))

(defun romacs-lint-live--problem (finding text move)
  "The Flymake diagnostic for FINDING in TEXT, or nil without a place.
MOVE gives where a range of TEXT is now."
  (when-let* ((beg (plist-get finding :beg))
              (range (funcall move beg (plist-get finding :end))))
    (when (equal (plist-get finding :rule) "read")
      (setq range (romacs-lint-live--head (car range))))
    (romacs-problems-diagnostic (current-buffer) (car range) (cadr range)
                             (if (equal (plist-get finding :level) "error") :error :warning)
                             (romacs-lint-live--message
                              finding text (or (nth 2 range) (buffer-substring-no-properties (car range) (cadr range)))))))

(defun romacs-lint-live--problems (findings text tick)
  "This buffer's Flymake diagnostics for FINDINGS, a worker's on TEXT.
TICK is the buffer's `buffer-chars-modified-tick' when it held TEXT: an
unchanged buffer is not read again."
  (let ((move (if (eql tick (buffer-chars-modified-tick)) #'list
                (romacs-lint-live--mover text (romacs-lint-live--text))))
        (undefined (romacs-lint-live--undefined text)))
    (cl-loop for finding in findings
             for problem = (and (romacs-lint-live--true-p finding undefined)
                                (romacs-lint-live--problem finding text move))
             when problem collect problem)))

(defun romacs-lint-live--start (check)
  "Have a worker lint this buffer's text for CHECK."
  (setf (romacs-lint-live--check-again check) nil)
  (condition-case err
      (let* ((buffer (current-buffer))
             (text (romacs-lint-live--text))
             (isolate-boot (if (eq isolate-boot 'bare) 'source isolate-boot))
             (future (isolate-spawn 'romacs-lint-places
                                    ;; A worker reads the libraries beside a local file only.
                                    (if (and buffer-file-name (not (file-remote-p buffer-file-name)))
                                        buffer-file-name
                                      (buffer-name))
                                    text :name "lint" :require '(romacs-lint-snippet))))
        (setf (romacs-lint-live--check-text check) text
              (romacs-lint-live--check-tick check) (buffer-chars-modified-tick))
        (isolate-on-done
         future
         (lambda (future)
           (when (buffer-live-p buffer)
             (with-current-buffer buffer
               (when (eq check romacs-lint-live--check)
                 (romacs-lint-live--done check future)))))))
    (error (romacs-lint-live--failed check err))))

(defun romacs-lint-live--failed (check err)
  "Say that CHECK ended with ERR, once for each ERR; the marks stay, and
the next request tries again."
  (let ((why (error-message-string err)))
    (setf (romacs-lint-live--check-text check) nil)
    (unless (equal why (romacs-lint-live--check-failed check))
      (setf (romacs-lint-live--check-failed check) why)
      (message "Could not check %s: %s" (buffer-name) why))
    ;; No mark is in this region, so none goes.
    (when flymake-mode (funcall (romacs-lint-live--check-report check) nil :region '(0 . 0)))))

(defun romacs-lint-live--done (check future)
  "Report what FUTURE found for CHECK, or that it failed."
  (let ((text (romacs-lint-live--check-text check)))
    (setf (romacs-lint-live--check-text check) nil)
    (when flymake-mode
      (condition-case err
          (save-restriction
            (widen)
            (let ((problems (romacs-lint-live--problems (isolate-await future) text
                                                        (romacs-lint-live--check-tick check))))
              ;; One run may report twice: the region has each replace the last.
              (funcall (romacs-lint-live--check-report check) problems
                       :region (cons (point-min) (point-max)))
              (setf (romacs-lint-live--check-failed check) nil)))
        (error (romacs-lint-live--failed check err)))
      (when (romacs-lint-live--check-again check)
        (romacs-lint-live--start check)))))

;;;###autoload
(defun romacs-lint-live-flymake (report &rest _)
  "Check this Lisp buffer in a worker and REPORT its problems.
A member of `flymake-diagnostic-functions'.  A request that arrives while
a worker reads an earlier text is answered from that text once it is
read, then from the text of then."
  (unless (and romacs-lint-live--check
               (eq (current-buffer) (romacs-lint-live--check-buffer romacs-lint-live--check)))
    (setq romacs-lint-live--check (make-romacs-lint-live--check :buffer (current-buffer))))
  (setf (romacs-lint-live--check-report romacs-lint-live--check) report)
  (if (romacs-lint-live--check-text romacs-lint-live--check)
      (setf (romacs-lint-live--check-again romacs-lint-live--check) t)
    (romacs-lint-live--start romacs-lint-live--check)))
(put 'romacs-lint-live-flymake 'flymake-always-safe t)

(defun romacs-lint-live--heed-locals ()
  "Check this buffer or not where its local variables differ from the default."
  (remove-hook 'hack-local-variables-hook #'romacs-lint-live--heed-locals t)
  (unless (eq (null romacs-lint-live) (null (default-value 'romacs-lint-live)))
    (flymake-mode (if romacs-lint-live 1 -1))))

;;;###autoload
(defun romacs-lint-live-setup ()
  "Check this buffer as it is edited.
Only a visited file is checked, not text a program reads in a buffer of
its own.  A mode hook may still turn `flymake-mode' off, and the file's
local variables `romacs-lint-live'."
  (when (and buffer-file-name (not noninteractive) (not (string-prefix-p " " (buffer-name)))
             (not (bound-and-true-p global-flycheck-mode)))
    (when romacs-lint-live (flymake-mode 1))
    (add-hook 'hack-local-variables-hook #'romacs-lint-live--heed-locals nil t)))

(provide 'romacs-lint-live)
;;; romacs-lint-live.el ends here
