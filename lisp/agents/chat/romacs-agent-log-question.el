;;; romacs-agent-log-question.el --- What an agent asks, on its card in the chat  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; One question of one choice is answered on its card: each option is a
;; button with a digit, and the digit answers.  Several questions, or one
;; of several choices, and an answer in one's own words, are given in the
;; layer (romacs-agent-ask.el).

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'romacs-agent-ask)
(require 'romacs-agent-log-core)
(require 'romacs-ui-card)

(defun romacs-agent-log--question-text (questions)
  "QUESTIONS as their card says them, with the options no button has."
  (if (romacs-agent-ask-at-once-p questions) (caar questions)
    (mapconcat (lambda (q)
                 (concat (car q)
                         (when-let* ((options (plist-get (cdr q) :options)))
                           (concat "\n" (propertize (string-join options " · ") 'romacs-agent-log-keys 'open)))))
               questions "\n")))

(defconst romacs-agent-log--options-row 60
  "The columns up to which a question's options share a row.")

(defun romacs-agent-log--option-button (n label note)
  "The button of a question's Nth option LABEL, NOTE after it, with its digit
where the digits answer."
  (concat (romacs-ui-tag (if (or (> n 9) (romacs-agent-log--navigating-p)) label
                           (concat (propertize (number-to-string n) 'face 'romacs-ui-card-key) " " label))
                         :on 'warning)
          (if note (concat " " (propertize note 'face 'romacs-ui-card-note)) "")))

(defun romacs-agent-log--option-buttons (questions)
  "The buttons answering QUESTIONS, one an option, where a single pick does,
and what parts them from the keys after them: all are in a row when they
are short, else one a row."
  (let* ((props (and (romacs-agent-ask-at-once-p questions) (cdar questions)))
         (notes (plist-get props :notes))
         (buttons (cl-loop for label in (plist-get props :options) for n from 1
                           collect (romacs-agent-log--option-button n label (cdr (assoc label notes)))))
         (between (if (or notes (> (string-width (string-join buttons " ")) romacs-agent-log--options-row)) "\n  " " ")))
    (mapconcat (lambda (button) (concat button between)) buttons)))

(defun romacs-agent-log--layer-word (questions)
  "What the layer is for beside QUESTIONS' buttons: to \"choose\" where not
every option has a digit, for an answer of \"other\" words; nil for nothing."
  (let* ((props (and (romacs-agent-ask-at-once-p questions) (cdar questions)))
         (options (plist-get props :options)))
    (cond ((or (null options) (nthcdr 9 options) (romacs-agent-log--navigating-p)) "choose")
          ((not (plist-get props :no-other)) "other"))))

(defun romacs-agent-log--option (n)
  "The Nth option of the question at point, if one pick answers it."
  (let ((questions (get-text-property (point) 'romacs-agent-log-questions)))
    (and (romacs-agent-ask-at-once-p questions) (nth (1- n) (plist-get (cdar questions) :options)))))

(provide 'romacs-agent-log-question)
;;; romacs-agent-log-question.el ends here
