;;; romacs-agent-skill-files.el --- Read local skill metadata  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Read bounded skill headers in a worker, in driver lookup order.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defconst romacs-agent-skill-files--limit (* 64 1024))

(defun romacs-agent-skill-files--scalar (text)
  (let ((value (string-trim text)))
    (if (and (> (length value) 1)
             (memq (aref value 0) '(?' ?\"))
             (= (aref value 0) (aref value (1- (length value)))))
        (substring value 1 -1)
      value)))

(defun romacs-agent-skill-files--description (value lines)
  (let ((first (unless (string-match-p "\\`[>|][-+]?\\'" value) value))
        (rest (cl-loop for line in lines
                       while (string-match-p "\\`[ \t]\\|\\`\\'" line)
                       collect line)))
    (romacs-agent-skill-files--scalar
     (string-clean-whitespace (string-join (if first (cons first rest) rest) " ")))))

(defun romacs-agent-skill-files--metadata (lines folder)
  (let ((name folder) (description "") (case-fold-search t) hidden)
    (cl-loop for (line . rest) on lines do
             (when (string-match "\\`\\([a-z-]+\\):[ \t]*\\(.*\\)\\'" line)
               (let ((key (match-string 1 line))
                     (value (romacs-agent-skill-files--scalar (match-string 2 line))))
                 (pcase key
                   ("name" (unless (string-empty-p value) (setq name value)))
                   ("description"
                    (setq description (romacs-agent-skill-files--description value rest)))
                   ((or "user-invocable" "enabled")
                    (when (string-match-p "\\`false\\(?:[ \t]+#.*\\)?\\'" value)
                      (setq hidden t)))
                   ((or "hidden" "disabled")
                    (when (string-match-p "\\`true\\(?:[ \t]+#.*\\)?\\'" value)
                      (setq hidden t)))))))
    (unless hidden
      (cons name description))))

(defun romacs-agent-skill-files--parse (text folder)
  (if (not (string-match "\\`---[ \t]*\r?\n" text))
      (romacs-agent-skill-files--metadata nil folder)
    (let ((start (match-end 0)))
      (when (string-match "^---[ \t]*\r?$" text start)
        (romacs-agent-skill-files--metadata
         (split-string (substring text start (match-beginning 0)) "\r?\n") folder)))))

(defun romacs-agent-skill-files--read (directory)
  (let ((file (expand-file-name "SKILL.md" directory)))
    (ignore-error file-error
      (when (file-regular-p file)
        (with-temp-buffer
          (set-buffer-multibyte nil)
          (insert-file-contents-literally file nil 0 romacs-agent-skill-files--limit)
          (romacs-agent-skill-files--parse
           (decode-coding-string (buffer-string) 'utf-8)
           (file-name-nondirectory directory)))))))

(defun romacs-agent-skill-files (roots &optional resolve)
  "Return (:skills ((NAME . DESCRIPTION) ...)) for SKILL.md under ROOTS.
Scan immediate visible subdirectories of each absolute directory in order.
Keep the first user-invocable entry for each name.  RESOLVE, when given,
takes the folder and declared names and returns the command name or nil."
  (save-match-data
    (let ((seen (make-hash-table :test #'equal)))
      (list :skills
            (cl-loop for root in roots
                     append
                     (cl-loop for directory in (ignore-error file-error
                                                 (directory-files root t "^[^.]"))
                              for skill = (romacs-agent-skill-files--read directory)
                              for name = (if (and resolve skill)
                                             (funcall resolve (file-name-nondirectory directory) (car skill))
                                           (car skill))
                              when (and name (string-match-p "\\`[[:alnum:]_.:-]+\\'" name)
                                        (not (gethash name seen)))
                              do (puthash name t seen)
                              and collect (cons name (cdr skill))))))))

(provide 'romacs-agent-skill-files)
;;; romacs-agent-skill-files.el ends here
