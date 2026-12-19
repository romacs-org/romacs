;;; romacs-agent-codex-models.el --- Codex launch options and discovery -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Codex executable resolution (preferring Codex's auto-updated managed
;; app-server binary when using the default bare `codex' command) and
;; model and skill discovery.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'json)
(require 'romacs-mcp)
(require 'romacs-agent-core)
(require 'romacs-agent-driver)
(require 'romacs-agent-providers)

(defcustom romacs-agent-codex-program "codex"
  "The Codex CLI executable.
When left at the bare \"codex\" name, Romacs prefers Codex's auto-updated
managed binary under `<codex-home>/packages/app-server-daemon/current/bin/codex'
when executable; set an explicit path to pin a specific binary."
  :type 'string :group 'romacs-agent)

(defcustom romacs-agent-codex-arguments nil
  "Further arguments for `codex app-server', passed through untouched, as
`romacs-agent-claude-arguments' are for Claude Code."
  :type '(repeat string) :group 'romacs-agent)

(defcustom romacs-agent-codex-background-compaction t
  "Whether Codex may compact context while a turn keeps working.
This is on by default because a single long turn can pause for minutes
at each of several compactions before Romacs has a chance to renew it.
This experimental Codex feature takes effect when Romacs next launches
the session's app-server.  Set this to nil for foreground compaction.
Explicit provider arguments take precedence."
  :type 'boolean :group 'romacs-agent)

(defun romacs-agent--codex-managed-program (home)
  "Managed Codex app-server executable under HOME, or nil if absent."
  (let ((path (expand-file-name "packages/app-server-daemon/current/bin/codex" home)))
    (when (file-executable-p path) path)))

(defun romacs-agent--codex-program (instance)
  "Executable for Codex INSTANCE.
When `:program' is the bare \"codex\" command and Codex's auto-updated
managed app-server binary exists under its home, return that path so
`app-server' matches the version the Codex CLI delegates to."
  (let ((program (plist-get instance :program)))
    (or (and (equal program "codex")
             (romacs-agent--codex-managed-program
              (romacs-agent--home 'codex (plist-get instance :config-dir))))
        program)))

(defun romacs-agent--codex-initialize (number)
  "Romacs's `initialize' request with id NUMBER."
  (romacs-agent-driver-rpc-request
   "initialize" number
   (romacs-mcp--object "clientInfo" (romacs-mcp--object "name" "romacs" "title" "Romacs" "version" emacs-version)
                       "capabilities" (romacs-mcp--object "experimentalApi" t "requestAttestation" :false
                                                          "optOutNotificationMethods" ["turn/diff/updated"]))))

(defun romacs-agent--codex-models (result)
  "Model rows from Codex `model/list' RESULT: each `(ID . PLIST)' with
`:label', `:default-model', `:efforts' and `:default-effort'."
  (cl-loop for model across (or (romacs-agent--value (gethash "data" result)) [])
           for id = (gethash "model" model)
           for efforts = (romacs-agent--value (gethash "supportedReasoningEfforts" model))
           when (stringp id)
           collect (cons id (list :label (or (romacs-agent--value (gethash "displayName" model)) id)
                                  :default-model (eq (gethash "isDefault" model) t)
                                  :efforts (cl-loop for option across (or efforts [])
                                                    collect (gethash "reasoningEffort" option))
                                  :default-effort (romacs-agent--value (gethash "defaultReasoningEffort" model))))))

(defun romacs-agent--codex-probed-models (line)
  "Decode LINE written by the Codex models probe into `(:models ROWS)',
`(:error TEXT)', or nil."
  (let ((err (romacs-agent-driver-rpc-error line)))
    (pcase (gethash "id" line)
      ("initialize:1" (and err (list :error err)))
      ("model/list:2" (if err (list :error err)
                        (list :models (romacs-agent--codex-models (gethash "result" line))))))))

(defun romacs-agent--codex-probe (instance method params read)
  "Ask INSTANCE for METHOD with PARAMS and decode its replies with READ."
  (list :argv (append (list (romacs-agent--codex-program instance) "app-server")
                      (plist-get instance :arguments))
        :input (mapconcat (lambda (object) (concat (json-serialize object) "\n"))
                          (list (romacs-agent--codex-initialize 1)
                                (romacs-mcp--object "method" "initialized")
                                (romacs-agent-driver-rpc-request method 2 params))
                          "")
        :read read))

(defun romacs-agent--codex-models-probe (instance)
  "Build the model discovery request for Codex INSTANCE."
  (romacs-agent--codex-probe instance "model/list" (romacs-mcp--object)
                             #'romacs-agent--codex-probed-models))

(defun romacs-agent--codex-skills (result)
  "Enabled skill names and one-line descriptions in a single-cwd RESULT."
  (let* ((data (and (hash-table-p result) (gethash "data" result)))
         (entry (and (vectorp data) (eq (length data) 1) (aref data 0)))
         (skills (and (hash-table-p entry) (gethash "skills" entry)))
         (seen (make-hash-table :test #'equal)))
    (if (not (vectorp skills)) '(:error "Malformed skills/list response")
      (list :skills
            (cl-loop for skill across skills
                     for name = (and (hash-table-p skill) (gethash "name" skill))
                     when (and (stringp name) (string-match-p "\\`[[:alnum:]_.:-]+\\'" name)
                               (eq (gethash "enabled" skill) t)
                               (not (gethash name seen)))
                     do (puthash name t seen)
                     and
                     collect (cons name (romacs-agent--codex-skill-description skill)))))))

(defun romacs-agent--codex-skill-description (skill)
  "Return the shortest description offered by Codex for SKILL."
  (let* ((interface (gethash "interface" skill))
         (text (cl-find-if (lambda (s) (and (stringp s) (not (string-blank-p s))))
                           (list (gethash "shortDescription" skill)
                                 (and (hash-table-p interface) (gethash "shortDescription" interface))
                                 (gethash "description" skill)))))
    (string-clean-whitespace (or text ""))))

(defun romacs-agent--codex-skills-probe (instance cwd)
  "Build the skill discovery request for Codex INSTANCE in CWD."
  (romacs-agent--codex-probe
   instance "skills/list" (romacs-mcp--object "cwds" (vector cwd))
   (lambda (line)
     (let ((err (romacs-agent-driver-rpc-error line)))
       (pcase (gethash "id" line)
         ("initialize:1" (and err (list :error err)))
         ("skills/list:2" (if err (list :error err)
                            (romacs-agent--codex-skills (gethash "result" line)))))))))

(provide 'romacs-agent-codex-models)
;;; romacs-agent-codex-models.el ends here
