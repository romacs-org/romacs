;;; romacs-agent-ring-selection-tests.el --- Selection dividers in native history -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(let ((load-path (cons (file-name-directory load-file-name) load-path)))
  (require 'romacs-agent-ring-tests))

(defun romacs-agent-ring-selection-tests--turn (session control prompt)
  "Finish PROMPT in SESSION and flush both native records through CONTROL."
  (romacs-agent-ring-tests--send-prompt session prompt)
  (romacs-agent-ring-tests--wait
   (lambda () (romacs-agent-ring-tests--snap-has session (concat "reply-" prompt))) 5 prompt)
  (romacs-agent-ring-tests--action control "result")
  (romacs-agent-ring-tests--wait
   (lambda () (equal (gethash "state" (plist-get (romacs-agent--fetch-ring session) :meta)) "idle")) 5 "idle")
  (romacs-agent-ring-tests--action control (concat "flush-" prompt)))

(ert-deftest romacs-agent-ring-selection-survives-native-refill ()
  "A later fully logged turn preserves one divider before the selected prompt."
  (romacs-agent-ring-tests--with-live
   nil
   (lambda (ctx)
     (let ((session (plist-get ctx :session)) (control (plist-get ctx :control))
           (id (plist-get ctx :id)))
       (romacs-agent-ring-selection-tests--turn session control "first")
       (romacs-agent--note session (romacs-mcp--object "type" "selection"
                                                       "from" (romacs-mcp--object "model" "opus")
                                                       "to" (romacs-mcp--object "model" "sonnet" "effort" "low")))
       (romacs-agent-ring-selection-tests--turn session control "second")
       (romacs-agent-ring-selection-tests--turn session control "third")
       (let ((snap (romacs-agent--fetch-ring session)))
         (should-not (plist-get snap :records))
         (should (= (gethash "logEnd" (plist-get snap :meta))
                    (file-attribute-size (file-attributes (plist-get ctx :log))))))
       (dolist (lines '(40 2))
         (let* ((romacs-agent-history-page (cons lines (cdr romacs-agent-history-page)))
                (chat (romacs-agent-ring-tests--board-open id)))
           (with-current-buffer chat
             (when (= lines 2)
               (should romacs-agent-log--from)
               (should-not (string-search "sonnet" (romacs-agent-ring-tests--chat-text chat))))
             (while romacs-agent-log--from (romacs-agent-log-earlier)))
           (romacs-agent-ring-tests--assert-once-in-order
            (romacs-agent-ring-tests--chat-text chat)
            '("❯ first" "reply-first" "opus → sonnet · low" "❯ second" "reply-second" "❯ third" "reply-third"))
           (kill-buffer chat)))))))

(ert-deftest romacs-agent-ring-selection-joins-first-matching-arrival-once ()
  "Keep two switches in order when one native input contains multiple arrivals."
  (let* ((entries (mapcar (lambda (model)
                            (romacs-mcp--object "uuid" "match" "note"
                                                (romacs-mcp--object "type" "selection" "to"
                                                                    (romacs-mcp--object "model" model))))
                          '("first" "second")))
         (index (romacs-agent-log--selection-index (romacs-mcp--object "selections" (vconcat entries))))
         (events '((:type input :uuid "other") (:type arrival :uuid "match") (:type arrival :uuid "match")))
         (page (romacs-agent-history-enrich-page events nil index)))
    (should (equal (mapcar (lambda (event) (plist-get event :type)) page)
                   '(input selection selection arrival arrival)))
    (should (equal (mapcar (lambda (event) (plist-get (plist-get event :to) :model)) page)
                   '(nil "first" "second" nil nil)))))

(provide 'romacs-agent-ring-selection-tests)
;;; romacs-agent-ring-selection-tests.el ends here
