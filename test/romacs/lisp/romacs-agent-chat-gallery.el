;;; romacs-agent-chat-gallery.el --- Chats with every kind of row  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Chats of made-up sessions, for screenshots of the same content drawn by
;; two versions of the code:
;;
;;   tools/romacs-headless start --id chat --gpu --host-fonts --worktree .
;;   tools/romacs-headless eval --id chat \
;;     '(progn (load "/…/romacs-agent-chat-gallery.el")
;;             (romacs-agent-chat-gallery-pair "lead" "agy"))'
;;
;; Each chat is a journal in romacs-agent-chat-gallery-resources/: the lines
;; its harness and Romacs wrote each other, "t" in seconds from the
;; gallery's start.  They are read, decoded by the harness's own driver and
;; drawn as a live session's are.  Nothing here knows of an event: what
;; events there are may change under it.
;;
;; It adds to the sessions known: open it in an isolated Romacs, never in
;; one in use.

;;; Code:

(require 'cl-lib)
(defconst romacs-agent-chat-gallery--directory
  (file-name-directory (or load-file-name buffer-file-name))
  "Where this file is: the tree shown may be another one.")
(let ((load-path (cons romacs-agent-chat-gallery--directory load-path)))
  (require 'romacs-agent-test-state)
  (require 'romacs-agent-board-gallery))
(require 'romacs-agent)
(require 'romacs-agent-log)
(declare-function romacs-agent-board-gallery-fill "romacs-agent-board-gallery" (&optional ids))

(defconst romacs-agent-chat-gallery-scenes
  '(("agy" agy "Review the panel configuration setup and update it" :options (:mode "bypass"))
    ("lead" agy "Debug the test suite's performance and lead the lanes" :options (:mode "bypass"))
    ("codex" codex "Find out why the demo starts slowly")
    ("claude" claude "Clean up the demo's parser")
    ("romacs" claude "Hand out the docs and watch the build")
    ("asks" claude "Release the demo"))
  "Every chat as (NAME HARNESS TITLE . FIELDS), as `romacs-agent--make'
takes them; NAME.jsonl is its journal.")

(defconst romacs-agent-chat-gallery-threads
  '(("scene-lane-1" "Overhaul Lane 1: Shard the tests and speed up scaling" codex "gpt-6.3-astra")
    ("scene-lane-4" "Overhaul Lane 4: Fix the gate's stragglers" claude "claude-opus-5-6")
    ("scene-lane-2" "Overhaul Wave 2: Fix the memory admission" agy "gemini-4-neon")
    ("scene-lane-3" "Overhaul Lane 3: Drop the one-world cold boot" claude "claude-opus-5-6"))
  "The threads at work under the \"lead\", as (ID TITLE HARNESS MODEL).")

(defun romacs-agent-chat-gallery--start ()
  "When every gallery begins: the same time of day in any time zone."
  (float-time (encode-time '(0 41 11 24 12 2026 nil -1 nil))))

(defun romacs-agent-chat-gallery--know (id harness title &rest fields)
  "The session ID of HARNESS named TITLE, with FIELDS, known as a live one."
  (let* ((dir (make-temp-file "romacs-agent-chat-gallery-" t))
         (session (apply #'romacs-agent--make
                         :id id :harness harness :provider (symbol-name harness) :title title
                         :cwd "/home/user/src/demo/" :dir dir :host-socket (expand-file-name "none" dir)
                         :caught-up t :last-time (romacs-agent-chat-gallery--start) fields)))
    (puthash id session romacs-agent--sessions)
    (romacs-agent--index session)
    session))

(defun romacs-agent-chat-gallery--threads (lead)
  "Have the threads of `romacs-agent-chat-gallery-threads' work under LEAD."
  (pcase-dolist (`(,id ,title ,harness ,model) romacs-agent-chat-gallery-threads)
    (romacs-agent-chat-gallery--know id harness title :state 'running :model model
                                     :options (list :parent (romacs-agent-id lead))))
  (romacs-agent-ui--summarize-children lead))

(defun romacs-agent-chat-gallery--feed (session name)
  "Give SESSION the journal of scene NAME, record by record."
  (let ((start (romacs-agent-chat-gallery--start)) (seq 0))
    (with-temp-buffer
      (let ((coding-system-for-read 'utf-8))
        (insert-file-contents (expand-file-name (format "romacs-agent-chat-gallery-resources/%s.jsonl" name)
                                                romacs-agent-chat-gallery--directory)))
      (while (not (eobp))
        (let ((record (json-parse-buffer :object-type 'hash-table :null-object :null :false-object :false)))
          (puthash "seq" (cl-incf seq) record)
          (puthash "t" (+ start (gethash "t" record)) record)
          (romacs-agent--record session record))
        (forward-line 1)))))

(defun romacs-agent-chat-gallery--session (name)
  "The session of scene NAME, made and its chat drawn the first time."
  (let ((id (concat "scene-" name)))
    (or (gethash id romacs-agent--sessions)
        (pcase-let* ((`(,_ ,harness ,title . ,fields) (assoc name romacs-agent-chat-gallery-scenes))
                     (session (apply #'romacs-agent-chat-gallery--know id harness title (copy-tree fields)))
                     ;; None is restored from a disk, nothing answers by itself
                     ;; and nobody is told.
                     (romacs-agent-approval-policy 'ask)
                     (romacs-agent-notify-approval nil) (romacs-agent-notify-question nil)
                     (romacs-agent-notify-completed nil) (romacs-agent-notify-failed nil))
          (setq romacs-agent--restored romacs-agent--sessions)
          (romacs-agent-log-chat session)
          (romacs-agent-chat-gallery--feed session name)
          (when (equal name "lead") (romacs-agent-chat-gallery--threads session))
          ;; The header counts from a turn's start to now: no two shots alike.
          (setf (romacs-agent-turn-start session) nil)
          (romacs-agent--changed session)
          session))))

(defun romacs-agent-chat-gallery (name)
  "Show the chat of scene NAME of `romacs-agent-chat-gallery-scenes'."
  (interactive (list (completing-read "Scene: " (mapcar #'car romacs-agent-chat-gallery-scenes) nil t)))
  (romacs-agent-log-show (romacs-agent-chat-gallery--session name)))

(defun romacs-agent-chat-gallery-pair (left right)
  "Show the chats of scenes LEFT and RIGHT side by side."
  (interactive '("lead" "agy"))
  (delete-other-windows)
  (let ((other (split-window-right)))
    (romacs-agent-chat-gallery left)
    (select-window other)
    (romacs-agent-chat-gallery right)))

;;; Every state

(defconst romacs-agent-chat-gallery-history '("history" "What an earlier machine kept" history 500000)
  "The state the board's own gallery has no session in, as an entry of it.")

(defun romacs-agent-chat-gallery--header (session)
  "SESSION's chat's header, as it is drawn, but for how long it works."
  (let ((start (romacs-agent-turn-start session)))
    (setf (romacs-agent-turn-start session) nil)
    (unwind-protect
        (string-replace "%%" "%" (buffer-local-value 'header-line-format (romacs-agent-log-chat session)))
      (setf (romacs-agent-turn-start session) start))))

(defun romacs-agent-chat-gallery--headers (sessions)
  "Show the header of the first of SESSIONS in every state there is."
  (switch-to-buffer (get-buffer-create "*agent states*"))
  (erase-buffer)
  (setq truncate-lines t)
  (dolist (key (mapcar #'car romacs-agent-ui--states))
    (let ((session (cl-find key sessions :key #'romacs-agent-ui--state-key)))
      (insert (format "%-12s" key) (if session (romacs-agent-chat-gallery--header session) "no session is") "\n\n")))
  (set-buffer-modified-p nil)
  (goto-char (point-min)))

(defun romacs-agent-chat-gallery-states ()
  "Show a session in every state of `romacs-agent-ui--states'.
The board has a row for each, and a window beside it each one's header."
  (interactive)
  (delete-other-windows)
  (switch-to-buffer "*scratch*")
  (select-window (split-window-right))
  (let ((romacs-agent-board-gallery-threads (cons romacs-agent-chat-gallery-history romacs-agent-board-gallery-threads)))
    (romacs-agent-chat-gallery--headers (romacs-agent-board-gallery-fill)))
  (romacs-agents))

(provide 'romacs-agent-chat-gallery)
;;; romacs-agent-chat-gallery.el ends here
