;;; romacs-agent-log-work-tests.el --- Turns and their folded work -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'cl-lib)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-agent-log-width-tests))

;;; Which words stay

(ert-deftest romacs-agent-log-replies-kept-by-each-rule ()
  ;; Each row: what it is of, the turn, what stays while it goes on, and
  ;; once it is over.  A string here is the words themselves, named by it.
  (let* ((answer (concat "The lock is taken twice: once by the reader and once by the timer it starts, "
                         "so the second waits for the first for ever and nothing is drawn."))
         (full (concat answer " Take it once, in the timer: the reader then waits for nothing."))
         (long (string-join (make-list 3 answer) " "))
         (greek (concat "Θα ελέγξω πρώτα το αρχείο και μετά θα τρέξω τις δοκιμές, γιατί το κλείδωμα "
                        "παίρνεται δύο φορές και το δεύτερο περιμένει το πρώτο για πάντα."))
         (narrates (concat "I'll check the reader and the timer it starts next, then run the whole suite again "
                           "to see whether the lock is still taken twice by them.")))
    (pcase-dolist
        (`(,what ,turn ,live ,over)
         `(("the last words" ("Look." (work) "Done." (work)) nil ("Done."))
           ("an answer to what was asked meanwhile" ("Look." (work) (asks) (thinks) "Yes." (work) "Done.") ("Yes.") ("Yes." "Done."))
           ("an answer the user wrote after" (,answer (asks) "Done.") (,answer "Done.") (,answer "Done."))
           ("a sentence the user wrote after" ("Look." (asks) "Done.") ("Done.") ("Done."))
           ("words before a question" ("Which one?" (work) (waits) (work) "Done.") ("Which one?") ("Which one?" "Done."))
           ("words long before a question" ("Look." (work) (work) (waits) "Done.") nil ("Done."))
           ("an answer a session reported after" (,answer (wakes) (work) "Done.") (,answer) (,answer "Done."))
           ("narration a session reported after" (,narrates (wakes) (work) "Done.") nil ("Done."))
           ("another language is no narration" (,greek (wakes) (work) "Done.") (,greek) (,greek "Done."))
           ("an answer before its sign-off" (,full (thinks) "Done.") nil (,full "Done."))
           ("a call between them" (,full (work) "Done.") nil ("Done."))
           ("a call after a long answer" (,long (work) "Done.") nil (,long "Done."))
           ("two calls after a long answer" (,long (work) (work) "Done.") nil ("Done."))
           ("a long text" ("Look." ,(concat long " " answer) (work) (work) "Done.")
            (,(concat long " " answer)) (,(concat long " " answer) "Done."))
           ("what its harness marks" ((says a ,(concat long " " answer) . t) (work) "Done.") nil ("Done."))
           ("an answer its harness marks" ((asks) (says a "Yes." . t) (work) "Done.") (a) (a "Done."))
           ("no words" ((work) (thinks)) nil nil)))
      (let ((entries (mapcar (lambda (entry) (if (stringp entry) (list 'says entry entry) entry)) turn)))
        (should (equal (list what live over)
                       (list what (romacs-agent-log-replies-kept entries) (romacs-agent-log-replies-kept entries t))))))))

;;; The page

(defun romacs-agent-log-work-tests--page ()
  "What shows of the current chat's transcript, its rules left out."
  (let ((parts nil))
    (cl-loop for at = (point-min) then next while (< at romacs-agent-log--end)
             for next = (min (next-single-char-property-change at 'invisible) romacs-agent-log--end)
             unless (invisible-p at) do (push (buffer-substring-no-properties at next) parts))
    (apply #'concat (nreverse parts))))

(defun romacs-agent-log-work-tests--says (pattern)
  "Whether the page is PATTERN, a regexp, from its start to its end."
  (let ((page (romacs-agent-log-work-tests--page)))
    (or (string-match-p (concat "\\`" pattern "\n*\\'") page) (progn (message "Page: %S" page) nil))))

(defmacro romacs-agent-log-work-tests--with (&rest body)
  "BODY in a chat, where `draw' draws an event, `say' what the agent says and
`call' a call of its Edit tool on a file, which ends well unless told not to."
  (declare (indent 0))
  `(romacs-agent-log-tests--with
     (setq default-directory "/work/")
     (cl-flet* ((say (text) (draw :type 'delta :text text) (draw :type 'message-end))
                (begin (id file) (draw :type 'tool :state 'started :id id :name "Edit"
                                       :input (romacs-agent-log-tests--input
                                               "file_path" (concat "/work/" file) "old_string" "a\nb" "new_string" "c")))
                (call (id file &optional state) (begin id file)
                      (draw :type 'tool :state (or state 'completed) :id id :output "ok")))
       (ignore #'say #'begin #'call)
       ,@body)))

;; Defect: the turn that is over shows all its work, or its answer is under
;; what came of it, or a failed edit is counted as a change.
(ert-deftest romacs-agent-log-work-folds-when-the-turn-ends ()
  (romacs-agent-log-work-tests--with
    (draw :type 'input :text "Fix it")
    (say "I look.")
    (dolist (id '("1" "2" "3" "4")) (call id "a.el"))
    (call "5" "b.el" 'failed)
    ;; What is under way: what was said last and the last rows.
    (should (romacs-agent-log-work-tests--says "Fix it\n\n▾ Work .*5.*\n\nI look\\.\n\n\\(?:.*a\\.el.*\n\\)\\{2\\}.*b\\.el.*"))
    (say "Fixed.")
    (draw :type 'done :duration 9)
    (should (romacs-agent-log-work-tests--says "Fix it\n\n▸ Work .*5.*9s\n\nFixed\\.\n\nM a\\.el .*\\+4 −8.*"))
    ;; Search opens it, and the whole is there in its order.
    (goto-char (point-min))
    (search-forward "I look")
    (let ((overlay (seq-find (lambda (it) (overlay-get it 'isearch-open-invisible)) (overlays-at (1- (point))))))
      (funcall (overlay-get overlay 'isearch-open-invisible) overlay))
    (should (romacs-agent-log-work-tests--says
             "Fix it\n\n▾ Work .*\n\nI look\\.\n\n\\(?:.*a\\.el.*\n\\)\\{4\\}.*b\\.el\\(?:.*\n\\)*Fixed\\.\n\nM a\\.el .*"))
    (goto-char (point-min))
    (search-forward "Work")
    (romacs-agent-log-open)
    (should-not (string-search "I look" (romacs-agent-log-work-tests--page)))))

;; Defect: a turn cut short stays open for good, and the next ask is drawn in it.
(ert-deftest romacs-agent-log-work-ends-however-the-turn-does ()
  (dolist (end '((:type done :interrupted t) (:type exit :status 137) nil))
    (romacs-agent-log-work-tests--with
      (draw :type 'input :text "Fix it")
      (say "I look.")
      (begin "1" "a.el")
      (when end (apply #'draw end))
      (draw :type 'input :text "Next")
      (say "Second.")
      (let ((page (romacs-agent-log-work-tests--page)))
        (should (string-match-p "▸ Work .*1" page))
        (should-not (string-search "a.el" page))
        (should (string-match-p "Next\n\n *\n\nSecond" page))
        (should (string-search "I look." page))
        ;; Why it stopped stays on the page.
        (when (eq (plist-get end :type) 'exit) (should (string-search "harness exited (137)" page))))
      ;; What the call says yet, and what came of it, belongs to its turn.
      (draw :type 'tool :state 'completed :id "1" :output "late")
      (let ((page (romacs-agent-log-work-tests--page)))
        (should-not (string-search "late" page))
        (should (string-match-p "\n\nM a\\.el .*\n\nNext\n" page))))))

;; Defect: a cut failure's outcome overlaps the failure or leaves two blank
;; rows before the next prompt or the composer.
(ert-deftest romacs-agent-log-work-failed-turn-outcome-keeps-one-gap ()
  (let* ((input (romacs-agent-log-tests--input "file_path" "/work/a.el" "old_string" "a" "new_string" "b"))
         (start (list :type 'tool :state 'started :name "Edit" :id "1" :input input))
         (finish '(:type tool :state completed :id "1" :output "ok")))
    (cl-flet ((render (cut late end next)
                (romacs-agent-log-work-tests--with
                  (cl-flet ((earlier ()
                              (romacs-agent-log-draw session '(:type input :text "Fix it"))
                              (unless late (romacs-agent-log-draw session start) (romacs-agent-log-draw session finish))))
                    (if cut (setq romacs-agent-log--from 'transcript) (earlier))
                    (when late (apply #'draw start))
                    (apply #'draw end)
                    (when next (apply #'draw next))
                    (when late
                      (apply #'draw finish)
                      (let ((shows (romacs-agent-log-work-shows (car romacs-agent-log-work--over))))
                        (should (< (cadar shows) (caadr shows)))))
                    (when cut (romacs-agent-log--draw-above session nil #'earlier))
                    (list (romacs-agent-log-work-tests--page) (get-text-property romacs-agent-log--end 'invisible))))))
      (dolist (late '(nil t))
        (dolist (end '((:type done :error t :reason "Failed") (:type done :interrupted t)))
          (dolist (next '(nil (:type input :text "Next") (:type arrival :from "peer" :text "Built.")))
            (should (equal (render nil late end next) (render t late end next)))))))))

;; Defect: a message sent meanwhile ends the turn, or it or its answer is hidden.
(ert-deftest romacs-agent-log-work-keeps-what-was-asked-meanwhile ()
  (romacs-agent-log-work-tests--with
    (draw :type 'input :text "Fix it")
    (call "1" "a.el" 'failed)
    (draw :type 'input :text "And b?" :steer t)
    (say "Also b.")
    (call "2" "b.el" 'failed)
    (draw :type 'arrival :from "peer" :text "Built.")
    (say "Fixed.")
    (draw :type 'done :duration 9)
    (should (romacs-agent-log-work-tests--says "Fix it\n\n▸ Work .*2.*9s\n\n. And b\\?\n\nAlso b\\.\n\nFixed\\."))))

;; Defect: what waits for the user is folded away with the calls around it.
(ert-deftest romacs-agent-log-work-shows-what-waits-for-the-user ()
  (romacs-agent-log-work-tests--with
    (draw :type 'input :text "Fix it")
    (call "0" "a.el")
    (draw :type 'approval :request-id "p" :tool "Bash" :input (romacs-agent-log-tests--input "command" "rm x"))
    (dolist (id '("1" "2" "3" "4")) (call id "a.el"))
    (should (string-search "rm x" (romacs-agent-log-work-tests--page)))
    (draw :type 'answered :request-id "p" :behavior "allow")
    (call "5" "a.el")
    (should-not (string-search "rm x" (romacs-agent-log-work-tests--page)))))

;; Defect: the text a reader has before them goes when the turn ends, or
;; the rows above it that did not show come back and push it down.
(ert-deftest romacs-agent-log-work-does-not-fold-under-its-reader ()
  (romacs-agent-log-width-tests--shown
    (cl-flet ((draw (&rest event) (romacs-agent-log-draw session event) (romacs-agent-log--separator)))
      (draw :type 'input :text "Fix it")
      (draw :type 'delta :text "I look.")
      (draw :type 'message-end)
      (dolist (id '("1" "2" "3" "4"))
        (draw :type 'tool :state 'started :id id :name "Bash" :input (romacs-agent-log-tests--input "command" (concat "ls " id))))
      (goto-char (point-min))
      (search-forward "I look")
      (run-hooks 'post-command-hook)
      (draw :type 'delta :text "Fixed.")
      (draw :type 'done :duration 9)
      (should (string-match-p "I look\\.\n\n\\$ ls 2\n\\$ ls 3\n\\$ ls 4\n\nFixed\\." (romacs-agent-log-work-tests--page)))
      ;; It folds once they are gone.
      (goto-char (point-max))
      (draw :type 'input :text "Next")
      (should-not (string-search "I look." (romacs-agent-log-work-tests--page))))))

;; Defect: turns of an earlier page put above come without their folds, or
;; those hide what is under them.
(ert-deftest romacs-agent-log-work-folds-in-an-earlier-page ()
  (romacs-agent-log-work-tests--with
    (draw :type 'input :text "Now")
    (say "Second.")
    (romacs-agent-log--draw-above
     session nil
     (lambda ()
       (dolist (event `((:type input :text "Before") (:type delta :text "I look.") (:type message-end)
                        (:type tool :state started :id "1" :name "Bash" :input ,(romacs-agent-log-tests--input "command" "ls"))
                        (:type delta :text "First.") (:type message-end) (:type done :duration 9)))
         (romacs-agent-log-draw session event))))
    (should (romacs-agent-log-work-tests--says "Before\n\n▸ Work .*9s\n\nFirst\\.\n\nNow\n\n.*\n\nSecond\\."))
    (goto-char (point-min))
    (search-forward "Work")
    (romacs-agent-log-open)
    (should (string-search "I look." (romacs-agent-log-work-tests--page)))))

;; Defect: a turn read a page at a time is a turn a page, each with a line
;; of its own, and what came of it says the last page's changes alone.
(ert-deftest romacs-agent-log-work-is-one-turn-over-its-pages ()
  (dolist (ends '(t nil))
    (romacs-agent-log-work-tests--with
      (call "9" "a.el")
      (say "Fixed.")
      (when ends (draw :type 'done :duration 9))
      (cl-flet ((edit (id file) `((:type tool :state started :id ,id :name "Edit"
                                         :input ,(romacs-agent-log-tests--input "file_path" file "old_string" "a\nb" "new_string" "c"))
                                  (:type tool :state completed :id ,id :output "ok"))))
        (dolist (page `(((:type delta :text "Then b.") (:type message-end) ,@(edit "2" "/work/b.el"))
                        ((:type input :text "Fix it") ,@(edit "1" "/work/a.el"))))
          (romacs-agent-log--draw-above
           session nil (lambda () (dolist (event page) (romacs-agent-log-draw session event))))))
      (unless ends (draw :type 'done :duration 9))
      (should (romacs-agent-log-work-tests--says
               "Fix it\n\n▸ Work .*3.*9s\n\nFixed\\.\n\nM a\\.el .*\\+2 −4.*\nM b\\.el .*\\+1 −2.*"))
      (romacs-agent-log-test-unfold)
      (should (romacs-agent-log-work-tests--says
               "Fix it\n\n▾ Work .*\n\n.*a\\.el.*\n\nThen b\\.\n\n.*b\\.el.*\n.*a\\.el.*\n\nFixed\\.\n\nM a.*\nM b.*")))))

;; Defect: that a question the user left was not answered is folded away.
(ert-deftest romacs-agent-log-work-says-what-was-left-unanswered ()
  (romacs-agent-log-work-tests--with
    (draw :type 'input :text "Fix it")
    (call "1" "a.el")
    (draw :type 'approval :request-id "p" :tool "Bash" :input (romacs-agent-log-tests--input "command" "rm x"))
    (say "Done.")
    (draw :type 'exit :status 137)
    (let ((page (romacs-agent-log-work-tests--page)))
      (should (string-search "the harness exited with it unanswered" page))
      (should-not (string-search "rm x" page)))))

;; Defect: the same, said once its host lets go of the request, a turn later.
(ert-deftest romacs-agent-log-work-says-what-was-left-unanswered-late ()
  (romacs-agent-log-work-tests--with
    (let ((waits (make-hash-table :test #'equal)))
      (puthash "p" (list :tool "Bash") waits)
      (cl-letf (((symbol-function 'romacs-agent-log-source-approvals) (lambda (&rest _) waits)))
        (draw :type 'input :text "Fix it")
        (call "1" "a.el")
        (draw :type 'approval :request-id "p" :tool "Bash" :input (romacs-agent-log-tests--input "command" "rm x"))
        (say "Done.")
        (draw :type 'exit :status 137)
        (draw :type 'input :text "Next")
        (say "Second.")
        (remhash "p" waits)
        (romacs-agent-log--sync-asks session)
        (draw :type 'done :duration 9)
        (should (romacs-agent-log-work-tests--says
                 "Fix it\n\n▸ Work .*1.*\n\n.*rm x\n\nDone\\.\n· the harness exited with it unanswered\n· harness exited (137)\n\nNext\n\n.*9s\n\nSecond\\."))))))

;; Defect: what the agent answers a message sent before it began is folded.
(ert-deftest romacs-agent-log-work-keeps-what-was-asked-at-once ()
  (dolist (ahead '(nil t))
    (romacs-agent-log-work-tests--with
      (draw :type 'input :text "Do it")
      (when ahead
        (romacs-agent-log-ahead-draw "d" "And b?" (lambda () (romacs-agent-log--prompt '(:type input :text "And b?" :steer t)))))
      (draw :type 'input :text "And b?" :steer t :queued (and ahead "d"))
      (say "Yes, b.")
      (call "1" "b.el" 'failed)
      (say "Finished.")
      (draw :type 'done :duration 9)
      (should (romacs-agent-log-work-tests--says "Do it\n\n▸ Work .*1.*9s\n\n. And b\\?\n\nYes, b\\.\n\nFinished\\.")))))

;; Defect: while a reader selects in the work, each word said reads all of it.
(ert-deftest romacs-agent-log-work-reads-what-came-once ()
  (cl-flet ((read (calls)
              (let ((entries 0) (rule (symbol-function 'romacs-agent-log-replies-kept)))
                (romacs-agent-log-work-tests--with
                  (draw :type 'input :text "Fix it")
                  (say "I look.")
                  (dotimes (n calls) (call (number-to-string n) "a.el"))
                  (set-mark (point-min))
                  (goto-char romacs-agent-log--end)
                  (activate-mark)
                  (cl-letf (((symbol-function 'romacs-agent-log-replies-kept)
                             (lambda (turn &rest over) (cl-incf entries (length turn)) (apply rule turn over))))
                    (dotimes (_ 50) (draw :type 'delta :text "word ")))
                  entries))))
    (should (<= 1 (read 60) 6))))

;; Defect: what a subagent changes once the next turn began is told as that one's.
(ert-deftest romacs-agent-log-work-counts-a-subagent-in-the-turn-that-sent-it ()
  (romacs-agent-log-work-tests--with
    (draw :type 'input :text "Send it")
    (draw :type 'tool :state 'started :id "s" :name "Agent" :input (romacs-agent-log-tests--input "description" "Fixer"))
    (say "Sent.")
    (draw :type 'done :duration 9)
    (draw :type 'input :text "Next")
    (say "Second.")
    (draw :type 'tool :state 'started :id "c" :parent "s" :name "Edit"
          :input (romacs-agent-log-tests--input "file_path" "/work/a.el" "old_string" "a\nb" "new_string" "c"))
    (draw :type 'tool :state 'completed :id "c" :parent "s" :output "ok")
    (draw :type 'done :duration 8)
    (should (romacs-agent-log-work-tests--says
             "Send it\n\n▸ Work .*9s\n\nSent\\.\n\nM a\\.el .*\n\nNext\n\n.*8s\n\nSecond\\."))))

;; Defect: a turn that went on over a second message shows of its files what
;; changed since that one alone.
(ert-deftest romacs-agent-log-work-shows-a-file-over-its-whole-turn ()
  (romacs-agent-log-work-tests--with
    (draw :type 'input :text "Fix it" :request 1)
    (call "1" "first.el")
    (draw :type 'input :text "And b?" :steer t :request 2)
    (call "2" "second.el")
    (draw :type 'done :duration 9)
    (let ((shown nil))
      (cl-letf (((symbol-function 'romacs-agent-diff--checkpoints)
                 (lambda (_) '((1 start "a" "/work/") (2 start "b" "/work/") (2 end "c" "/work/") (3 start "d" "/work/"))))
                ((symbol-function 'romacs-agent-diff-shows-p) #'always)
                ((symbol-function 'romacs-agent-diff--show)
                 (lambda (_ _ from to &optional file) (push (list from to file) shown))))
        (dolist (file '("first.el" "second.el"))
          (goto-char (point-max))
          (search-backward (concat "M " file))
          (romacs-agent-log-open)))
      (should (equal shown '(("a" "c" "/work/second.el") ("a" "c" "/work/first.el")))))))

;; Defect: a turn whose reader stayed over the end of the next never folds.
(ert-deftest romacs-agent-log-work-folds-each-turn-its-reader-left ()
  (romacs-agent-log-width-tests--shown
    (cl-flet ((draw (&rest event) (romacs-agent-log-draw session event) (romacs-agent-log--separator)))
      (dolist (n '("1" "2"))
        (draw :type 'input :text (concat "Ask " n))
        (draw :type 'delta :text (concat "I look " n "."))
        (draw :type 'message-end)
        (draw :type 'tool :state 'started :id n :name "Bash" :input (romacs-agent-log-tests--input "command" "ls"))
        (when (equal n "1")
          (goto-char (point-min))
          (search-forward "I look")
          (run-hooks 'post-command-hook))
        (draw :type 'delta :text "Done.")
        (draw :type 'done :duration 9))
      (should (string-search "I look 1." (romacs-agent-log-work-tests--page)))
      (goto-char (point-max))
      (run-hooks 'post-command-hook)
      (draw :type 'input :text "Next")
      (should-not (string-search "I look" (romacs-agent-log-work-tests--page))))))

;; Defect: work closed in one window leaves another inside the hidden text.
(ert-deftest romacs-agent-log-work-closes-in-every-window ()
  (romacs-agent-log-width-tests--shown
    (cl-flet ((draw (&rest event) (romacs-agent-log-draw session event) (romacs-agent-log--separator)))
      (draw :type 'input :text "Fix it")
      (dotimes (n 9)
        (draw :type 'tool :state 'started :id (number-to-string n) :name "Bash" :input (romacs-agent-log-tests--input "command" "ls")))
      (draw :type 'delta :text "Done.")
      (draw :type 'done :duration 9)
      (goto-char (point-min))
      (search-forward "Work")
      (romacs-agent-log-open)
      (let ((other (split-window)) (head (point)))
        (set-window-start other (pos-bol 6))
        (set-window-point other (pos-bol 8))
        (romacs-agent-log-open)
        (should (= (window-point other) head))
        (should-not (invisible-p (window-start other)))))))

;; Defect: a turn that two pages have shows other words than one read whole:
;; its answer is folded, a call is counted twice or the clock starts anew.
(ert-deftest romacs-agent-log-work-reads-the-same-wherever-it-is-cut ()
  (cl-flet* ((says (text &optional commentary) `((:type delta :text ,text) (:type message-end :commentary ,commentary)))
             (begins (id) `((:type tool :state started :id ,id :name "Edit"
                                   :input ,(romacs-agent-log-tests--input "file_path" (concat "/work/" id ".el") "old_string" "a\nb" "new_string" "c"))))
             (ends (id) `((:type tool :state completed :id ,id :output "ok")))
             (draw-all (session records) (dolist (record records) (dolist (event record) (romacs-agent-log-draw session event)))))
    (dolist (ended '(t nil))
      (let ((records `(((:type input :text "Fix it")) ,(says "I look." t) ,(begins "1") ,(ends "1")
                       ((:type input :text "And b?" :steer t)) ,(says "Also b.") ,(begins "2") ,(begins "3") ,(ends "2") ,(ends "3")
                       ((:type status :text "retrying"))
                       ,(says (string-join (make-list 8 "The lock was taken twice, by the reader and by its timer.") " "))
                       ,(begins "4") ,(ends "4") ,(says "Fixed.")
                       ,@(and ended '(((:type done :duration 9))))))
            (whole nil))
        ;; The first words and the next call fall on opposite sides of a minute.
        (setq records (cl-loop for record in records for time from 1700000038
                               collect (mapcar (lambda (event) (cl-list* :time time event)) record)))
        (dotimes (cut (length records))
          (romacs-agent-log-work-tests--with
            (when (> cut 0) (setq romacs-agent-log--from 'transcript))
            (romacs-agent-log-work-at-once (draw-all session (nthcdr cut records)))
            (when (> cut 0)
              (romacs-agent-log--draw-above session nil (lambda () (draw-all session (take cut records)))))
            ;; In the work what a call said on the later page has a row of its own.
            (let ((page (list (romacs-agent-log-work-tests--page)
                              (progn (romacs-agent-log-test-unfold)
                                     (replace-regexp-in-string "^· tool ended.*\n\\|^\n" "" (romacs-agent-log-work-tests--page))))))
              (if whole (should (equal (list cut page) (list cut whole)))
                (should (string-match-p (if ended "Also b\\.\n\nThe lock .*\n\nFixed\\." "Also b\\.\n\nFixed\\.") (car page)))
                (setq whole page)))))))))

;; Defect: a turn that a report began is taken for the end of the turn
;; before it, on an earlier page, whose answer is then folded away.
(ert-deftest romacs-agent-log-work-begins-anew-at-a-report ()
  (romacs-agent-log-work-tests--with
    (setq romacs-agent-log--from 'transcript)
    (draw :type 'arrival :from "peer" :text "Built.")
    (call "2" "b.el" 'failed)
    (say "Second.")
    (draw :type 'done :duration 9)
    (romacs-agent-log--draw-above
     session nil
     (lambda ()
       (dolist (event '((:type input :text "Fix it") (:type delta :text "First.") (:type message-end)))
         (romacs-agent-log-draw session event))))
    (should (romacs-agent-log-work-tests--says "Fix it\n\n.*\n\nFirst\\.\n+.*peer.*\n\\(?:.*\n\\)*▸ Work .*1.*9s\n\nSecond\\."))))

;; Defect: of an answer that two pages have only the later half shows.
(ert-deftest romacs-agent-log-work-shows-a-message-cut-by-a-page-whole ()
  (dolist (ends '(t nil))
    (romacs-agent-log-work-tests--with
      (setq romacs-agent-log--from 'transcript)
      (draw :type 'delta :message "m" :text "Tests finished.")
      (draw :type 'message-end :message "m")
      (when ends (draw :type 'done :duration 9))
      (romacs-agent-log--draw-above
       session nil
       (lambda ()
         (dolist (event `((:type input :text "Fix it")
                          (:type delta :message "l" :text "I look.") (:type message-end :message "l")
                          (:type tool :state started :id "1" :name "Bash" :input ,(romacs-agent-log-tests--input "command" "ls"))
                          (:type delta :message "m" :text "Do not deploy. ")))
           (romacs-agent-log-draw session event))))
      (unless ends (draw :type 'done :duration 9))
      (should (romacs-agent-log-work-tests--says "Fix it\n\n▸ Work .*1.*9s\n\nDo not deploy\\. ?\nTests finished\\.")))))

(defun romacs-agent-log-work-tests--codex (offset phase text)
  "Draw a Codex reply at OFFSET with PHASE and TEXT in the current chat."
  (let* ((body (romacs-agent-log-tests--input "type" "output_text" "text" text))
         (payload (romacs-agent-log-tests--input "type" "message" "role" "assistant" "phase" phase "content" (vector body)))
         (line (json-serialize (romacs-agent-log-tests--input "type" "response_item" "payload" payload))))
    (dolist (event (romacs-agent-history-decode-page 'codex (list (list 'line 0 offset line)) :above t :below t))
      (romacs-agent-log-draw romacs-agent-log--session event))))

(ert-deftest romacs-agent-log-work-keeps-short-finals-around-a-steer ()
  (romacs-agent-log-work-tests--with
    (setf (romacs-agent-harness session) 'codex)
    (draw :type 'input :text "Count")
    (romacs-agent-log-work-tests--codex 100 "commentary" "Checking.")
    (romacs-agent-log-work-tests--codex 300 "final_answer" "One.")
    (draw :type 'input :text "Next" :steer t)
    (romacs-agent-log-work-tests--codex 600 "final_answer" "Two.")
    (draw :type 'done)
    (goto-char (point-min))
    (should (invisible-p (1- (search-forward "Checking."))))
    (dolist (text '("One." "Next" "Two."))
      (should-not (invisible-p (1- (search-forward text)))))))

(ert-deftest romacs-agent-log-work-keeps-codex-page-replies-distinct ()
  (romacs-agent-log-work-tests--with
    (setf (romacs-agent-harness session) 'codex)
    (setq romacs-agent-log--from 'transcript)
    (romacs-agent-log-work-tests--codex 300 "final_answer" "Fixed.")
    (draw :type 'done)
    (romacs-agent-log--draw-above
     session nil
     (lambda ()
       (romacs-agent-log-draw session '(:type input :text "Fix it"))
       (romacs-agent-log-work-tests--codex 100 "commentary" "Checking.")))
    (goto-char (point-min))
    (should (invisible-p (1- (search-forward "Checking."))))
    (should-not (invisible-p (1- (search-forward "Fixed."))))))

(ert-deftest romacs-agent-log-work-keeps-claude-root-across-child-output ()
  (romacs-agent-log-work-tests--with
    (setq romacs-agent-log--from 'transcript)
    (draw :type 'delta :message "root" :text "Tests finished.")
    (draw :type 'message-end :message "root")
    (draw :type 'done)
    (romacs-agent-log--draw-above
     session nil
     (lambda ()
       (romacs-agent-log-draw session '(:type input :text "Check release"))
       (romacs-agent-log-draw session '(:type tool :state started :id "a" :name "Agent"))
       (romacs-agent-log-draw session '(:type delta :message "root" :text "Do not deploy."))
       (let* ((block (romacs-agent-log-tests--input "type" "text" "text" "Child result."))
              (child (romacs-agent-log-tests--input "id" "child" "content" (vector block))))
         (dolist (event (romacs-agent--claude-message-events child "a" nil))
           (romacs-agent-log-draw session event)))))
    (goto-char (point-min))
    (should (invisible-p (1- (search-forward "Child result."))))
    (should-not (invisible-p (1- (search-forward "Do not deploy."))))
    (should-not (invisible-p (1- (search-forward "Tests finished."))))))

;; Defect: a call that says its input again as it ends is counted twice when
;; a page ends in it.
(ert-deftest romacs-agent-log-work-counts-a-call-cut-by-a-page-once ()
  (romacs-agent-log-work-tests--with
    (let ((input (romacs-agent-log-tests--input "file_path" "/work/a.el" "old_string" "a\nb" "new_string" "c")))
      (setq romacs-agent-log--from 'transcript)
      (draw :type 'tool :state 'completed :id "1" :name "Edit" :input input :output "ok")
      (call "2" "a.el")
      (draw :type 'done :duration 9)
      (romacs-agent-log--draw-above
       session nil
       (lambda ()
         (dolist (event `((:type input :text "Fix it") (:type tool :state started :id "1" :name "Edit" :input ,input)))
           (romacs-agent-log-draw session event)))))
    (should (romacs-agent-log-work-tests--says "Fix it\n\n▸ Work .*2.*9s\n\nM a\\.el .*\\+2 −4.*"))))

;; Defect: a chat opened while a turn goes on shows all its work until the
;; next event.
(ert-deftest romacs-agent-log-work-drawn-at-once-shows-its-last-rows ()
  (romacs-agent-log-work-tests--with
    (romacs-agent-log-work-at-once
      (draw :type 'input :text "Fix it")
      (dolist (id '("1" "2" "3" "4" "5")) (call id (concat id ".el"))))
    (should (romacs-agent-log-work-tests--says "Fix it\n\n▾ Work .*5.*\n\n.*3\\.el.*\n.*4\\.el.*\n.*5\\.el.*"))))

;; Defect: in a narrow window the lines a file or a call changed are cut
;; off its row, or wrap under it.
(ert-deftest romacs-agent-log-work-rows-keep-their-counts-when-cut ()
  (romacs-agent-log-work-tests--with
    (cl-letf (((symbol-function 'romacs-agent-log-fit--window-width) (lambda () 40)))
      (call "1" "a/long/way/down/to/a/file/in/this/project.el")
      (draw :type 'done :duration 9)
      (romacs-agent-log-test-unfold)
      (let ((call (text-property-any (point-min) romacs-agent-log--end 'romacs-agent-log-cut t))
            (file (text-property-not-all (point-min) romacs-agent-log--end 'romacs-agent-log-outcome nil)))
        (should call)
        (goto-char (next-single-property-change call 'romacs-agent-log-cut))
        (should (looking-at " +\\+1 −2"))
        (goto-char file)
        (let ((cut (text-property-not-all file (pos-eol) 'display nil)))
          (should (equal (get-text-property cut 'display) "…")))
        (should (search-forward "+1 −2" (pos-eol) t))
        (should-not (get-text-property (1- (point)) 'display))
        (should (equal (get-text-property (1- (pos-eol)) 'display) ""))))))

(ert-deftest romacs-agent-log-work-file-bars-stay-aligned-on-resize ()
  (romacs-agent-log-work-tests--with
    (call "1" "a/long/way/down/to/a/file/in/this/project.el")
    (dotimes (i 10) (call (number-to-string (+ 2 i)) "b.el"))
    (draw :type 'done :duration 9)
    (dolist (width '(48 42 100))
      (romacs-agent-log-fit--range (cons (point-min) romacs-agent-log--end) width)
      (let ((at (point-min)) starts)
        (while (setq at (text-property-not-all at romacs-agent-log--end 'romacs-agent-log-outcome nil))
          (let ((tick (buffer-modified-tick)))
            (romacs-agent-log--fit-row at width)
            (should (= tick (buffer-modified-tick))))
          (goto-char at)
          (let ((end (pos-eol)))
            (search-forward "■" end)
            (let* ((bar (1- (point)))
                   (pad (text-property-any at bar 'vc-file-part 'pad))
                   (align (and pad (get-text-property pad 'display))))
              (should (= (- end bar) 5))
              (dotimes (i 5)
                (should (equal (get-text-property (+ bar i) 'display) (and (= width 42) ""))))
              (push (if align (+ (nth 2 align) (- bar (next-single-property-change pad 'vc-file-part)))
                      (- bar at)) starts))
            (setq at (1+ end))))
        (should (length= starts 2))
        (should (= (car starts) (cadr starts)))
        (should (< (car starts) width))))))

;; Defect: Codex says which of its words are the answer, and it is not read.
(ert-deftest romacs-agent-log-work-codex-marks-its-commentary ()
  (cl-flet ((ends (phase)
              (let ((item (romacs-agent-log-tests--input "id" "m" "type" "agentMessage" "text" "Hi" "phase" phase)))
                (plist-get (seq-find (lambda (event) (eq (plist-get event :type) 'message-end))
                                     (romacs-agent--codex-decode-item "agentMessage" "m" item t nil))
                           :commentary))))
    (should (ends "commentary"))
    (should-not (ends "final_answer"))))

;; Defect: a Write overwriting an existing file reported every written line
;; as added and zero deleted (e.g. "+36 −0" when shrinking a 73-line file).
(ert-deftest romacs-agent-log-tally-write-counts-only-create-and-append ()
  (require 'romacs-agent-agy-tools)
  (cl-flet ((entry (input output &optional prior)
              (let ((tally (or prior (romacs-agent-log-tally-make))))
                (romacs-agent-log-tally-call tally input output)
                tally))
            (file-of (tally path)
              (seq-find (lambda (f) (equal (plist-get f :file) path))
                        (romacs-agent-log-tally-files tally)))
            (row-text (tally path)
              (substring-no-properties
               (car (seq-filter (lambda (r) (equal (get-text-property 0 'romacs-agent-log-outcome r)
                                                   (cons 'file path)))
                                (romacs-agent-log-tally-rows tally "/w/"))))))
    ;; Agy: Overwrite says "Created file." too; it must not invent +N −0.
    (let* ((over (cadr (romacs-agent--agy-tool
                        (romacs-agent-log-tests--input
                         "title" "write_file"
                         "rawInput" (romacs-agent-log-tests--input
                                     "Path" "/w/a.el" "Content" "1\n2\n" "Overwrite" t)))))
           (app (cadr (romacs-agent--agy-tool
                       (romacs-agent-log-tests--input
                        "title" "write_file"
                        "rawInput" (romacs-agent-log-tests--input
                                    "Path" "/w/b.el" "Content" "1\n2\n" "Append" t)))))
           (mk (cadr (romacs-agent--agy-tool
                      (romacs-agent-log-tests--input
                       "title" "write_file"
                       "rawInput" (romacs-agent-log-tests--input
                                   "Path" "/w/new.el" "Content" "1\n2\n")))))
           (tally (entry over "Created file.")))
      (should (equal (plist-get (file-of tally "/w/a.el") :status) 'modified))
      (should-not (plist-get (file-of tally "/w/a.el") :added))
      (should-not (plist-get (file-of tally "/w/a.el") :deleted))
      (should-not (romacs-agent-log-tally-counts tally))
      (should (equal (row-text tally "/w/a.el") "M a.el"))
      ;; Empty output does not prove creation either.
      (let ((empty (entry mk "")))
        (should (equal (plist-get (file-of empty "/w/new.el") :status) 'modified))
        (should-not (plist-get (file-of empty "/w/new.el") :added)))
      ;; Append genuinely adds lines with 0 deletions.
      (let ((at (entry app "Created file.")))
        (should (equal (plist-get (file-of at "/w/b.el") :status) 'modified))
        (should (= (plist-get (file-of at "/w/b.el") :added) 2))
        (should (= (plist-get (file-of at "/w/b.el") :deleted) 0)))
      ;; Create genuinely adds lines with 0 deletions.
      (let ((ct (entry mk "Created file.")))
        (should (equal (plist-get (file-of ct "/w/new.el") :status) 'added))
        (should (= (plist-get (file-of ct "/w/new.el") :added) 2))
        (should (= (plist-get (file-of ct "/w/new.el") :deleted) 0)))
      ;; Live Agy ACP sends rawOutput {} and a type=diff content entry, with
      ;; oldText only on overwrite.
      (let* ((diff-new (cadr (romacs-agent--agy-tool
                              (romacs-agent-log-tests--input
                               "title" "write_file"
                               "rawInput" (romacs-agent-log-tests--input
                                           "Path" "/w/new.el" "Content" "1\n2\n")
                               "content" (vector (romacs-agent-log-tests--input
                                                  "type" "diff" "newText" "1\n2\n"))))))
             (diff-old (cadr (romacs-agent--agy-tool
                              (romacs-agent-log-tests--input
                               "title" "write_file"
                               "rawInput" (romacs-agent-log-tests--input
                                           "Path" "/w/a.el" "Content" "1\n2\n")
                               "content" (vector (romacs-agent-log-tests--input
                                                  "type" "diff" "oldText" "old\n" "newText" "1\n2\n"))))))
             (ct (entry diff-new "{}"))
             (ot (entry diff-old "{}")))
        (should (equal (plist-get (file-of ct "/w/new.el") :status) 'added))
        (should (= (plist-get (file-of ct "/w/new.el") :added) 2))
        (should (= (plist-get (file-of ct "/w/new.el") :deleted) 0))
        (should (equal (plist-get (file-of ot "/w/a.el") :status) 'modified))
        (should-not (plist-get (file-of ot "/w/a.el") :added))
        (should (equal (row-text ot "/w/a.el") "M a.el"))))
    ;; Claude: created vs updated.
    (let* ((write (romacs-agent-log-tests--input "file_path" "/w/c.el" "content" "x\ny\n"))
           (created (entry write "File created successfully at: /w/c.el"))
           (updated (entry write "The file /w/c.el has been updated successfully.")))
      (should (equal (plist-get (file-of created "/w/c.el") :status) 'added))
      (should (= (plist-get (file-of created "/w/c.el") :added) 2))
      (should (equal (plist-get (file-of updated "/w/c.el") :status) 'modified))
      (should-not (plist-get (file-of updated "/w/c.el") :added))
      (should (equal (row-text updated "/w/c.el") "M c.el")))
    ;; Overwriting a file after editing it clears its counts; editing another
    ;; keeps the other file's counts while leaving the turn total unknown.
    (let* ((tally (entry (romacs-agent-log-tests--input
                          "file_path" "/w/c.el" "old_string" "1\n2\n" "new_string" "1\n")
                         "ok"))
           (tally (entry (romacs-agent-log-tests--input
                          "file_path" "/w/d.el" "old_string" "1\n" "new_string" "1\n2\n")
                         "ok" tally)))
      (entry (romacs-agent-log-tests--input "file_path" "/w/c.el" "content" "z\n")
             "The file /w/c.el has been updated successfully." tally)
      (should-not (plist-get (file-of tally "/w/c.el") :added))
      (should (= (plist-get (file-of tally "/w/d.el") :added) 2))
      (should (= (plist-get (file-of tally "/w/d.el") :deleted) 1))
      (should-not (romacs-agent-log-tally-counts tally)))
    ;; Codex: unified diff keeps exact counts for add and update.
    (let* ((changes (vector (romacs-agent-log-tests--input
                             "path" "/w/x.el" "diff" "+a\n-b\n-c\n"
                             "kind" (romacs-agent-log-tests--input "type" "update"))
                            (romacs-agent-log-tests--input
                             "path" "/w/y.el" "diff" "+1\n+2\n"
                             "kind" (romacs-agent-log-tests--input "type" "add"))))
           (tally (entry (romacs-agent-log-tests--input "changes" changes) "ok")))
      (should (= (plist-get (file-of tally "/w/x.el") :added) 1))
      (should (= (plist-get (file-of tally "/w/x.el") :deleted) 2))
      (should (equal (plist-get (file-of tally "/w/y.el") :status) 'added))
      (should (= (plist-get (file-of tally "/w/y.el") :added) 2)))))

(ert-deftest romacs-agent-log-work-agy-write-diff-on-completion ()
  (require 'romacs-agent-agy-decode)
  (dolist (old '(nil "old\n"))
    (romacs-agent-log-work-tests--with
      (draw :type 'input :text "Write a.el")
      (let* ((args (romacs-agent-log-tests--input "Path" "/work/a.el" "Content" "1\n2\n"))
             (diff (romacs-agent-log-tests--input "type" "diff" "path" "/work/a.el" "newText" "1\n2\n"))
             (start (romacs-agent-log-tests--input "toolCallId" "w" "title" "write_file"
                                                   "status" "in_progress" "rawInput" args))
             (end (romacs-agent-log-tests--input "toolCallId" "w" "status" "completed"
                                                 "rawOutput" (if old "Created file." (romacs-agent-log-tests--input))
                                                 "content" (vector diff)))
             (context nil))
        (when old (puthash "oldText" old diff))
        (dolist (update (list start end))
          (dolist (event (romacs-agent--agy-tool-events context update))
            (pcase (plist-get event :type)
              ('handshake (setq context (plist-put context :state (plist-get event :state))))
              ('tool (apply #'draw event) (setq context (plist-put context :shown t)))))))
      (draw :type 'done)
      (should (string-match-p (if old "^M a\\.el$" "^A a\\.el +\\+2 −0")
                              (romacs-agent-log-work-tests--page))))))

(provide 'romacs-agent-log-work-tests)
;;; romacs-agent-log-work-tests.el ends here
