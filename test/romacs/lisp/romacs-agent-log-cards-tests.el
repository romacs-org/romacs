;;; romacs-agent-log-cards-tests.el --- What a chat draws on cards -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
(require 'ert)
(require 'cl-lib)
(require 'romacs-mcp)

(let ((romacs-mcp-call-function romacs-mcp-call-function)
      (romacs-mcp-tools (copy-alist romacs-mcp-tools)))
  (require 'romacs-agent)
  (require 'romacs-agent-log))

(defmacro romacs-agent-log-cards-tests--with (&rest body)
  "Run BODY in an empty chat of a claude session, `draw' drawing an event there."
  `(let ((session (romacs-agent--make :id "C" :harness 'claude :state 'running
                                      :tools (make-hash-table :test #'equal)
                                      :streamed (make-hash-table :test #'equal)))
         (romacs-agent-approval-policy 'ask))
     (with-temp-buffer
       (romacs-agent-log-mode)
       (setq romacs-agent-log--session session
             romacs-agent-log--end (point-min-marker)
             romacs-agent-log--input (point-min-marker))
       (set-marker-insertion-type romacs-agent-log--end t)
       (cl-flet ((draw (&rest event) (romacs-agent-log-draw session event))
                 (shown () (buffer-substring-no-properties (point-min) romacs-agent-log--end)))
         ,@body))))

(ert-deftest romacs-agent-log-cards-an-approval-is-one-card-until-settled ()
  (romacs-agent-log-cards-tests--with
    (draw :type 'approval :request-id "r" :tool "Bash" :input #s(hash-table test equal data ("command" "ls")))
    (draw :type 'delta :text "Meanwhile.")
    (let* ((at (text-property-not-all (point-min) (point-max) 'romacs-block nil))
           (card (get-text-property at 'romacs-block))
           (keys (text-property-any at (point-max) 'romacs-agent-log-keys t)))
      ;; Drawn again, its keys keep their boxes on the very same card.
      (romacs-agent-log-refresh-approval-keys)
      (goto-char keys)
      (should (eq (get-text-property keys 'romacs-block) card))
      (search-forward "allow")
      (should (eq (car (get-text-property (match-beginning 0) 'romacs-block)) card))
      ;; What follows stands a blank line off it.
      (should (string-match-p "deny *\n\nMeanwhile" (shown)))
      ;; Settled, its keys leave no line behind and the card goes quiet.
      (draw :type 'answered :request-id "r" :behavior "deny")
      (should-not (string-search "allow" (shown)))
      (let ((end (next-single-property-change at 'romacs-block)))
        (should-not (string-suffix-p "\n\n" (buffer-substring at end)))
        (should-not (plist-get (cdr (get-text-property at 'romacs-block)) :rail))))))

(ert-deftest romacs-agent-log-cards-hold-how-they-were-answered ()
  ;; Who answered is the card's last line, whether or not words came after it.
  (romacs-agent-log-cards-tests--with
    (draw :type 'approval :request-id "r" :tool "Bash" :input #s(hash-table test equal data ("command" "make")))
    (draw :type 'delta :text "Meanwhile.")
    (draw :type 'attributed :request-id "r" :actor '(:kind "user") :decision "allow")
    (draw :type 'answered :request-id "r" :behavior "allow")
    (goto-char (point-min))
    (search-forward "allowed by you")
    (let ((at (match-beginning 0)))
      (should (eq (get-text-property at 'romacs-block)
                  (get-text-property (text-property-not-all (point-min) (point-max) 'romacs-block nil) 'romacs-block)))
      (should-not (memq 'romacs-agent-log-note (ensure-list (get-text-property at 'face)))))
    (should (string-match-p "allowed by you\n\nMeanwhile" (shown)))
    ;; It asks nothing any more, nor warns.
    (should (string-match-p "^· The agent asked to run Bash:$" (shown)))
    (should-not (string-search "wants to run" (shown)))
    (should-not (string-search "not recorded" (shown)))))

(ert-deftest romacs-agent-log-cards-settle-out-of-the-user-s-narrowing ()
  ;; The user has narrowed to their draft while the card above waits.
  (romacs-agent-log-cards-tests--with
    (draw :type 'approval :request-id "r" :tool "Bash" :input #s(hash-table test equal data ("command" "make")))
    (let ((inhibit-read-only t))
      (goto-char (point-max))
      (insert "my draft"))
    (let ((draft (- (point-max) (length "my draft"))))
      (set-marker romacs-agent-log--input draft)
      (set-marker romacs-agent-log--end draft)
      (narrow-to-region draft (point-max)))
    (draw :type 'attributed :request-id "r" :actor '(:kind "user") :decision "allow")
    (draw :type 'answered :request-id "r" :behavior "allow")
    (should (equal (buffer-string) "my draft"))
    (should-not romacs-agent-log--asks)
    (widen)
    (let ((shown (buffer-substring-no-properties (point-min) (point-max))))
      (should (string-match-p "asked to run Bash" shown))
      (should-not (string-search "wants to run" shown))
      (should (= (how-many "allowed by you" (point-min) (point-max)) 1))
      (should (string-suffix-p "my draft" shown)))))

(ert-deftest romacs-agent-log-cards-keep-code-boxed-when-links-change ()
  ;; Showing links as written draws a card's words again: on the same card,
  ;; the code in them alone on a box of its own.
  (romacs-agent-log-cards-tests--with
    (draw :type 'input :text "x"
          :messages (list (list :from '(:name "peer") :kind "peer"
                                :text "See [a](https://e.org).\n\n```sh\nls\n```\n")))
    (cl-flet ((boxes (words)
                (goto-char (point-min))
                (search-forward words)
                (let ((block (get-text-property (match-beginning 0) 'romacs-block)))
                  (if (eq (car block) 'romacs-block) 1 (length block)))))
      (let ((before (list (boxes "See") (boxes "ls"))))
        (romacs-markdown-toggle-link-display)
        (unwind-protect
            (progn (should (string-search "https://e.org" (shown)))
                   (should (equal (list (boxes "See") (boxes "ls")) before))
                   (should (equal before '(1 2))))
          (romacs-markdown-toggle-link-display))
        (should (equal (list (boxes "See") (boxes "ls")) before))))))

(ert-deftest romacs-agent-log-cards-say-who-and-what-went-wrong ()
  ;; A sender keeps its hue; only what needs seeing to takes a state's tone.
  (romacs-agent-log-cards-tests--with
    (cl-flet ((face-of (words)
                (goto-char (point-min))
                (search-forward words)
                (let ((block (get-text-property (match-beginning 0) 'romacs-block)))
                  (plist-get (cdr (if (eq (car block) 'romacs-block) block (car block))) :face))))
      (draw :type 'input :text "m"
            :messages '((:kind "child" :from (:name "a") :text "one" :wake (:state "completed"))
                        (:kind "child" :from (:name "b") :text "two" :wake (:state "failed"))
                        (:kind "child" :from (:name "a") :text "three")))
      (should (eq (face-of "one") (face-of "three")))
      (should-not (eq (face-of "one") 'romacs-ui-surface-success))
      (should (eq (face-of "two") 'romacs-ui-surface-error)))))

(ert-deftest romacs-agent-log-cards-show-what-was-sent ()
  ;; The words another session got, whichever harness's tool sent them.
  (dolist (tool '("mcp__romacs__romacs_task_send" "SendMessage" "Message subagent"))
    (romacs-agent-log-cards-tests--with
      (draw :type 'tool :state 'started :id "t" :name tool :input #s(hash-table test equal data ("message" "Are you on it?" "to" "b")))
      (should-not (string-search "Are you on it?" (shown)))
      (draw :type 'tool :state 'completed :id "t" :output "{}")
      (goto-char (point-min))
      (search-forward "Are you on it?")
      (should (get-text-property (match-beginning 0) 'romacs-block)))))

(provide 'romacs-agent-log-cards-tests)
;;; romacs-agent-log-cards-tests.el ends here
