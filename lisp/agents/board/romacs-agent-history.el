;;; romacs-agent-history.el --- The harnesses' own sessions, read and resumed -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Show a read-only transcript and resume it as a Romacs session.
;; The board, the chat and the task reader share the transcript readers
;; in romacs-agent-history-read.el.

;;; Code:

(require 'cl-lib)
(require 'romacs-menu-registry)
(require 'romacs-agent)
(require 'romacs-agent-history-read)
(require 'romacs-agent-ui)

;;; The view

(defconst romacs-agent-history--facts
  '((:model . romacs-agent-model) (:permission-mode . romacs-agent-permission-mode)
    (:context-used . romacs-agent-context-used) (:context-window . romacs-agent-context-window))
  "The header's facts a transcript tells, and the session's fields for them.")

(defun romacs-agent-history--keep-facts (session facts)
  "Give SESSION the transcript's last FACTS where it has none of its own:
an imported session's own turns know better."
  (pcase-dolist (`(,key . ,field) romacs-agent-history--facts)
    (when (and (plist-get facts key) (null (funcall field session)))
      (pcase key
        (:model (setf (romacs-agent-model session) (plist-get facts key)))
        (:permission-mode (setf (romacs-agent-permission-mode session) (plist-get facts key)))
        (:context-used (setf (romacs-agent-context-used session) (plist-get facts key)))
        (:context-window (setf (romacs-agent-context-window session) (plist-get facts key))))))
  (romacs-agent--changed session))

(defvar-local romacs-agent-history--item nil "The transcript this view shows.")

(defvar-local romacs-agent-history--stamp nil "Size and modification time at the last draw.")

(defun romacs-agent-history--replace (session read stamp)
  "Install SESSION's prepared page READ and its source STAMP."
  (when romacs-agent-history--stamp
    (romacs-agent-log--clear)
    (setf (romacs-agent-model session) nil
          (romacs-agent-permission-mode session) nil
          (romacs-agent-context-used session) nil
          (romacs-agent-context-window session) nil))
  (let (facts)
    (dolist (event (romacs-agent-log-draw-prepared read))
      (pcase-dolist (`(,key . ,_) romacs-agent-history--facts)
        (when (plist-get event key) (setq facts (plist-put facts key (plist-get event key))))))
    (setq romacs-agent-history--stamp stamp)
    (romacs-agent-history--keep-facts session facts))
  (romacs-agent-log--header-show))

(defun romacs-agent-history-refresh (&optional force)
  "Read the transcript again if changed, always with FORCE or interactively."
  (interactive (list t) romacs-agent-history-mode)
  (let* ((buffer (current-buffer))
         (session romacs-agent-log--session)
         (previous romacs-agent-history--stamp)
         (item romacs-agent-history--item)
         (path (romacs-agent-history-path (plist-get item :harness) (plist-get item :path)))
         (attrs (file-attributes path))
         (stamp (list path (file-attribute-size attrs) (file-attribute-modification-time attrs))))
    (when (or force (not (equal stamp previous)))
      (let (read)
        (unwind-protect
            (progn
              (setq read (romacs-agent-log-prepare-imported session (list :path path) t))
              ;; Even a forced refresh installs a fresh stamp. Discard
              ;; a read superseded while the worker was running.
              (when (and (eq buffer (current-buffer)) (eq session romacs-agent-log--session)
                         (eq item romacs-agent-history--item) (eq previous romacs-agent-history--stamp))
                (cond (read (let ((inhibit-quit t))
                              (romacs-agent-history--replace session read stamp)))
                      (previous (message "Cannot read %s. Keeping the last transcript" path))
                      (t (user-error "%s is gone" (abbreviate-file-name path))))))
          (romacs-agent-log-release-unclaimed buffer (cadr read)))))))

(defvar-keymap romacs-agent-history-text-map
  :doc "Keys of a harness transcript's text: a chat's, but read-only."
  :parent romacs-agent-log-transcript-map
  "<remap> <self-insert-command>" #'undefined
  "?" #'romacs-mode-menu
  "h" #'describe-mode
  "g" #'romacs-agent-history-refresh
  "u" #'undefined
  "D" #'undefined
  "q" #'quit-window
  "r" #'romacs-agent-history-resume-this)

(defvar-keymap romacs-agent-history-mode-map
  :doc "Keys of a harness transcript's view: its text's, wherever point is."
  :parent romacs-agent-history-text-map)

(romacs-mode-menu-annotate-default romacs-agent-history-mode-map
  :description "Agent history" :exit-key "C-g"
  :group "Session" romacs-agent-history-resume-this "Resume as a session"
  :group "Open" romacs-agent-log-open "Open at point"
  romacs-agent-log-link "Inspect or open link"
  romacs-agent-log-open-code "Open code block"
  :group "Copy" romacs-agent-log-copy "Copy code or entry"
  romacs-agent-log-copy-job-unit "Copy job's unit name"
  :group "Move" romacs-agent-log-next "Next entry" romacs-agent-log-previous "Previous entry"
  romacs-agent-log-next-prompt "Next prompt" romacs-agent-log-previous-prompt "Previous prompt"
  :group "View" romacs-agent-log-earlier "Earlier turns"
  romacs-agent-log-toggle-thinking "Change how reasoning shows"
  romacs-markdown-toggle-link-display "Change how links show"
  romacs-agent-history-refresh "Refresh transcript"
  describe-mode "Describe mode" quit-window "Close view")

(define-derived-mode romacs-agent-history-mode special-mode "Agent history"
  "A harness's own transcript, read-only, drawn as a chat's transcript
\(romacs-agent-log.el) with no composer, so none of a chat's composing
commands applies: \\[romacs-agent-history-resume-this] goes on with it.
\\{romacs-agent-history-text-map}"
  :interactive nil
  (setq-local truncate-lines nil word-wrap t)
  (setq-local header-line-format "")
  ;; As a chat's: its bars never in what one copies.
  (add-function :filter-return (local 'filter-buffer-substring-function) #'romacs-agent-log--undecorated)
  (setq romacs-agent-log--text-map romacs-agent-history-text-map))

;;;###autoload
(defun romacs-agent-history-open (item &optional action)
  "Show the transcript ITEM (one of `romacs-agent-history-items') read-only,
as `romacs-agent-display' does with ACTION."
  (let ((buffer (cl-find-if (lambda (buffer) (equal (plist-get (buffer-local-value 'romacs-agent-history--item buffer) :path)
                                                    (plist-get item :path)))
                            (buffer-list))))
    (if buffer
        (with-current-buffer buffer (romacs-agent-history-refresh))
      (let ((ready nil))
        (setq buffer (generate-new-buffer (format "*history: %s*" (plist-get item :title))))
        (unwind-protect
            (progn
              (with-current-buffer buffer
                (romacs-agent-history-mode)
                (setq romacs-agent-history--item item
                      romacs-agent-log--session (romacs-agent--make
                                                 :id (plist-get item :id) :harness (plist-get item :harness)
                                                 :provider (plist-get item :provider) :config-dir (plist-get item :config-dir)
                                                 :cwd (plist-get item :cwd) :title (plist-get item :title) :state 'history
                                                 :tools (make-hash-table :test #'equal) :streamed (make-hash-table :test #'equal))
                      romacs-agent-ui--session romacs-agent-log--session
                      ;; No composer: the transcript is the whole buffer.
                      romacs-agent-log--end (point-max-marker))
                (set-marker-insertion-type romacs-agent-log--end t))
              ;; Shown first: its rules fit its window.
              (romacs-agent-display buffer action)
              (with-current-buffer buffer
                (romacs-agent-history-refresh))
              (setq ready t))
          (unless ready
            (when (buffer-live-p buffer) (kill-buffer buffer))))))
    (romacs-agent-display buffer action)
    ;; On its last entry, its end in view: nothing here is typed at.
    (goto-char (point-max))
    (romacs-agent-log-previous 1)
    (recenter -1)
    buffer))

(defun romacs-agent-history-resume (item &optional action)
  "Go on with the transcript ITEM as a Romacs session, through its
harness's own resume, and show its chat, as `pop-to-buffer' does with
ACTION: the session already going on with it, when there is one,
attached or resumed."
  (let* ((id (plist-get item :id))
         (known (romacs-agent--native-session (plist-get item :harness) (plist-get item :config-dir) id))
         (session (if known (romacs-agent--continue known)
                    (romacs-agent-import (plist-get item :harness) id (plist-get item :path)
                                         (plist-get item :cwd) (plist-get item :title)
                                         (plist-get item :provider) (plist-get item :config-dir)))))
    (romacs-agent-ui--batch)
    (romacs-agent-show session action)))

(defun romacs-agent-history-resume-this ()
  "Go on with this transcript as a Romacs session."
  (interactive nil romacs-agent-history-mode)
  (let ((item romacs-agent-history--item) (view (current-buffer)))
    (romacs-agent-history-resume item)
    (kill-buffer view)))

(provide 'romacs-agent-history)
;;; romacs-agent-history.el ends here
