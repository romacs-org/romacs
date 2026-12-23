;;; romacs-agent-log-recall-tests.el --- The draft M-p put aside is saved -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-agent-log)

(defvar warm-restart-unsaved-data-function)

(defun romacs-agent-log-recall-tests--saved (draft edit)
  "What a chat saves of DRAFT once M-p shows \"old prompt\" and EDIT ran on
that in its composer; both savers must agree, the composer floating or not."
  (let ((saved nil))
    (dolist (floating '(nil t))
      (cl-letf (((symbol-function 'romacs-agent-composer-active-p) (lambda () floating))
                ((symbol-function 'romacs-agent-composer-sync-pill) #'ignore)
                ((symbol-function 'romacs-agent-composer-open) #'ignore))
        (let* ((romacs-agent-log--chats (make-hash-table :test #'equal))
               (chat (romacs-agent-log-chat
                      (romacs-agent--make :id "s-recall" :harness 'claude :state 'idle :title "Recall") t)))
          (unwind-protect
              (with-current-buffer chat
                (romacs-agent-log--edit-draft (lambda () (goto-char (point-max)) (insert draft)))
                (setq romacs-agent-log--prompts (list "old prompt"))
                (romacs-agent-log-history-previous)
                (romacs-agent-log--edit-draft
                 (lambda () (goto-char romacs-agent-log--input) (funcall edit)))
                (push (plist-get (funcall desktop-save-buffer nil) :draft) saved)
                (push (or (funcall warm-restart-unsaved-data-function) "") saved))
            (with-current-buffer chat (set-buffer-modified-p nil))
            (kill-buffer chat)))))
    (should (= 1 (length (delete-dups (copy-sequence saved)))))
    (car saved)))

(ert-deftest romacs-agent-log-recall-saves-the-draft-put-aside ()
  (should (equal (romacs-agent-log-recall-tests--saved "my draft" #'ignore) "my draft"))
  ;; Its secrets starred, and the prompt cleared away.
  (should (equal (romacs-agent-log-recall-tests--saved
                  (concat "log in with " (propertize "hunter2" 'romacs-secret t))
                  (lambda () (delete-region (point) (point-max))))
                 "log in with *******"))
  (should (equal (romacs-agent-log-recall-tests--saved "" #'ignore) "")))

(ert-deftest romacs-agent-log-recall-saves-an-edited-prompt-after-the-draft ()
  (should (equal (romacs-agent-log-recall-tests--saved "my draft" (lambda () (insert "better ")))
                 "my draft\n\nbetter old prompt"))
  (should (equal (romacs-agent-log-recall-tests--saved "" (lambda () (insert "better "))) "better old prompt")))

;; Two earlier pages, the first drawn as M-p shows the chat's oldest prompt.
(ert-deftest romacs-agent-log-recall-reaches-the-prompts-of-earlier-pages ()
  (with-temp-buffer
    (romacs-agent-log-mode)
    (let ((session (romacs-agent--make :id "s-pages" :harness 'claude :state 'idle)))
      (setq romacs-agent-log--session session romacs-agent-log--floating nil
            romacs-agent-log--end (copy-marker (point-min) t)
            romacs-agent-log--input (point-min-marker))
      (romacs-agent-log--separator t)
      (cl-flet ((said (&rest prompts)
                  (dolist (text prompts) (romacs-agent-log-draw session (list :type 'input :text text))))
                (recalled ()
                  (romacs-agent-log-history-previous)
                  (buffer-substring-no-properties romacs-agent-log--input (point-max))))
        (said "newest")
        (should (equal (recalled) "newest"))
        (let ((cell (car romacs-agent-log--recalled)))
          (romacs-agent-log--draw-above session 'transcript (lambda () (said "third" "fourth")))
          (romacs-agent-log--draw-above session nil (lambda () (said "first" "second")))
          (should (eq cell romacs-agent-log--prompts)))
        (should (equal (list (recalled) (recalled) (recalled) (recalled)) '("fourth" "third" "second" "first")))
        (should-error (romacs-agent-log-history-previous) :type 'user-error)))))

(ert-deftest romacs-agent-log-recall-reaches-an-earlier-page-past-no-prompt ()
  (with-temp-buffer
    (romacs-agent-log-mode)
    (setq romacs-agent-log--end (copy-marker (point-min) t) romacs-agent-log--input (point-min-marker))
    (let ((session (romacs-agent--make :id "s-page" :harness 'claude :state 'idle)))
      (romacs-agent-log--draw-above
       session nil (lambda () (romacs-agent-log-draw session '(:type input :text "old")))))
    (should (equal romacs-agent-log--prompts '("old")))))

;; The first press for earlier turns finds the host's ring gone and draws the
;; chat afresh, the next loads a page: M-p goes on from where it was.
(ert-deftest romacs-agent-log-recall-goes-on-in-a-chat-drawn-afresh ()
  (with-temp-buffer
    (romacs-agent-log-mode)
    (let ((session (romacs-agent--make :id "s-afresh" :harness 'claude :state 'idle)))
      (setq romacs-agent-log--session session romacs-agent-log--floating nil
            romacs-agent-log--end (copy-marker (point-min) t)
            romacs-agent-log--input (point-min-marker))
      (romacs-agent-log--separator t)
      (cl-flet* ((said (&rest prompts)
                   (dolist (text prompts) (romacs-agent-log-draw session (list :type 'input :text text))))
                 (shown () (buffer-substring-no-properties romacs-agent-log--input (point-max)))
                 (older () (romacs-agent-log-history-previous) (shown))
                 (newer () (romacs-agent-log-history-next) (shown)))
        (said "again" "again")
        (goto-char (point-max))
        (insert "my draft")
        (should (equal (list (older) (older)) '("again" "again")))
        ;; Drawn afresh, the two and one sent meanwhile.
        (romacs-agent-log--redraw (lambda () (said "again" "again" "latest")))
        (should (eq (car romacs-agent-log--recalled) (cddr romacs-agent-log--prompts)))
        (romacs-agent-log--draw-above session nil (lambda () (said "old")))
        (should (equal (older) "old"))
        ;; Its page not drawn again until asked for.
        (romacs-agent-log--redraw (lambda () (said "again" "latest")))
        (should (equal (shown) "old"))
        (romacs-agent-log--draw-above session nil (lambda () (said "oldest" "old" "again")))
        (should (equal (older) "oldest"))
        (should (equal (list (newer) (newer) (newer) (newer) (newer))
                       '("old" "again" "again" "latest" "my draft")))))))

(provide 'romacs-agent-log-recall-tests)
;;; romacs-agent-log-recall-tests.el ends here
