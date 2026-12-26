;;; romacs-agent-complete-engine.el --- Shared agent draft candidates  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Select and rank draft candidates for both the composer and the service.
;; Callers supply the session and draft facts and handle selection.

;;; Code:

(require 'romacs-orderless)
(require 'romacs-agent-drivers)
(require 'romacs-agent-complete-discovery)

(defvar romacs-agent-slash-commands)

(defvar romacs-agent-composer-slash-commands nil
  "UI metadata for slash commands recognized by the floating composer.
Alist of NAME (string without leading `/') to a plist:
  :verb            action word shown in the RET key hint
  :summary         short description shown in the composer header
  :face            face for the /NAME token and header badge
  :rim             face for the floating card rim and outer glow
  :queueable       non-nil when the C-c C-q queue hint applies
  :status          label while the command runs in-flight
  :deferred-status label when queued to run after the current turn
  :done            label on completion settle
  :fail            label on failure settle")

(defun romacs-agent-composer-define-slash (name &rest spec)
  "Register UI recognition SPEC for slash command /NAME."
  (setf (alist-get name romacs-agent-composer-slash-commands nil nil #'equal) spec))

(romacs-agent-composer-define-slash "compact" :summary "compress context")
(romacs-agent-composer-define-slash "clear" :summary "new conversation")

(defun romacs-agent-composer-slash-spec (name)
  "UI plist registered for slash command NAME, or nil."
  (and (stringp name)
       (alist-get name romacs-agent-composer-slash-commands nil nil #'equal)))

(defun romacs-agent-complete--submitted (session indexed)
  "Commands submitted to SESSION, with the same summaries as its header."
  (let (rows)
    (dolist (entry romacs-agent-composer-slash-commands)
      (unless (and (equal (car entry) "compact")
                   (or indexed (romacs-agent-brief session)
                       (not (romacs-agent--harness-get session :compact-input))))
        (push (list (concat "/" (car entry)) (plist-get (cdr entry) :summary)) rows)))
    (dolist (entry (bound-and-true-p romacs-agent-slash-commands))
      (unless (romacs-agent-composer-slash-spec (car entry))
        (push (list (concat "/" (car entry)) (nth 2 entry)) rows)))
    rows))

(defconst romacs-agent-complete--pickers
  '(("/model" "Choose model" "model")
    ("/effort" "Choose reasoning effort" "effort")
    ("/mode" "Choose permission mode" "mode")
    ("/attach" "Choose a file" "attach")
    ("/context" "Show context usage" "context")
    ("/handoff" "Choose harness and model" "handoff")
    ("/help" "Open chat actions" "help")))

(defun romacs-agent-complete--slash-rows (session facts)
  "Return commands and supported picker IDs for SESSION given FACTS."
  (when (plist-get facts :at-end)
    (let ((existing (and session (not (plist-get facts :draft))))
          (pickers (plist-get facts :pickers))
          (appends (plist-get facts :appends-text)))
      (append
       (when (and existing (plist-get facts :at-start)
                  (not appends) (not (plist-get facts :has-native-images)))
         (romacs-agent-complete--submitted session (plist-get facts :indexed)))
       (when (and existing (plist-get facts :line-start)
                  (not appends) (not (plist-get facts :has-directive))
                  (not (plist-get (romacs-agent-options session) :parent)))
         (append (when (member "contact" pickers)
                   '(("/contact" "Choose a session to message" "contact")))
                 '(("/settle" "Settle after the reply"))))
       (seq-filter (lambda (row)
                     (let ((id (nth 2 row)))
                       (and (member id pickers)
                            (or existing (member id '("model" "effort" "attach" "help")))
                            (or (not (equal id "mode"))
                                (and session (romacs-agent-modes session))))))
                   romacs-agent-complete--pickers)))))

(defun romacs-agent-complete-flex (query table)
  "Match QUERY as a single case-insensitive abbreviation in TABLE."
  (let ((orderless-matching-styles '(orderless-flex))
        (orderless-style-dispatchers nil)
        (orderless-smart-case nil)
        (completion-ignore-case t))
    (orderless-filter query table)))

(defun romacs-agent-complete--filter (rows trigger query)
  "Prefer prefixes in ROWS, then match QUERY in order for TRIGGER.
Titles that hold QUERY only without its accents come last."
  (if (or (eq trigger ?@) (string-empty-p query))
      rows
    (let ((matches (romacs-agent-complete-flex query (mapcar #'car rows)))
          prefixes others folded)
      (dolist (row rows)
        (let ((title (and (eq trigger ?#) (not (nth 2 row)) (cadr row))))
          (cond ((string-prefix-p query (substring (car row) 1) t) (push row prefixes))
                ((or (member (car row) matches)
                     (and title (string-search (downcase query) (downcase title))))
                 (push row others))
                ((and title (string-search (romacs-search-fold query) (romacs-search-fold title)))
                 (push row folded)))))
      (nconc (nreverse prefixes) (nreverse others) (nreverse folded)))))

(defun romacs-agent-complete--rank (candidates trigger query)
  "Rank CANDIDATES for TRIGGER and QUERY, preferring exact matches."
  (let* ((rows (romacs-agent-complete--filter candidates trigger query))
         (text (concat (char-to-string trigger) query))
         (exact (assoc text rows)))
    (cond (exact (cons exact (remq exact rows)))
          ((and rows (eq trigger ?#) (string-match-p "\\`[0-9]+\\'" query))
           (cons (list text "Keep this issue number") rows))
          (t rows))))

(defun romacs-agent-complete-query (session trigger query state facts)
  "Rank rows for SESSION, TRIGGER character and QUERY without its trigger.
STATE holds discovery results.  FACTS describes slash position, draft
status, attachment effects and supported picker IDs.  Each row contains
text, description and optionally a picker ID, the symbol `fetch' or a
zero-argument function resolving a live reference."
  ;; A file outside the project is a `~/...' row, however it is typed.
  (let ((query (if (eq trigger ?@) (abbreviate-file-name query) query)))
    (romacs-agent-complete--rank
     (if (eq trigger ?/)
         (romacs-agent-complete--slash-rows session facts)
       (romacs-agent-complete-discover session trigger query state))
     trigger query)))

(provide 'romacs-agent-complete-engine)
;;; romacs-agent-complete-engine.el ends here
