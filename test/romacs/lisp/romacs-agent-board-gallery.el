;;; romacs-agent-board-gallery.el --- Every kind of entry the board shows  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; One session of each kind the board can show, for the tests of its
;; layout and for screenshots of it:
;;
;;   tools/romacs-headless start --id board --gpu --worktree .
;;   tools/romacs-headless eval --id board \
;;     '(progn (load "/…/romacs-agent-board-gallery.el")
;;             (romacs-agent-board-gallery-fill) (romacs-agents))'
;;
;; It adds to the sessions known: fill the tables of a test or of an
;; isolated session, never those of one in use.

;;; Code:

(require 'cl-lib)
(require 'romacs-agent)
(require 'romacs-agent-board)

(defconst romacs-agent-board-gallery-long
  "Check our agent module and find out why claude sessions lose the title they were given when a machine restarts")

(defconst romacs-agent-board-gallery-threads
  `(;; What needs the user.
    ("approval" "Ship the regexp engine" waiting-approval 40 :driver-state (:asks ("r") :ask-says ("r" "Bash" . "git push origin beta")))
    ("approval-long" ,romacs-agent-board-gallery-long waiting-approval 400 :cwd "/w/a-project-with-quite-a-long-name/"
     :driver-state (:asks ("r") :ask-says ("r" "Bash" . "cargo test --workspace --all-features -- --nocapture --test-threads 4")))
    ("question" "Library home screen" waiting-approval 4000 :driver-state (:asks ("q") :questions ("q") :ask-says ("q" nil . "Icons or emojis on the cards?")))
    ("plan" "Split the display process" idle 90 :seq 43 :done-seq 43 :plan-offer 43 :options (:plan t))
    ("failed" "Port the mail index" idle 700 :failed t :done-seq 3 :reply "API Error: 529 the service is overloaded")
    ("unstarted" "Try the new model" unstarted 90000)
    ;; What works.
    ("starting" "romacs" starting 1 :turn-start 1)
    ("working" "Full gate runtime and memory reduction" running 9 :turn-start 660
     :options (:objective "Lead one test command (tools/test), cheap fresh builds and the Forge boundary"))
    ("tool" "Verus for the Rust codebase" running 2 :turn-start 5000 :activity "Bash" :options (:objective "Delete the dead models")
     :reply "The dead models are gone, 3 proofs stay.")
    ("tool-long" ,romacs-agent-board-gallery-long running 2 :turn-start 86000 :activity "mcp__romacs__romacs_orchestrator_capabilities")
    ("lead" "Elisp tree review" idle 30)
    ("lead-tool" "Cards against Electron" running 3 :turn-start 200 :activity "Edit" :options (:objective "Lead the motion campaign: cheap animations as their own module, on one clock"))
    ("queued" "Skill loading output truncation" idle 800 :queue-length 2 :options (:objective "Cap loaded skill text in the chat"))
    ("watching" "Land the regexp engine" idle 600 :watch "forge-check.service")
    ("percent" "Cut 40% of the frame's cost" running 4 :turn-start 400 :cwd "/w/a-project-with-quite-a-long-name/" :activity "Read"
     :options (:objective "Reach 100% of the budget"))
    ("limited" "Review warm restart" idle 5000 :limited (:reset 0))
    ("wide" "日本語のタイトル: ελληνικά και emoji 🚀 μαζί" running 4 :turn-start 45 :cwd "/w/gnosis/" :options (:objective "Schrift, 漢字かな交じり文 and Ελληνικά in one long line that has to be cut somewhere"))
    ("lines" "A title\nof two lines" running 4 :turn-start 45 :cwd "/w/gnosis/" :options (:objective "First line\nand a second"))
    ;; What ended.
    ("done" "References to the old name" idle 180 :done-seq 3 :reply "**Done.** All 14 references are gone, `beta` has it.\n\nMore")
    ("done-long" ,romacs-agent-board-gallery-long idle 7300 :done-seq 3)
    ("idle" "forge: hardware" idle 18000 :cwd "/w/forge/" :reply "The new machine takes the heavy lanes.")
    ("ended" "forge: draining" ended 200000 :done-seq 3 :seen-seq 3 :cwd "/w/forge/")
    ("detached" "One letter" detached 9000000 :cwd "/w/forge/")
    ("namesake" "Another forge" idle 70 :cwd "/play/forge/")
    ("untitled" "" idle 60 :cwd "/w/forge/")
    ("old-1" "Fold me" idle 300000 :cwd "/w/forge/")
    ("old-2" "Fold me too" idle 400000 :cwd "/w/forge/")
    ;; Settled.
    ("settled" "Cheap cold build" idle 86400 :done-seq 3 :settled-seq 3)
    ("settled-long" ,romacs-agent-board-gallery-long idle 172800 :done-seq 3 :settled-seq 3 :cwd "/w/a-project-with-quite-a-long-name/")
    ;; Workers.
    ("w1" "One" running 5 :options (:parent "lead"))
    ("w2" "Two" running 5 :options (:parent "lead"))
    ("w3" "Three" running 5 :options (:parent "lead-tool"))
    ("asker" "Asks through its worker" running 5 :turn-start 700 :cwd "/w/gnosis/")
    ("w4" "Index the shelves" waiting-approval 5 :cwd "/w/gnosis/" :options (:parent "asker") :driver-state (:asks ("r") :ask-says ("r" "Write" . "shelf.el"))))
  "Every entry as (ID TITLE STATE AGE . FIELDS), as `romacs-agent--make'
takes them but a :turn-start, in seconds ago, and a :watch, a unit.")

(defconst romacs-agent-board-gallery-models
  '((claude "claude" "claude-opus-5-6") (codex "codex" "gpt-6.3-astra") (agy "agy" "gemini-4-neon"))
  "The harness, instance and model entries take in turn.")

(defun romacs-agent-board-gallery--add (entry index)
  "Know the session of ENTRY, on the INDEXth harness."
  (pcase-let ((`(,id ,title ,state ,age . ,fields) (copy-tree entry))
              (`(,harness ,provider ,model) (nth (% index 3) romacs-agent-board-gallery-models)))
    (when-let* ((unit (plist-get fields :watch)))
      (puthash id (list (list :unit unit)) romacs-agent-watch--watches)
      (setq fields (romacs-agent--without fields '(:watch))))
    (when-let* ((start (plist-get fields :turn-start)))
      (setq fields (plist-put fields :turn-start (- (float-time) start))))
    (let ((session (apply #'romacs-agent--make
                          (append fields (list :id id :title title :state state :last-time (- (float-time) age)
                                               :harness harness :provider provider :model model :cwd "/w/romacs/"
                                               :dir (expand-file-name id temporary-file-directory)
                                               :host-socket (expand-file-name "none" temporary-file-directory)
                                               :context-used 71000 :context-window 100000)))))
      (puthash id session romacs-agent--sessions)
      (romacs-agent--index session)
      session)))

(defun romacs-agent-board-gallery-fill (&optional ids)
  "Know the sessions of the gallery named IDS, by default every one."
  ;; None is restored from a disk.
  (setq romacs-agent--restored romacs-agent--sessions)
  (let ((sessions (cl-loop for entry in romacs-agent-board-gallery-threads for index from 0
                           when (or (null ids) (member (car entry) ids))
                           collect (romacs-agent-board-gallery--add entry index))))
    (mapc #'romacs-agent-ui--summarize-children sessions)
    sessions))

(provide 'romacs-agent-board-gallery)
;;; romacs-agent-board-gallery.el ends here
