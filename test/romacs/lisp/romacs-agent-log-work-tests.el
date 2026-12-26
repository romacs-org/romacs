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
  (dolist (end '((:type done :interrupted t) (:type exit :code 1) nil))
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
        (should (string-search "I look." page)))
      ;; What the call says yet belongs to the turn it was made in.
      (draw :type 'tool :state 'completed :id "1" :output "late")
      (should-not (string-search "a.el" (romacs-agent-log-work-tests--page))))))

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
      (let ((rows nil))
        (while (< (point) romacs-agent-log--end)
          (let ((cut (text-property-any (point) (pos-eol) 'romacs-agent-log-cut t)))
            (when cut (push (buffer-substring-no-properties (next-single-property-change cut 'romacs-agent-log-cut) (pos-eol)) rows)))
          (forward-line 1))
        (should (= (length rows) 2))
        (dolist (row rows) (should (string-match-p "\\` +\\+1 −2" row)))))))

;; Defect: Codex says which of its words are the answer, and it is not read.
(ert-deftest romacs-agent-log-work-codex-marks-its-commentary ()
  (cl-flet ((ends (phase)
              (let ((item (romacs-agent-log-tests--input "id" "m" "type" "agentMessage" "text" "Hi" "phase" phase)))
                (plist-get (seq-find (lambda (event) (eq (plist-get event :type) 'message-end))
                                     (romacs-agent--codex-decode-item "agentMessage" "m" item t nil))
                           :commentary))))
    (should (ends "commentary"))
    (should-not (ends "final_answer"))))

(provide 'romacs-agent-log-work-tests)
;;; romacs-agent-log-work-tests.el ends here
