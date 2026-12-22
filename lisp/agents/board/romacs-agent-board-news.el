;;; romacs-agent-board-news.el --- Show what changed on the agent board  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Wash the title of a thread once, in its new state's colour, when that
;; state starts to concern the user while the board shows.

;;; Code:
(require 'cl-lib)
(require 'romacs-agent-ui-marks)
(require 'romacs-list)
(require 'romacs-ui-motion)

(defcustom romacs-agent-board-flash t
  "Whether a thread's title is washed once when it needs you or ends."
  :type 'boolean
  :group 'romacs-agent)

(defvar-local romacs-agent-board--states nil
  "The state each thread of the last draw was in, by its id.")

(defun romacs-agent-board--states-of (rows)
  "The state of each thread of ROWS, by its id."
  (let ((states (make-hash-table :test #'equal)))
    (dolist (row rows states)
      (when-let* ((key (plist-get row :key))) (puthash (plist-get row :id) key states)))))

(defun romacs-agent-board--news (rows states)
  "The first of ROWS that came to need the user, fail or end since STATES."
  (cl-find-if (lambda (row)
                (let ((before (gethash (plist-get row :id) states)) (key (plist-get row :key)))
                  (and before
                       (memq (romacs-agent-ui--chip-kind key) '(you failed limited done))
                       (not (eq (romacs-agent-ui--chip-kind before) (romacs-agent-ui--chip-kind key))))))
              rows))

(defun romacs-agent-board--show-news (rows)
  "Wash the title of what is new in ROWS, drawn, since this board's last draw."
  (let ((news (and romacs-agent-board-flash romacs-agent-board--states
                   (romacs-list-windows (current-buffer))
                   (romacs-agent-board--news rows romacs-agent-board--states))))
    (setq romacs-agent-board--states (romacs-agent-board--states-of rows))
    (when-let* ((start (and news (romacs-list--find (plist-get news :id)))))
      (romacs-ui-flash start (save-excursion (goto-char start) (pos-eol)) :duration-ms 700
                       :face (nth 2 (assq (romacs-agent-ui--chip-kind (plist-get news :key))
                                          romacs-agent-ui--marks))))))

(provide 'romacs-agent-board-news)
;;; romacs-agent-board-news.el ends here
