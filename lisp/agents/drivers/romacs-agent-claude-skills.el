;;; romacs-agent-claude-skills.el --- Claude folder skills -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Resolve Claude's account and workspace overrides in the discovery worker.

;;; Code:

(require 'romacs-agent-core)
(require 'romacs-agent-skill-files)

(defun romacs-agent-claude-skills--overrides (file)
  (let* ((settings (ignore-error file-error (romacs-agent--read-json file)))
         (map (and (hash-table-p settings) (gethash "skillOverrides" settings))))
    (when (and (hash-table-p map)
               (cl-loop for state being the hash-values of map
                        always (member state '("on" "name-only" "user-invocable-only" "off"))))
      map)))

(defun romacs-agent-claude-skills--settings (cwd account)
  "Return Claude settings for CWD and ACCOUNT, highest priority first."
  (let ((root (locate-dominating-file cwd ".git")))
    (delete-dups
     (delq nil
           (list "/etc/claude-code/managed-settings.json"
                 (and root (expand-file-name ".claude/settings.local.json" root))
                 (expand-file-name ".claude/settings.local.json" cwd)
                 (expand-file-name ".claude/settings.json" cwd)
                 (expand-file-name "settings.json" account))))))

(defun romacs-agent-claude-skills (request)
  "Read native folder skills for Claude's discovery REQUEST."
  (let* ((settings (romacs-agent-claude-skills--settings
                    (plist-get request :cwd) (plist-get request :account)))
         (maps (delq nil (mapcar #'romacs-agent-claude-skills--overrides settings))))
    (romacs-agent-skill-files
     (plist-get request :roots)
     (lambda (folder declared)
       (unless (or (string-match-p "\\`anthropic-skills\\(?::\\|\\'\\)" folder)
                   (string-match-p "\\`anthropic-skills\\(?::\\|\\'\\)" declared)
                   (equal (cl-some (lambda (map) (gethash folder map)) maps) "off"))
         folder)))))

(provide 'romacs-agent-claude-skills)
;;; romacs-agent-claude-skills.el ends here
