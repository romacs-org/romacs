;;; romacs-agent-ask-tests.el --- Questions an agent asks, in a layer -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
(require 'ert)
(require 'cl-lib)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-agent-test-state))
(require 'romacs-mcp)

(let ((romacs-mcp-call-function romacs-mcp-call-function)
      (romacs-mcp-tools (copy-alist romacs-mcp-tools)))
  (require 'romacs-agent)
  (require 'romacs-agent-ui)
  (require 'romacs-agent-remote))

(defconst romacs-agent-ask-tests--questions
  '(("Which way?" :header "Approach" :options ("Tail" "Virtual") :notes (("Tail" . "the last turns")) :multi nil)))

(defmacro romacs-agent-ask-tests--with-chat (var &rest body)
  "BODY with a session VAR that asks."
  (declare (indent 1))
  `(let ((romacs-agent--sessions (make-hash-table :test #'equal))
         (,var (romacs-agent--make :id "11111111-2222-4333-8444-555555555555" :harness 'claude :state 'running
                                    :title "asker" :tools (make-hash-table :test #'equal))))
     (puthash (romacs-agent-id ,var) ,var romacs-agent--sessions)
     (with-temp-buffer ,@body)))

(ert-deftest romacs-agent-ask-layer-text ()
  (should (equal (substring-no-properties (romacs-agent-ask-text "asker" romacs-agent-ask-tests--questions nil))
                 (concat "asker\n\n"
                         "Approach  Which way?\n"
                         " 1 ○ Tail  the last turns\n"
                         " 2 ○ Virtual\n"
                         "   ✎ Other\n")))
  (dolist (title '(nil "" "  "))
    (let ((questions '(("First?" :options ("Yes") :no-other t) ("Second?" :options ("No")))))
      (should (string-prefix-p "First?\n 1 ○ Yes\n\nSecond?\n" (romacs-agent-ask-text title questions nil)))))
  ;; The title's face leaves its icon the hue it has.
  (let ((romacs-icons-mode t) (romacs-icons--font t) (romacs-icons-source 'romacs) (romacs-icons-ascii nil))
    (let ((text (romacs-agent-ask-text "asker" romacs-agent-ask-tests--questions nil)))
      (should (equal (get-text-property 0 'face text) (get-text-property 0 'face (romacs-icons-for-role 'agent))))
      (should (eq (get-text-property 2 'face text) 'romacs-popup-title))))
  ;; Several choices: boxes, the picked ones checked, a Send row.
  (let ((text (substring-no-properties
               (romacs-agent-ask-text "asker" '(("A?" :options ("x" "y") :multi t)) '((0 "y" "own words"))))))
    (should (string-search " 1 ☐ x\n 2 ☑ y\n   ✎ own words\n" text))
    (should (string-suffix-p "   ↵ Send\n" text)))
  ;; Fixed-choice questions (:no-other t) omit the Other free-text row.
  (let ((text (substring-no-properties
               (romacs-agent-ask-text "asker" '(("Confirm?" :options ("Yes" "No") :no-other t)) nil))))
    (should (string-search " 1 ○ Yes\n 2 ○ No\n" text))
    (should-not (string-search "Other" text))))

(ert-deftest romacs-agent-ask-answers-keep-labels-whole ()
  (let* ((questions '(("A?" :options ("Research, then implement" "B") :multi t) ("C?" :options ("z"))))
         (picks (romacs-agent-ask-repick nil 0 "Research, then implement" t)))
    (should-not (romacs-agent-ask-chosen questions picks))
    (setq picks (romacs-agent-ask-repick picks 0 "B" t))
    (setq picks (romacs-agent-ask-repick picks 1 "z" nil))
    (let ((chosen (romacs-agent-ask-chosen questions picks)))
      ;; Kept as labels; joined only for the harness.
      (should (equal chosen '(("A?" "Research, then implement" "B") ("C?" "z"))))
      (should (equal (romacs-agent-ask-answers chosen) '(("A?" . "Research, then implement, B") ("C?" . "z")))))
    ;; Picked again, a choice of several is taken back.
    (setq picks (romacs-agent-ask-repick picks 0 "B" t))
    (should (equal (cdr (assq 0 picks)) '("Research, then implement")))))

(ert-deftest romacs-agent-ask-layers-are-each-sessions ()
  ;; Two machines may have the same session and request ids.
  (let ((a (romacs-agent--make :id "aaaaaaaa-0000-4000-8000-000000000001" :harness 'codex :title "a"))
        (b (romacs-agent--make :id "aaaaaaaa-0000-4000-8000-000000000001" :harness 'codex :title "b"))
        (sent nil))
    (cl-letf (((symbol-function 'romacs-agent-respond)
               (lambda (session id allow &rest _) (setq sent (list (romacs-agent-title session) id allow)))))
      (let ((first (romacs-agent-ask-open a "1:0" '(("A?" :options ("x")))))
            (second (romacs-agent-ask-open b "1:0" '(("B?" :options ("y"))))))
        (should-not (eq first second))
        (with-current-buffer second (romacs-agent-ask-pick))
        (should (equal sent '("b" "1:0" (:answers (("B?" . "y")) :chosen (("B?" "y"))))))
        (should (buffer-live-p first))
        ;; Its turn over, a session's layers go.
        (romacs-agent-ask-close-all a)
        (should-not (buffer-live-p first))))))

(ert-deftest romacs-agent-ask-turn-end-closes-layers ()
  ;; A live turn's end puts its session's layers away.
  (let* ((session (romacs-agent--make :id "cccccccc-0000-4000-8000-000000000003" :harness 'codex :title "c"))
         (layer (romacs-agent-ask-open session "1:0" '(("C?" :options ("z"))))))
    (unwind-protect
        (progn
          (run-hook-with-args 'romacs-agent-event-functions session '(:type done))
          (should-not (buffer-live-p layer)))
      (when (buffer-live-p layer) (kill-buffer layer)))))

(ert-deftest romacs-agent-ask-other-expired-keeps-fallback ()
  (dolist (harness '(claude codex agy))
    (romacs-agent-ask-tests--with-chat session
      (setf (romacs-agent-harness session) harness)
      (insert "unfinished work")
      (setq buffer-read-only t)
      (puthash "q" (list harness) (romacs-agent-approvals session))
      (let ((fallback (current-buffer))
            (layer (romacs-agent-ask-open session "q" '(("Which?")))))
        (cl-letf (((symbol-function 'read-string)
                   (lambda (&rest _)
                     (romacs-agent-ask--on-event session '(:type exit))
                     (set-buffer fallback)
                     "my answer")))
          (with-current-buffer layer
            (should-error (romacs-agent-ask-pick) :type 'user-error))
          (should (equal (buffer-string) "unfinished work")))))))

(ert-deftest romacs-agent-ask-refused-other-stays-visible ()
  (romacs-agent-ask-tests--with-chat session
    (puthash "q" (list 'original) (romacs-agent-approvals session))
    (let ((layer (romacs-agent-ask-open session "q" '(("Which?" :options ("A" "B"))))))
      (unwind-protect
          (with-current-buffer layer
            (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "my answer"))
                      ((symbol-function 'romacs-agent-respond) (lambda (&rest _) (user-error "Try again"))))
              (should-error (romacs-agent-ask--other 0) :type 'user-error)
              (should (equal romacs-agent-ask--picks '((0 "my answer"))))
              (should (string-search "my answer" (buffer-string)))))
        (romacs-agent-ask-close-all session)))))

(ert-deftest romacs-agent-ask-other-replaced-request ()
  (romacs-agent-ask-tests--with-chat session
    (puthash "q" (list 'original) (romacs-agent-approvals session))
    (let ((layer (romacs-agent-ask-open session "q" '(("Which?" :multi t)))))
      (unwind-protect
          (with-current-buffer layer
            (cl-letf (((symbol-function 'read-string)
                       (lambda (&rest _)
                         (puthash "q" (list 'replacement) (romacs-agent-approvals session))
                         "my answer")))
              (should-error (romacs-agent-ask-pick) :type 'user-error)
              (should-not romacs-agent-ask--picks)))
        (kill-buffer layer)))))


(defun romacs-agent-ask-tests--init-chat (session)
  (romacs-agent-log-mode)
  (setq romacs-agent-log--session session
        romacs-agent-log--end (point-min-marker)
        romacs-agent-log--input (point-min-marker))
  (set-marker-insertion-type romacs-agent-log--end t)
  (romacs-agent-log--separator t))

(defun romacs-agent-ask-tests--requests (session)
  (romacs-agent-ask-tests--init-chat session)
  (dolist (id '("A" "B"))
    (puthash id (list id) (romacs-agent-approvals session))
    (let ((romacs-agent-approval-policy 'ask))
      (romacs-agent-log-draw session (list :type 'approval :request-id id :tool "Bash")))
    (romacs-agent-log--separator))
  (goto-char (point-max)))

(ert-deftest romacs-agent-ask-deny-only-original-request ()
  (dolist (change '(answered withdrawn reused session run unchanged))
    (romacs-agent-ask-tests--with-chat session
      (romacs-agent-ask-tests--requests session)
      (let ((approvals (romacs-agent-approvals session)) sent)
        (when (eq change 'answered)
          (goto-char (romacs-agent-log-ask-start (romacs-agent-log--ask-of "A"))))
        (when (eq change 'run)
          (puthash "A" '(:type approval :run 1) approvals))
        (cl-letf (((symbol-function 'read-string)
                   (lambda (&rest _)
                     (pcase change
                       ('answered
                        (remhash "A" approvals)
                        (romacs-agent-log-draw session '(:type answered :request-id "A" :behavior "allow")))
                       ('withdrawn (remhash "A" approvals))
                       ('reused (puthash "A" (list "A") approvals))
                       ('session (setq romacs-agent-log--session (copy-sequence session)))
                       ('run (puthash "A" '(:type approval :run 2) approvals)))
                     "reason for A"))
                  ((symbol-function 'romacs-agent-respond)
                   (lambda (target id allow reason &rest _) (push (list target id allow reason) sent))))
          (if (eq change 'unchanged)
              (progn (call-interactively #'romacs-agent-log-deny)
                     (should (equal sent (list (list session "A" nil "reason for A")))))
            (should-error (call-interactively #'romacs-agent-log-deny) :type 'user-error)
            (should-not sent)))))))

(ert-deftest romacs-agent-ask-denial-reason-delivery ()
  (dolist (harness '(codex agy claude))
    (romacs-agent-ask-tests--with-chat session
      (setf (romacs-agent-harness session) harness (romacs-agent-caught-up session) t)
      (romacs-agent-ask-tests--requests session)
      (puthash "A" (pcase harness
                     ('claude (romacs-mcp--object "tool_name" "Bash"))
                     ('codex '("7" "item/commandExecution/requestApproval" nil))
                     ('agy '("7" "session/request_permission" nil)))
               (romacs-agent-approvals session))
      (let (prompt notes lines)
        (cl-letf (((symbol-function 'process-live-p) (lambda (_) t))
                  ((symbol-function 'read-string) (lambda (p &rest _) (setq prompt p) "save work"))
                  ((symbol-function 'romacs-agent--send-answer)
                   (lambda (_ obj note) (push note notes) (push (json-serialize obj) lines))))
          (call-interactively #'romacs-agent-log-deny))
        (should (equal "save work" (gethash "reason" (car notes))))
        (should (= (length lines) 1))
        (if (eq harness 'claude)
            (progn (should (string-search "telling the agent" prompt))
                   (should (string-search "save work" (car lines))))
          (should (string-search "record only" prompt))
          (should-not (string-search "save work" (car lines))))))))

(ert-deftest romacs-agent-ask-answered-closes-only-matching-layer ()
  (dolist (harness '(claude codex agy))
    (romacs-agent-ask-tests--with-chat session
      (setf (romacs-agent-harness session) harness)
      (let ((a (romacs-agent-ask-open session "A" '(("First?"))))
            (b (romacs-agent-ask-open session "B" '(("Second?"))))
            (answer '(:type answered :request-id "A")))
        (unwind-protect
            (progn
              (cl-letf (((symbol-function 'romacs-agent--replaying-p) (lambda (_) t)))
                (romacs-agent-ask--on-event session answer))
              (should (buffer-live-p a))
              (romacs-agent-ask--on-event session answer)
              (should-not (buffer-live-p a))
              (should (buffer-live-p b)))
          (romacs-agent-ask-close-all session))))))

(ert-deftest romacs-agent-ask-mirror-reconciles-handles ()
  (let* ((source (romacs-agent-remote--make))
         (session (romacs-agent-remote--mirror source (romacs-agent-rpc-object "id" "far" "harness" "codex")))
         (requests (make-hash-table :test #'equal)))
    (dolist (id '("A" "B"))
      (puthash id (romacs-agent-rpc-object "handle" (romacs-agent-rpc-object "id" id "run" 1)) requests))
    (romacs-agent-remote--waits source "far" requests)
    (let ((a (romacs-agent-ask-open session "A" '(("First?")) nil #'ignore))
          (b (romacs-agent-ask-open session "B" '(("Second?")) nil #'ignore)))
      (unwind-protect
          (progn
            (puthash "A" (romacs-agent-rpc-object "handle" (romacs-agent-rpc-object "id" "A" "run" 2)) requests)
            (romacs-agent-remote--waits source "far" requests)
            (should-not (buffer-live-p a))
            (should (buffer-live-p b))
            (clrhash requests)
            (romacs-agent-remote--waits source "far" requests)
            (should-not (buffer-live-p b)))
        (romacs-agent-ask-close-all session)))))

(ert-deftest romacs-agent-ask-edit-one-custom-answer ()
  (dolist (harness '(claude codex agy))
    (romacs-agent-ask-tests--with-chat session
      (setf (romacs-agent-harness session) harness)
      (puthash "q" (list harness) (romacs-agent-approvals session))
      (let ((layer (romacs-agent-ask-open session "q" '(("Pick?" :options ("fixed") :multi t)))))
        (unwind-protect
            (with-current-buffer layer
              (romacs-agent-ask-pick)
              (cl-flet ((edit (label value)
                          (goto-char (point-min))
                          (search-forward label)
                          (cl-letf (((symbol-function 'read-string)
                                     (lambda (_ &optional initial &rest _)
                                       (unless (equal label "Other") (should (equal initial label)))
                                       (if value value (user-error "Cancelled")))))
                            (romacs-agent-ask-pick))))
                (edit "Other" "tpyo")
                (edit "Other" "another")
                (should-error (edit "tpyo" nil) :type 'user-error)
                (edit "tpyo" "typo")
                (should (equal (romacs-agent-ask--here) '(0 edit . "typo")))
                (should (equal (cdr (assq 0 romacs-agent-ask--picks)) '("fixed" "typo" "another")))
                (edit "typo" "")
                (should (equal (cdr (assq 0 romacs-agent-ask--picks)) '("fixed" "another")))))
          (romacs-agent-ask-close-all session))))))

(ert-deftest romacs-agent-ask-deny-unknown-remote-harness ()
  (let* ((source (romacs-agent-remote--make))
         (session (romacs-agent-remote--mirror source (romacs-agent-rpc-object "id" "far" "harness" "future")))
         prompt sent)
    (with-temp-buffer
      (romacs-agent-ask-tests--requests session)
      (setq romacs-agent-log--source source)
      (puthash "A" '(:type approval :run 7 :request-id "A") (romacs-agent-approvals session))
      (cl-letf (((symbol-function 'read-string) (lambda (p &rest _) (setq prompt p) "later"))
                ((symbol-function 'romacs-agent-remote--command)
                 (lambda (_source method params) (should (equal method "agents/answer")) (push params sent))))
        (call-interactively #'romacs-agent-log-deny))
      (should (string-search "record" prompt))
      (should-not (string-search "telling the agent" prompt))
      (should (= (length sent) 1))
      (should (equal (gethash "decision" (car sent)) "deny"))
      (should (equal (gethash "reason" (car sent)) "later")))))

(ert-deftest romacs-agent-ask-reused-id-replaces-hidden-question ()
  (dolist (harness '(claude codex agy))
    (romacs-agent-ask-tests--with-chat session
      (setf (romacs-agent-harness session) harness)
      (let ((requests (romacs-agent-approvals session)) first sent)
        (unwind-protect
            (progn
              (puthash "q" (list harness) requests)
              (setq first (romacs-agent-ask-open session "q" '(("Old?" :options ("old")))))
              (with-current-buffer first (romacs-agent-ask-hide))
              (remhash "q" requests)
              (puthash "q" (list harness) requests)
              (cl-letf (((symbol-function 'romacs-agent-respond)
                         (lambda (_session _id answer &rest _) (setq sent answer))))
                (with-current-buffer (romacs-agent-ask-open session "q" '(("New?" :options ("new"))))
                  (should-not (buffer-live-p first))
                  (should (string-search "New?" (buffer-string)))
                  (romacs-agent-ask-pick)))
              (should (equal sent '(:answers (("New?" . "new")) :chosen (("New?" "new"))))))
          (romacs-agent-ask-close-all session))))))

(ert-deftest romacs-agent-ask-reasked-from-chat-uses-new-row ()
  (romacs-agent-ask-tests--with-chat session
    (romacs-agent-ask-tests--init-chat session)
    (let ((romacs-agent-approval-policy 'ask) sent)
      (unwind-protect
          (cl-flet ((ask (question)
                      (puthash "q" (list question) (romacs-agent-approvals session))
                      (romacs-agent-log-draw session (list :type 'approval :request-id "q"
                                                           :questions (list (list question :options '("yes")))))
                      (goto-char (point-max))
                      (romacs-agent-log-allow)
                      (get-buffer (romacs-agent-ask--buffer-name session "q"))))
            (with-current-buffer (ask "Old?") (romacs-agent-ask-hide))
            (remhash "q" (romacs-agent-approvals session))
            (with-current-buffer (ask "New?")
              (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "later"))
                        ((symbol-function 'romacs-agent-respond)
                         (lambda (_session _id answer &rest _) (setq sent answer))))
                (search-forward "Other")
                (romacs-agent-ask-pick)))
            (should (equal sent '(:answers (("New?" . "later")) :chosen (("New?" "later")))))
            (should (= (length romacs-agent-log--asks) 1)))
        (romacs-agent-ask-close-all session)))))

(ert-deftest romacs-agent-ask-reopened-layer-keys-follow-the-highlight ()
  (romacs-agent-ask-tests--with-chat session
    (romacs-agent-ask-tests--init-chat session)
    (puthash "q" t (romacs-agent-approvals session))
    (let ((romacs-agent-approval-policy 'ask) sent)
      (romacs-agent-log-draw session (list :type 'approval :request-id "q"
                                           :questions romacs-agent-ask-tests--questions))
      (save-window-excursion
        (switch-to-buffer (current-buffer))
        (goto-char (point-max))
        (unwind-protect
            (cl-letf (((symbol-function 'frame-creation-function) #'romacs--create-frame)
                      ((symbol-function 'display-graphic-p) #'always)
                      ((symbol-function 'romacs-agent-respond)
                       (lambda (_session _id answer &rest _) (setq sent answer))))
              (romacs-agent-log-allow)
              (romacs-floater--menu-key (kbd "C-g"))
              (should-not romacs-floater--keys-buffer)
              (romacs-agent-log-allow)
              (let* ((layer romacs-floater--keys-buffer)
                     (window (get-buffer-window layer t))
                     (first (overlay-start (buffer-local-value 'romacs-agent-ask--row layer))))
                (should (equal (get-text-property first 'romacs-agent-ask layer) '(0 . "Tail")))
                (should (= (window-point window) first))
                (romacs-floater--menu-key [down])
                (should (> (window-point window) first))
                (romacs-floater--menu-key [up])
                (let ((start (window-start window)))
                  (romacs-floater--menu-key " ")
                  (should (= (window-start window) start)))
                (should (eq romacs-floater--keys-buffer layer))
                (should (= (window-point window) first))
                (romacs-floater--menu-key (kbd "RET"))
                (should (equal (plist-get sent :chosen) '(("Which way?" "Tail"))))))
          (romacs-agent-ask-close-all session))))))

(defun romacs-agent-ask-tests--refit (heights expected)
  (romacs-agent-ask-tests--with-chat session
    (puthash "q" t (romacs-agent-approvals session))
    (let ((layer (romacs-agent-ask-open session "q" '(("Pick?" :options ("one" "two") :multi t))))
          (show (symbol-function 'romacs-popup-show)) lines)
      (unwind-protect
          (with-current-buffer layer
            (cl-letf (((symbol-function 'frame-creation-function) #'romacs--create-frame)
                      ((symbol-function 'frame-text-lines) (lambda (&rest _) 50))
                      ((symbol-function 'frame-char-height) (lambda (&rest _) 25))
                      ((symbol-function 'buffer-text-pixel-size)
                       (lambda (buffer window &rest _)
                         (should (eq (window-buffer window) buffer))
                         (should (eq buffer layer))
                         (cons 300 (car heights))))
                      ((symbol-function 'romacs-popup-show)
                       (lambda (kind buffer &rest args)
                         (when (eq buffer layer) (setq lines (plist-get args :lines)))
                         (apply show kind buffer args))))
              (romacs-agent-ask--show layer)
              (should (= lines (car expected)))
              (dolist (edit '(("Other" "alpha" 9) ("Other" "beta" 10) ("alpha" "" 9)))
                (setq heights (cdr heights) expected (cdr expected))
                (goto-char (point-min))
                (search-forward (car edit))
                (cl-letf (((symbol-function 'read-string) (lambda (&rest _) (cadr edit))))
                  (romacs-agent-ask-pick))
                (should (= (count-lines (point-min) (point-max)) (nth 2 edit)))
                (should (= lines (car expected))))))
        (romacs-agent-ask-close-all session)))))

(ert-deftest romacs-agent-ask-refits-custom-rows ()
  (romacs-agent-ask-tests--refit '(200 225 250 225) '(8 9 10 9)))

(ert-deftest romacs-agent-ask-refits-tall-glyphs ()
  ;; A fallback font paints the edit pencil on a 33px row in a 25px frame.
  (romacs-agent-ask-tests--refit '(208 241 274 241) '(9 10 11 10))
  ;; Even tall text is capped at the frame's 50 lines less six.
  (romacs-agent-ask-tests--refit '(1200 1233 1266 1233) '(44 44 44 44)))

(ert-deftest romacs-agent-ask-selection-counts-wrapped-rows ()
  "The box of the row the keys act on lies below every row painted above it."
  (romacs-agent-ask-tests--with-chat session
    (puthash "q" t (romacs-agent-approvals session))
    (cl-letf (((symbol-function 'frame-creation-function) #'romacs--create-frame) (romacs-layer-glass nil))
      (let ((layer (romacs-agent-ask-open session "q" `(("Pick?" :options (,(string-join (make-list 40 "word") " ") "two"))))))
        (unwind-protect
            (with-current-buffer layer
              (romacs-agent-ask--show layer)
              (let* ((frame (romacs-layer--frame-of layer)) (row (lambda () (frame-parameter frame 'romacs-layer-selection)))
                     (first (funcall row)) (columns (window-max-chars-per-line (frame-root-window frame))))
                ;; Title, a blank line, the question.
                (should (= first 3))
                (romacs-agent-ask-next)
                ;; " 1 ○ " and 40 words of five columns, on rows COLUMNS wide.
                (should (= (- (funcall row) first) (ceiling 205.0 columns)))
                ;; Scrolled into the row, point below where it starts.
                (romacs-agent-ask-previous)
                (set-window-start (frame-root-window frame) (+ (pos-bol) columns))
                (goto-char (+ (pos-bol) 150))
                (romacs-agent-ask--follow)
                (should (= (funcall row) 0))))
          (romacs-agent-ask-close-all session))))))

(ert-deftest romacs-agent-ask-place-keeps-the-row-clear ()
  ;; Below the question's row when it fits, else above; nowhere in
  ;; particular when the row is not in view.
  (should (equal (romacs-agent-ask-place 100 20 200 900) '(140 . 760)))
  (should (equal (romacs-agent-ask-place 800 20 200 900) '(580 . 780)))
  ;; Too tall for either side: the roomier one, no taller than it is.
  (should (equal (romacs-agent-ask-place 300 20 700 900) '(340 . 560)))
  (should (equal (romacs-agent-ask-place 700 20 800 900) '(0 . 680)))
  (should-not (romacs-agent-ask-place nil 20 200 900))
  ;; Sized to the room: as many rows as fit; none, no place of its own.
  (should (equal (romacs-agent-ask-fit 8 20 '(140 . 760)) '(140 . 8)))
  (should (equal (romacs-agent-ask-fit 8 20 '(0 . 84)) '(0 . 3)))
  (should-not (romacs-agent-ask-fit 8 20 (romacs-agent-ask-place 60 20 184 130))))

;;; romacs-agent-ask-tests.el ends here

(ert-deftest romacs-agent-ask-own-words-and-digits ()
  (romacs-agent-ask-tests--with-chat session
    (let ((sent nil))
      (cl-letf (((symbol-function 'romacs-agent-respond)
                 (lambda (_session id allow &rest _) (setq sent (list id allow))))
                ((symbol-function 'read-string) (lambda (&rest _) "Neither")))
        (puthash "r2" t (romacs-agent-approvals session))
        (with-current-buffer (romacs-agent-ask-open session "r2" romacs-agent-ask-tests--questions)
          (goto-char (point-min))
          (search-forward "Other")
          (romacs-agent-ask-pick))
        (should (equal sent '("r2" (:answers (("Which way?" . "Neither")) :chosen (("Which way?" "Neither"))))))
        (with-current-buffer (romacs-agent-ask-open session "r3" romacs-agent-ask-tests--questions)
          (cl-letf (((symbol-function 'this-command-keys-vector) (lambda () [?2])))
            (romacs-agent-ask-pick-number)))
        (should (equal sent '("r3" (:answers (("Which way?" . "Virtual")) :chosen (("Which way?" "Virtual"))))))))))
