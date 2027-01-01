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

(require 'romacs-agent-log-test-page)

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
                 (shown () (romacs-agent-log-test-page)))
         ,@body))))

(ert-deftest romacs-agent-log-cards-an-approval-is-one-card-until-settled ()
  (romacs-agent-log-cards-tests--with
    (draw :type 'approval :request-id "r" :tool "Bash" :input #s(hash-table test equal data ("command" "ls")))
    (draw :type 'delta :text "Meanwhile.")
    ;; The chat's marks are its own: one for all takes every window's plain
    ;; text off the fast path.
    (should-not standard-display-table)
    (let* ((at (text-property-not-all (point-min) (point-max) 'romacs-block nil))
           (card (get-text-property at 'romacs-block))
           (keys (text-property-any at (point-max) 'romacs-agent-log-keys t)))
      ;; Drawn again, its keys keep their boxes on the very same card.
      (romacs-agent-log-refresh-approval-keys)
      (goto-char keys)
      (should (eq (get-text-property keys 'romacs-block) card))
      (search-forward "allow")
      (should (eq (car (get-text-property (match-beginning 0) 'romacs-block)) card))
      ;; The room under its keys is the card's: the row, and so its boxes, is
      ;; as high as its words.
      (should (> (cddr (plist-get (cdr card) :bleed)) (cadr (plist-get (cdr card) :bleed))))
      (should-not (text-property-not-all (pos-bol) (pos-eol) 'display nil))
      ;; What follows stands a blank line off it.
      (should (string-match-p "deny *\n\nMeanwhile" (shown)))
      ;; Settled, it is two lines of the page: no card, none of its input.
      (draw :type 'answered :request-id "r" :behavior "deny")
      (should (string-match-p "asked to run: \\$ ls\n. denied (who: not recorded)\n\nMeanwhile" (shown)))
      (dolist (key '(romacs-block line-prefix romacs-agent-log-keys romacs-agent-log-request))
        (should-not (text-property-not-all (point-min) (point-max) key nil)))
      ;; RET on it shows what was asked whole.
      (should (hash-table-p (car (get-text-property at 'romacs-agent-log-full)))))))

(ert-deftest romacs-agent-log-cards-an-answered-question-keeps-its-question ()
  (dolist (options '(("Red" "Blue") nil))
    (romacs-agent-log-cards-tests--with
      (draw :type 'approval :request-id "q" :tool "AskUserQuestion" :input (make-hash-table)
            :questions `(("Which one?" :options ,options)))
      (should (eq (and (string-search " 1 Red   2 Blue   y other   d decline " (shown)) t) (and options t)))
      (draw :type 'attributed :request-id "q" :actor '(:kind "user") :decision "allow"
            :answers #s(hash-table test equal data ("Which one?" "Blue")))
      (draw :type 'answered :request-id "q" :behavior "allow")
      (should (string-match-p "^The agent asked you:\nWhich one\\?\n✓ answered: Blue\n" (shown))))))

(ert-deftest romacs-agent-log-cards-a-digit-answers-a-question ()
  "The digit of an option answers a question of one choice; any other is typed."
  (let ((ask (list :type 'approval :request-id "q" :tool "AskUserQuestion" :input (make-hash-table)))
        (sent nil))
    (cl-letf (((symbol-function 'romacs-agent-log-source-approvals)
               (lambda (&rest _) #s(hash-table test equal data ("q" t))))
              ((symbol-function 'romacs-agent-log-source-respond)
               (lambda (_source _session id allow reason) (setq sent (list id allow reason)))))
      (romacs-agent-log-cards-tests--with
        (apply #'draw (append ask '(:questions (("Which one?" :options ("Red" "Blue, dark") :notes (("Red" . "As now")))))))
        (switch-to-buffer (current-buffer))
        ;; Explained, each option has a row, and drawn again still does.
        (let ((drawn (shown)))
          (should (string-search "Which one? \n   1 Red  As now\n   2 Blue, dark \n   y other   d decline \n" drawn))
          (romacs-agent-log-refresh-approval-keys)
          (should (equal (shown) drawn)))
        (goto-char (point-min))
        (search-forward "Which")
        (should (eq (key-binding "3") 'romacs-agent-log-type))
        (execute-kbd-macro "2")
        (should (equal sent '("q" (:answers (("Which one?" . "Blue, dark")) :chosen (("Which one?" "Blue, dark"))) nil))))
      ;; Several choices are picked in the layer.
      (romacs-agent-log-cards-tests--with
        (apply #'draw (append ask '(:questions (("Which?" :options ("Red" "Blue") :multi t)))))
        (switch-to-buffer (current-buffer))
        (should (string-search "Which?\n  Red · Blue \n   y choose   d decline " (shown)))
        (goto-char (point-min))
        (should (eq (key-binding "1") 'romacs-agent-log-type))))))

(ert-deftest romacs-agent-log-cards-hold-how-they-were-answered ()
  ;; Who answered is its last line, whether or not words came after it.
  (romacs-agent-log-cards-tests--with
    (draw :type 'approval :request-id "r" :tool "Bash" :input #s(hash-table test equal data ("command" "make")))
    (draw :type 'delta :text "Meanwhile.")
    (draw :type 'attributed :request-id "r" :actor '(:kind "user") :decision "allow")
    (goto-char (point-min))
    (search-forward "allowed by you")
    (let ((at (match-beginning 0)))
      ;; The harness has not taken it yet: on its card still.
      (should (eq (get-text-property at 'romacs-block)
                  (get-text-property (text-property-not-all (point-min) (point-max) 'romacs-block nil) 'romacs-block)))
      (should-not (memq 'romacs-agent-log-note (ensure-list (get-text-property at 'face)))))
    (draw :type 'answered :request-id "r" :behavior "allow")
    (should (string-match-p "allowed by you\n\nMeanwhile" (shown)))
    ;; It asks nothing any more, nor warns.
    (should (string-match-p "^The agent asked to run: \\$ make\n✓ allowed by you\n" (shown)))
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
      (should (string-match-p "asked to run: \\$ make" shown))
      (should-not (string-search "wants to run" shown))
      (should (= (how-many "allowed by you" (point-min) (point-max)) 1))
      (should (string-suffix-p "my draft" shown)))))

;; Defect: code and tables in the prose's family no longer line up.
(ert-deftest romacs-agent-log-cards-prose-takes-a-family-and-code-does-not ()
  (let ((frame-family (face-attribute 'default :family)))
    (cl-flet ((families (face) (cl-loop for spec in (cdr (assq face face-remapping-alist))
                                        when (plist-get (ensure-list spec) :family) collect it)))
      (romacs-agent-log-cards-tests--with (should-not face-remapping-alist)
        (should-not (get-text-property 0 'face (romacs-agent-log--separator-field "x"))))
      (unwind-protect
          (progn
            (set-face-attribute 'romacs-agent-log-prose nil :family "Some Serif")
            (romacs-agent-log-cards-tests--with
              (should (memq 'romacs-agent-log-prose (assq 'default face-remapping-alist)))
              (dolist (face '(romacs-markdown-code romacs-markdown-code-block romacs-markdown-table romacs-agent-log-tool))
                (should (equal (families face) (list frame-family))))
              ;; The cards, whose words have no face of their own.
              (should (equal (plist-get (get-text-property 0 'face (romacs-agent-log--separator-field "x")) :family) frame-family))))
        (set-face-attribute 'romacs-agent-log-prose nil :family 'unspecified)))))

;; Defect: words drawn again took the box of the code they end with.
(ert-deftest romacs-agent-log-cards-box-only-the-code-of-an-arrival ()
  ;; Also once showing links as written draws its words again.
  (romacs-agent-log-cards-tests--with
    (draw :type 'input :text "x"
          :messages (list (list :from '(:name "peer") :kind "peer"
                                :text "See [a](https://e.org).\n\n```sh\nls\n```\n")))
    (cl-flet ((boxed (words)
                (goto-char (point-min))
                (search-forward words)
                ;; How many boxes: the card's, and the code's on it.
                (let ((boxes (get-text-property (match-beginning 0) 'romacs-block)))
                  (cond ((null boxes) 0) ((eq (car boxes) 'romacs-block) 1) (t (length boxes))))))
      (dolist (link '("a." "https://e.org" "a."))
        (should (string-search link (shown)))
        (should (equal (mapcar #'boxed '("peer" "See" "ls")) '(1 1 2)))
        (romacs-markdown-toggle-link-display))
      (romacs-markdown-toggle-link-display))))

(ert-deftest romacs-agent-log-cards-say-who-and-what-went-wrong ()
  ;; A sender keeps its hue; only what needs seeing to takes a state's tone.
  (romacs-agent-log-cards-tests--with
    (cl-flet ((mark-over (words)
                (goto-char (point-min))
                (search-forward words)
                (forward-line -1)
                (get-text-property (point) 'face)))
      (draw :type 'input :text "m"
            :messages '((:kind "child" :from (:name "a") :text "one" :wake (:state "completed"))
                        (:kind "child" :from (:name "b") :text "two" :wake (:state "failed"))
                        (:kind "child" :from (:name "a") :text "three")))
      (should (equal (mark-over "one") (mark-over "three")))
      (should (memq (gethash "a" romacs-agent-log-rounds--hues) (ensure-list (mark-over "one"))))
      (should (memq 'romacs-ui-error (ensure-list (mark-over "two")))))))

(ert-deftest romacs-agent-log-cards-show-what-was-sent ()
  ;; The words another session got as they read, no box, under its name,
  ;; whichever harness's tool sent them.
  (dolist (tool '("mcp__romacs__romacs_task_send" "SendMessage" "Message subagent"))
    (romacs-agent-log-cards-tests--with
      (draw :type 'tool :state 'started :id "t" :name tool :input #s(hash-table test equal data ("message" "Are **you** on it?" "to" "b")))
      (should-not (string-search "Are you on it?" (shown)))
      (draw :type 'tool :state 'completed :id "t" :output "{}")
      (romacs-agent-log-test-unfold)
      (search-forward "Are you on it?")
      (should-not (text-property-not-all (pos-bol) romacs-agent-log--end 'romacs-block nil))
      (should (memq 'romacs-agent-log-other (ensure-list (get-text-property (match-beginning 0) 'face))))
      (goto-char (match-beginning 0))
      (let ((column (current-column)))
        (forward-line -1)
        (move-to-column column)
        (should (memq 'romacs-agent-message (ensure-list (get-text-property (point) 'face))))
        (should (= (char-before) ?\s))))))

;; Defect: read past the narrowing, the end of the transcript signalled and
;; the event was never drawn.
(ert-deftest romacs-agent-log-cards-live-events-are-drawn-past-a-narrowing ()
  (let ((bash #s(hash-table test equal data ("command" "ls"))) whole)
    (dolist (narrowed '(nil t))
      (romacs-agent-log-cards-tests--with
        (draw :type 'input :text "Go on")
        (draw :type 'delta :text "I look.")
        (draw :type 'tool :state 'started :id "a" :name "Bash" :input bash)
        (when narrowed (narrow-to-region (point-min) (+ (point-min) 3)))
        (dolist (event `((:type tool :state completed :id "a" :output "one\ntwo")
                         (:type tool :state started :id "b" :name "Agent")
                         (:type thinking :text "First thought" :parent "b")
                         (:type thinking :text " goes on.\nAnd more.\n" :parent "b")
                         (:type delta :text "Found it.\n" :parent "b")
                         (:type tool :state completed :id "b" :output "ok")
                         (:type tool :state failed :id "gone" :name "Bash" :output "no such file")
                         (:type thinking :text "So that is it.")
                         (:type message-end)
                         (:type delta :text "Done.")
                         (:type done :duration 9)
                         (:type arrival :from "peer" :text "See [a](https://e.org).")
                         (:type error :text "lost")))
          (apply #'draw event))
        (when narrowed (should (= (- (point-max) (point-min)) 3)) (widen))
        (if narrowed (should (equal (shown) whole)) (setq whole (shown)))))))

;; Defect: an accepted draft goes in by no event; past a narrowing it
;; signalled, and its text stayed in the composer.
(ert-deftest romacs-agent-log-cards-an-accepted-draft-is-drawn-past-a-narrowing ()
  (romacs-agent-log-cards-tests--with
    (draw :type 'input :text "Go on")
    (draw :type 'delta :text "I look.")
    (draw :type 'done :duration 9)
    (narrow-to-region (point-min) (+ (point-min) 3))
    (cl-letf (((symbol-function 'romacs-agent-log--commands-p) (lambda (&rest _) t))
              ((symbol-function 'romacs-agent-log--draft) (lambda () "followup")))
      (romacs-agent-log--draw-sent '(:draft-id "d1") nil nil))
    (should (= (buffer-size) (- (progn (widen) (point-max)) (point-min))))
    (should (string-match-p "I look\\.\n\n.*followup\n\n" (shown)))))

;; Defect: a quote reads the start of a long message, and what a link there
;; led to was looked up by name in the rest: in an example, or in half a URL.
(ert-deftest romacs-agent-log-cards-a-quote-links-only-what-it-read ()
  (cl-flet ((target (text words)
              (let ((quote (romacs-agent-log-quote text)))
                (cdr (get-text-property (string-search words quote) 'romacs-markdown-link-target quote))))
            (up-to (end) (concat "See [plan][p] and [more][m].\n\n[m]: https://more.example\n\n"
                                 (make-string (- romacs-agent-log-quote--read 57 (length end)) ?字) end)))
    (let ((far (concat "See [plan][p].\n\n" (make-string 4600 ?字) "\n\n```\n[p]: https://wrong.example\n```\n\n[p]: https://right.example\n")))
      (should-not (target far "plan"))
      (should (string-prefix-p "See [plan][p].\n字" (substring-no-properties (romacs-agent-log-quote far)))))
    (dolist (end '("\n\n[p]: https://example.org" "\n\n[p]: https://example.org/a "))
      (let ((text (concat (up-to end) "/doc/plan.html")))
        (should (= (string-search "/doc" text) romacs-agent-log-quote--read))
        (should-not (target text "plan"))
        (should (equal (target text "more") "https://more.example"))))
    ;; Cut between its two halves, a link by another name is none by its own.
    (let ((text (concat "[more][m]\n\n[m]: https://more.example\n\n" (make-string (- romacs-agent-log-quote--read 41) ?\n) "[m][p]\n\n[p]: https://plan.example")))
      (should (= (string-search "[p]" text) romacs-agent-log-quote--read))
      (should-not (member "m" (string-lines (romacs-agent-log-quote text)))))
    ;; No space for longer than one is looked for.
    (let ((text (concat (make-string 3600 ?字) "[plan](https://example.org/" (make-string 900 ?a) ")")))
      (should-not (text-property-not-all 0 (length (romacs-agent-log-quote text)) 'romacs-markdown-link-target nil (romacs-agent-log-quote text))))))

;; Defect: a message was cut inside a word wherever a line of it was long,
;; so what followed read as damaged.
(ert-deftest romacs-agent-log-cards-a-quote-is-cut-once-after-a-word ()
  (let* ((long (mapconcat #'identity (make-list 60 "Ζωγραφίσατε") " "))
         (lines (split-string (substring-no-properties (romacs-agent-log-quote (concat "First.\n\n" long "\n\nLast."))) "\n")))
    (should (equal (car lines) "First."))
    (should (string-suffix-p " Ζωγραφίσατε…" (nth 1 lines)))
    (should (string-prefix-p "… more" (nth 2 lines)))
    (should-not (nthcdr 3 lines))))

;; Defect: a quote of what was sent kept links as they showed when it was
;; drawn, and a click on one found nothing.
(ert-deftest romacs-agent-log-cards-quotes-show-links-alike-both-ways ()
  (let ((text "See [abc](https://one.example)."))
    (romacs-agent-log-cards-tests--with
      (draw :type 'arrival :from "peer" :text text)
      (draw :type 'tool :state 'started :id "t" :name "SendMessage" :input (let ((h (make-hash-table :test 'equal))) (puthash "message" text h) (puthash "to" "b" h) h))
      (draw :type 'tool :state 'completed :id "t" :output "{}")
      (cl-flet ((both (words) (should (= (how-many (concat "^\\(?:  \\)?" (regexp-quote words) "$") (point-min) (point-max)) 2))))
        (both "See abc.")
        (goto-char (point-max))
        (search-backward "abc")
        (should (equal (nthcdr 2 (romacs-agent-log-links-at (point))) '("abc" "https://one.example")))
        (romacs-markdown-toggle-link-display)
        (unwind-protect
            (progn (both text)
                   ;; Earlier turns paged in now show them so too.
                   (romacs-agent-log--draw-above
                    session nil (lambda () (romacs-agent-log-draw session (list :type 'arrival :from "peer" :text (concat "Earlier: " text)))))
                   (should (string-search (concat "Earlier: " text) (shown)))
                   ;; It is in still, and RET on it shows the whole call.
                   (goto-char (point-max))
                   (search-backward "See")
                   (should (equal (get-text-property (point) 'wrap-prefix) "  "))
                   (should (equal (gethash "message" (car (get-text-property (point) 'romacs-agent-log-full))) text)))
          (romacs-markdown-toggle-link-display))
        (both "See abc.")))))

;; Defect: the row its answer rewrote pushed its open call's start past it.
(ert-deftest romacs-agent-log-cards-an-open-call-starts-at-its-row ()
  (romacs-agent-log-cards-tests--with
    (draw :type 'delta :text "I ask.")
    (draw :type 'tool :state 'started :id "a" :name "Agent" :input #s(hash-table test equal data ("description" "look" "run_in_background" t)))
    (draw :type 'task :state 'started :id "a" :task "T" :subagent t)
    (let* ((block (romacs-agent-log--block "a")) (start (marker-position (romacs-agent-log-call-start block))))
      (draw :type 'tool :state 'completed :id "a" :output "started")
      (should (romacs-agent-log--block "a"))
      (should (= (romacs-agent-log-call-start block) start))
      (should (eq (get-text-property start 'romacs-agent-log-entry) 'tool)))))

(ert-deftest romacs-agent-log-cards-a-finished-row-opens-whole-from-its-end ()
  ;; At its line's end too RET shows what the call answered.
  (romacs-agent-log-cards-tests--with
    (draw :type 'tool :state 'started :id "a" :name "Bash" :input #s(hash-table test equal data ("command" "ls")))
    (draw :type 'tool :state 'completed :id "a" :output "one\ntwo")
    (romacs-agent-log-test-unfold)
    (dolist (at (list (point) (pos-eol)))
      (should (equal (cdr (get-text-property at 'romacs-agent-log-full)) "one\ntwo")))))

(ert-deftest romacs-agent-log-cards-going-back-reaches-the-first-entry ()
  (romacs-agent-log-cards-tests--with
    (draw :type 'delta :text "First.")
    (draw :type 'tool :state 'started :id "a" :name "Bash" :input #s(hash-table test equal data ("command" "ls")))
    (goto-char (point-min))
    (romacs-agent-log-next 2)
    (should (looking-at-p ".* ls"))
    (romacs-agent-log-previous 2)
    (should (bobp))))

(ert-deftest romacs-agent-log-cards-what-was-sent-stands-apart-from-what-follows ()
  ;; Whether the next call was drawn before its answer came or after it.
  (cl-flet ((sent (id) `(:type tool :state started :id ,id :name "SendMessage" :input ,(let ((h (make-hash-table :test 'equal))) (puthash "message" id h) h)))
            (ran (id) `(:type tool :state started :id ,id :name "Bash" :input ,(let ((h (make-hash-table :test 'equal))) (puthash "command" id h) h)))
            (ends (id) `(:type tool :state completed :id ,id :output "{}")))
    (pcase-dolist (`(,events . ,want)
                   `(((,(sent "one") ,(ends "one") ,(ran "ls")) . "one\n\n[^\n]+ ls\n")
                     ((,(sent "one") ,(ran "ls") ,(ends "one")) . "one\n\n[^\n]+ ls\n")
                     ((,(sent "one") ,(sent "two") ,(ends "one") ,(ends "two") (:type delta :text "Sent.")) . "  one\n\n[^\n]+\n  two\n\nSent\\.")
                     ((,(sent "one") ,(ends "one") (:type done :duration 9) (:type input :text "Next")) . "  one\n\n[^\n]*Next")))
      (romacs-agent-log-cards-tests--with
        (dolist (event events) (apply #'draw event))
        (should (string-match-p want (shown)))))))

(ert-deftest romacs-agent-log-cards-an-end-with-nothing-to-say-draws-no-mark ()
  (romacs-agent-log-cards-tests--with
    (draw :type 'input :text "Go")
    (draw :type 'delta :text "Done.")
    (draw :type 'done)
    (draw :type 'input :text "Next")
    (should (string-suffix-p "Done.\n\n❯ Next\n\n" (shown)))))

;; Defect: a presented plan showed its Markdown as written, and what wrapped
;; of a step went back under its number.
(ert-deftest romacs-agent-log-cards-a-plan-reads-as-a-reply-does ()
  (romacs-agent-log-cards-tests--with
    (draw :type 'plan :text "1. Keep `wall.rs`.\n2. Draw it.")
    (goto-char (point-min))
    (search-forward "wall.rs")
    (should (equal (get-text-property (1- (point)) 'wrap-prefix) "   "))
    (should (memq 'romacs-markdown-code (ensure-list (get-text-property (1- (point)) 'face))))
    (should (invisible-p (point)))))

;; Defects: part of a grid yanked elsewhere stretches to the grid's columns;
;; an agent reads uneven rows with one blank for each gap; and where prose has
;; a font of its own, whose columns are not the table's, cells run together.
(ert-deftest romacs-agent-log-cards-table-stretches-stay-on-the-page ()
  (let ((table "| K | V | W |\n|---|---|---|\n| a | ✅ | end |\n"))
    (romacs-agent-log-cards-tests--with
      (draw :type 'delta :text table)
      (draw :type 'message-end)
      (goto-char (point-min))
      (search-forward "✅")
      (should (eq (car-safe (get-text-property (point) 'display)) 'space))
      (let ((part (filter-buffer-substring (1- (point)) (pos-eol))))
        (should (string-match-p "\\`✅ +end\\'" part))
        (should-not (text-property-not-all 0 (length part) 'display nil part)))
      (should (string-search (buffer-substring-no-properties (pos-bol) (pos-eol))
                             (car (romacs-mcp-session--display-text (pos-bol) (pos-eol) nil)))))
    (romacs-agent-log-cards-tests--with
      (setq-local face-remapping-alist '((default romacs-agent-log-prose default)))
      (draw :type 'delta :text table)
      (draw :type 'message-end)
      (let ((grid (text-property-not-all (point-min) romacs-agent-log--end 'romacs-agent-log-table nil)))
        (should (get-text-property grid 'romacs-agent-log-table))
        (should-not (text-property-not-all grid romacs-agent-log--end 'display nil))))))

(provide 'romacs-agent-log-cards-tests)
;;; romacs-agent-log-cards-tests.el ends here
