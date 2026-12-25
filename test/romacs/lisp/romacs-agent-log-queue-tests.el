;;; romacs-agent-log-queue-tests.el --- What waits to be sent, in a chat -*- lexical-binding: t; -*-
(require 'ert)
(require 'cl-lib)
(require 'romacs-mcp)

;; Loading romacs-agent installs romacs-agent-tools: the endpoint's
;; registrations are left as they were.
(let ((romacs-mcp-call-function romacs-mcp-call-function)
      (romacs-mcp-tools (copy-alist romacs-mcp-tools)))
  (require 'romacs-agent)
  (require 'romacs-agent-claude)
  (require 'romacs-agent-log)
  (require 'romacs-agent-menu))
(dolist (helper '(romacs-agent-test-attached romacs-agent-test-stored))
  (require helper (expand-file-name (symbol-name helper) (file-name-directory (or (macroexp-file-name) buffer-file-name)))))

;; These tests start no supervisor or harness.
(advice-add 'romacs-agent--check-companions :override #'ignore)

;; What runs before a redisplay: a batch session has no host to run it.
(unless (fboundp 'romacs--run-window-change-functions)
  (let* ((agent (locate-library "romacs-agent.el"))
         (lisp (or (locate-dominating-file (file-name-directory agent) "bundled.json")
                   (error "No bundled.json above %s" agent))))
    (load (expand-file-name "vm/window-change.el" lisp) nil t)))

;; A test session's write: each message line caught, from the first.
(defmacro romacs-agent-log-queue-tests--writing (sent &rest body)
  "BODY with the text of each message written pushed onto SENT."
  (declare (indent 1))
  `(cl-letf (((symbol-function 'romacs-agent--line)
              (lambda (_ object &optional _journal) (push (gethash "content" (gethash "message" object)) ,sent)))
             ((symbol-function 'romacs-agent--fold-now) #'ignore))
     ,@body))

(defmacro romacs-agent-log-queue-tests--chat (session &rest body)
  "BODY in SESSION's chat, registered as its live view, separator drawn."
  (declare (indent 1))
  `(with-temp-buffer
     (romacs-agent-log-mode)
     (setq romacs-agent-log--session ,session
           romacs-agent-log--end (point-min-marker)
           romacs-agent-log--input (point-min-marker)
           romacs-agent-log--filled t)
     (set-marker-insertion-type romacs-agent-log--end t)
     ;; Loaded, as a session a chat shows live is.
     (puthash (romacs-agent-id ,session) ,session romacs-agent--sessions)
     (puthash (romacs-agent-id ,session) (current-buffer) romacs-agent-log--chats)
     (unwind-protect
         (progn (romacs-agent-log--separator t) ,@body)
       (remhash (romacs-agent-id ,session) romacs-agent-log--chats)
       (remhash (romacs-agent-id ,session) romacs-agent--sessions))))

(defun romacs-agent-log-queue-tests--rows ()
  "The texts of the queued rows the chat shows, in order."
  (let ((at romacs-agent-log--end) (rows nil))
    (while (setq at (text-property-not-all at romacs-agent-log--input 'romacs-agent-log-queued nil))
      (let ((end (or (next-single-property-change at 'romacs-agent-log-queued nil romacs-agent-log--input) romacs-agent-log--input)))
        (push (replace-regexp-in-string "\\`[ »«]*[0-9]+ +" "" (string-trim (buffer-substring-no-properties at end))) rows)
        (setq at end)))
    (nreverse rows)))

(defun romacs-agent-log-queue-tests--compose (text)
  "Make the composer say TEXT, point at its end."
  (goto-char (point-max))
  (delete-region romacs-agent-log--input (point-max))
  (insert text))

(defun romacs-agent-log-queue-tests--key (map key)
  "Run KEY's command in MAP, as typed."
  (call-interactively (keymap-lookup map key)))

(defun romacs-agent-log-queue-tests--answered ()
  "Wait for the chat's draft to be answered (`romacs-agent-submit')."
  (let ((deadline (+ (float-time) 3)))
    (while (and romacs-agent-log--sending (< (float-time) deadline))
      (accept-process-output nil 0.01))
    (should-not romacs-agent-log--sending)))

(defun romacs-agent-log-queue-tests--queue (text)
  "Queue TEXT as its user does: in the composer, C-c C-q, and wait for its answer."
  (romacs-agent-log-queue-tests--compose text)
  (romacs-agent-log-queue-tests--key romacs-agent-log-mode-map "C-c C-q")
  (romacs-agent-log-queue-tests--answered))

(defun romacs-agent-log-queue-tests--row (n)
  "Point to the Nth queued row, by n from the transcript's end."
  (goto-char romacs-agent-log--end)
  (dotimes (_ n) (romacs-agent-log-queue-tests--key romacs-agent-log-queue-map "n")))

(ert-deftest romacs-agent-log-queue-motion-respects-narrowing ()
  (romacs-agent-test-with-store
    (let ((session (romacs-agent-test-attach
                    (romacs-agent--make :id "abcdabcd-0000-4000-8000-000000000000"
                                        :harness 'claude :state 'running) t))
          sent)
      (romacs-agent-log-queue-tests--writing sent
        (romacs-agent-log-queue-tests--chat session
          (dolist (text '("first" "second" "third"))
            (romacs-agent-log-queue-tests--queue text))
          (romacs-agent-log-queue-tests--row 2)
          (let ((here (point)))
            (save-restriction
              (narrow-to-region here (point-max))
              (should-error (romacs-agent-log-queue-previous) :type 'user-error)
              (should (= (point) here (point-min)))
              (romacs-agent-log-queue-next)
              (should (> (point) here))
              (romacs-agent-log-queue-previous)
              (should (= (point) here))
              (romacs-agent-log--separator t)
              (should (buffer-narrowed-p))))
          (should (equal (romacs-agent-log-queue-tests--rows) '("first" "second" "third")))
          (should-not sent))))))

(ert-deftest romacs-agent-log-queue-failed-changes-stay-pending ()
  (romacs-agent-test-with-store
    (make-directory (file-name-directory (romacs-agent-store--file)) t)
    (let* ((id "abcdabcd-0000-4000-8000-000000000000")
           (session (romacs-agent-test-attach (romacs-agent--make :id id :harness 'claude :state 'running) t))
           (sent nil))
      (romacs-agent-log-queue-tests--writing sent
        (romacs-agent-log-queue-tests--chat session
          (romacs-agent-log-queue-tests--queue "first")
          (romacs-agent-log-queue-tests--queue "second")
          (romacs-agent-log-queue-tests--row 1)
          (cl-letf (((symbol-function 'romacs-agent-store--queued-write-file) (lambda (&rest _) (error "disk full"))))
            (dolist (command '(romacs-agent-log-queue-drop romacs-agent-log-queue-later))
              (should (string-match-p "disk full" (error-message-string (should-error (funcall command))))))
            (romacs-agent-log-queue-edit)
            (romacs-agent-log-queue-tests--compose "edited")
            (should (string-match-p "disk full" (error-message-string (should-error (romacs-agent-log-queue-put-back))))))
          (should (equal (romacs-agent-log--draft-raw) "edited"))
          (should (eq romacs-agent-log-queue--editing (car (romacs-agent-queue session))))
          (should (romacs-agent-item-held romacs-agent-log-queue--editing))
          (should (equal (mapcar #'car (romacs-agent-queue session)) '("first" "second")))
          (should (equal (mapcar #'car (romacs-agent-store-queued id)) '("first" "second")))
          (romacs-agent-log-queue-put-back)
          (should (equal (mapcar #'car (romacs-agent-store-queued id)) '("edited" "second")))
          (should-not sent))
        (let ((fresh (romacs-agent-test-attach (romacs-agent--make :id id :harness 'claude :state 'idle) t)))
          (romacs-agent--restore-queue fresh nil)
          (should (equal sent '("edited"))))))))

(ert-deftest romacs-agent-log-queue-interrupt-puts-back-the-edit-first ()
  (dolist (scenario '(edited empty failure))
    (ert-info ((format "%s" scenario))
      (romacs-agent-test-with-store
        (make-directory (file-name-directory (romacs-agent-store--file)) t)
        (let* ((id "abcdabcd-0000-4000-8000-000000000000")
               (session (romacs-agent-test-attach (romacs-agent--make :id id :harness 'claude :state 'running) t))
               (sent nil) (interrupts 0))
          (romacs-agent-log-queue-tests--writing sent
            (romacs-agent-log-queue-tests--chat session
              (dolist (text '("first" "second" "third"))
                (romacs-agent-log-queue-tests--queue text))
              (romacs-agent-log-queue-tests--row 2)
              (romacs-agent-log-queue-edit)
              (romacs-agent-log-queue-tests--compose (if (eq scenario 'empty) "" "edited"))
              (cl-letf (((symbol-function 'romacs-agent-interrupt)
                         (lambda (live)
                           (cl-incf interrupts)
                           (should (eq live session))
                           (should-not romacs-agent-log-queue--editing)
                           (let ((expected (list "first" (if (eq scenario 'empty) "second" "edited") "third")))
                             (should (equal (mapcar #'car (romacs-agent-queue live)) expected))
                             (should (equal (mapcar #'car (romacs-agent-store-queued id)) expected))))))
                (if (eq scenario 'failure)
                    (cl-letf (((symbol-function 'romacs-agent-store--queued-write-file) (lambda (&rest _) (error "disk full"))))
                      (should (string-match-p
                               "disk full"
                               (error-message-string
                                (should-error (romacs-agent-log-queue-tests--key romacs-agent-log-mode-map "C-c C-k")
                                              :type 'user-error))))
                      (should (equal (romacs-agent-log--draft-raw) "edited"))
                      (should (eq romacs-agent-log-queue--editing (cadr (romacs-agent-queue session))))
                      (should (romacs-agent-item-held romacs-agent-log-queue--editing)))
                  (romacs-agent-log-queue-tests--key romacs-agent-log-mode-map "C-c C-k")))
              (should (= interrupts (if (eq scenario 'failure) 0 1)))
              (should-not sent))))))))

(ert-deftest romacs-agent-log-queue-acceptance ()
  ;; Three queued as the user does; the second edited in the composer, the
  ;; first dropped, by their keys: from the first write to the last, the
  ;; agent gets exactly the edited second, then the third, in order, and
  ;; the store keeps what the queue holds, no more.
  (romacs-agent-test-with-store
    (make-directory (file-name-directory (romacs-agent-store--file)) t)
    (let* ((id "c0c0c0c0-0000-4000-8000-000000000000")
           (session (romacs-agent-test-attach
                     (romacs-agent--make :id id :harness 'claude :state 'running :title "q")
                     t))
           (sent nil))
      (romacs-agent-log-queue-tests--writing sent
        (romacs-agent-log-queue-tests--chat session
          (romacs-agent-log-queue-tests--queue "first")
          (romacs-agent-log-queue-tests--queue "second")
          (romacs-agent-log-queue-tests--queue "third")
          (should (equal (romacs-agent-log-queue-tests--rows) '("first" "second" "third")))
          ;; n twice, e: the second in the composer, held in its place.
          (romacs-agent-log-queue-tests--row 2)
          (romacs-agent-log-queue-tests--key romacs-agent-log-queue-map "e")
          (should (equal (buffer-substring-no-properties romacs-agent-log--input (point-max)) "second"))
          (should (romacs-agent-item-held (cadr (romacs-agent-queue session))))
          (should (text-property-search-backward 'romacs-agent-log-queued nil nil))
          ;; The held mark is the glyph table's, a customised one too.
          (let ((romacs-agent-glyph-alist (cons '(queue-held . "H>") romacs-agent-glyph-alist)))
            (romacs-agent-log--separator t)
            (should (string-match-p "H>2 +second" (buffer-substring-no-properties romacs-agent-log--end romacs-agent-log--input))))
          (romacs-agent-log--separator t)
          (romacs-agent-log-queue-tests--compose "second, edited")
          ;; RET: back in its place, said anew, nothing sent.
          (romacs-agent-log-queue-tests--key romacs-agent-log-mode-map "RET")
          (should (string-empty-p (buffer-substring-no-properties romacs-agent-log--input (point-max))))
          (should (equal (romacs-agent-log-queue-tests--rows) '("first" "second, edited" "third")))
          (should (equal (mapcar #'car (romacs-agent-store-queued id)) '("first" "second, edited" "third")))
          ;; d on the first.
          (romacs-agent-log-queue-tests--row 1)
          (romacs-agent-log-queue-tests--key romacs-agent-log-queue-map "d")
          (should (equal (romacs-agent-log-queue-tests--rows) '("second, edited" "third")))
          (should (equal (mapcar #'car (romacs-agent-store-queued id)) '("second, edited" "third")))
          (should-not sent)
          ;; The turn ends, then the next: each goes at a turn's end, its
          ;; row gone as it goes.
          (dotimes (_ 3)
            (setf (romacs-agent-state session) 'idle)
            (romacs-agent--dispatch session))
          (should-not (romacs-agent-log-queue-tests--rows))))
      (should (equal (nreverse sent) '("second, edited" "third")))
      (should-not (romacs-agent-queue session))
      (should-not (romacs-agent-store-queued id)))))

(ert-deftest romacs-agent-log-queue-holds-what-is-edited ()
  ;; Held to edit, the head and what waits behind it wait; an empty
  ;; composer puts it back as it was, and it goes.
  (let* ((session (romacs-agent-test-attach
                   (romacs-agent--make :id "c1c1c1c1-0000-4000-8000-000000000000" :harness 'claude :state 'running)
                   t))
         (sent nil))
    (romacs-agent-log-queue-tests--writing sent
      (romacs-agent-log-queue-tests--chat session
        (romacs-agent-log-queue-tests--queue "one")
        (romacs-agent-log-queue-tests--queue "two")
        (romacs-agent-log-queue-tests--row 1)
        (romacs-agent-log-queue-tests--key romacs-agent-log-queue-map "RET")
        (setf (romacs-agent-state session) 'idle)
        (romacs-agent--dispatch session)
        (should-not sent)
        (romacs-agent-log-queue-tests--compose "")
        (romacs-agent-log-queue-tests--key romacs-agent-log-mode-map "RET")
        (should (equal (romacs-agent-log-queue-tests--rows) '("one" "two")))
        (romacs-agent--dispatch session)
        (should (equal sent '("one")))))))

(ert-deftest romacs-agent-log-queue-put-back-clears-the-composer-images ()
  ;; An edit holding an image link, put back: the composer empties as a
  ;; send empties it, its image overlays gone with the text.
  (let ((session (romacs-agent-test-attach
                  (romacs-agent--make :id "c2c2c2c2-0000-4000-8000-000000000000" :harness 'claude :state 'running)
                  t))
        (image (make-temp-file "romacs-queue" nil ".png")))
    (unwind-protect
        (romacs-agent-log-queue-tests--chat session
          (romacs-agent-log-queue-tests--queue "one")
          (romacs-agent-log-queue-tests--row 1)
          (romacs-agent-log-queue-tests--key romacs-agent-log-queue-map "e")
          (cl-letf ((timer-list nil) (timer-idle-list nil)
                    ;; A link is marked where its file's image can be read.
                    ((symbol-function 'romacs-image-header-size) (lambda (_) '(1 . 1))))
            (romacs-agent-log-queue-tests--compose (romacs-agent-log-images-link image))
            (romacs--timer-check)
            (should romacs-agent-log-images--composer)
            (romacs-agent-log-queue-tests--key romacs-agent-log-mode-map "RET")
            (romacs--timer-check)
            (should (string-empty-p (buffer-substring-no-properties romacs-agent-log--input (point-max))))
            (should-not romacs-agent-log-images--composer)))
      (delete-file image))))

(ert-deftest romacs-agent-log-queue-a-steer-never-passes-a-hold ()
  ;; A steer passes what waits for a new turn, not what its user holds.
  (let ((session (romacs-agent-test-attach
                  (romacs-agent--make :id "c3c3c3c3-0000-4000-8000-000000000000" :harness 'claude :state 'running)
                  t)))
    (let ((next (romacs-agent-item "next" :kind 'next :user t))
          (held (romacs-agent-item "held" :kind 'next :user t))
          (steer (romacs-agent-item "steer" :kind 'now)))
      (setf (romacs-agent-item-turn steer) (romacs-agent-turns session))
      (dolist (item (list next held steer)) (romacs-agent--enqueue session item))
      (cl-letf (((symbol-function 'romacs-agent--steerable-p) #'always))
        (should (eq (romacs-agent--next-item session) steer))
        (should (romacs-agent-queue-hold session held t))
        (should-not (romacs-agent--next-item session))))))

(ert-deftest romacs-agent-log-queue-moves-and-keeps-others-messages ()
  ;; M-p and M-n change places, and being put first with them; another
  ;; session's message, or Romacs's own, shows but does not change; a
  ;; draft in the composer is never overwritten; the ends say so.
  (let ((session (romacs-agent-test-attach
                  (romacs-agent--make :id "c2c2c2c2-0000-4000-8000-000000000000" :harness 'claude :state 'running)
                  t)))
    (romacs-agent-log-queue-tests--chat session
      (romacs-agent-log-queue-tests--queue "mine")
      (romacs-agent-send-later session "theirs" nil nil nil (list (list :from "lane x" :text "theirs")))
      (romacs-agent--enqueue session (romacs-agent-item "Romacs's own"))
      (romacs-agent-log-queue-tests--queue "last")
      (setf (romacs-agent-item-front (car (romacs-agent-queue session))) t)
      (romacs-agent-log-queue-tests--row 1)
      (romacs-agent-log-queue-tests--key romacs-agent-log-queue-map "M-n")
      (should (equal (romacs-agent-log-queue-tests--rows) '("theirs" "mine" "Romacs's own" "last")))
      ;; Another's mark is the table's; marks of one width keep the
      ;; numbers in a column.
      (let ((romacs-agent-glyph-alist (append '((queue-held . "H>>") (queue-other . "O")) romacs-agent-glyph-alist)))
        (romacs-agent-log--separator t)
        (let* ((shown (buffer-substring-no-properties romacs-agent-log--end romacs-agent-log--input))
               (column (lambda (regexp) (and (string-match regexp shown)
                                             (- (match-beginning 1) (save-match-data
                                                                      (or (cl-position ?\n shown :end (match-beginning 1) :from-end t) -1))
                                                1)))))
          (should (string-match-p "  O  1 +theirs" shown))
          ;; Another's, one column, and one's own, none, padded to the
          ;; held mark's three: every number in one column.
          (should (equal (funcall column "O *\\([0-9]\\) +theirs") (funcall column "^ *\\([0-9]\\) +mine")))
          (should (= (funcall column "O *\\([0-9]\\) +theirs") 5))))
      (romacs-agent-log--separator t)
      (should (equal (romacs-agent-item-text (romacs-agent-log-queue--item-at)) "mine"))
      ;; Put first goes with the place.
      (should (romacs-agent-item-front (car (romacs-agent-queue session))))
      (should-not (romacs-agent-item-front (cadr (romacs-agent-queue session))))
      (romacs-agent-log-queue-tests--key romacs-agent-log-queue-map "M-p")
      (should (equal (romacs-agent-log-queue-tests--rows) '("mine" "theirs" "Romacs's own" "last")))
      (should-error (romacs-agent-log-queue-tests--key romacs-agent-log-queue-map "M-p") :type 'user-error)
      (romacs-agent-log-queue-tests--row 2)
      (should-error (romacs-agent-log-queue-tests--key romacs-agent-log-queue-map "d") :type 'user-error)
      (romacs-agent-log-queue-tests--row 3)
      (should-error (romacs-agent-log-queue-tests--key romacs-agent-log-queue-map "e") :type 'user-error)
      (should-not (romacs-agent-queue-drop session (nth 2 (romacs-agent-queue session))))
      (romacs-agent-log-queue-tests--compose "a draft")
      (romacs-agent-log-queue-tests--row 1)
      (should-error (romacs-agent-log-queue-tests--key romacs-agent-log-queue-map "e") :type 'user-error)
      (should (equal (buffer-substring-no-properties romacs-agent-log--input (point-max)) "a draft")))))

(ert-deftest romacs-agent-log-queue-acts-only-on-the-row-at-point ()
  ;; From the composer the menu's rows are inapt and the commands say
  ;; where to go; on a row they act on it, and at an end a move is inapt.
  (let ((session (romacs-agent-test-attach
                  (romacs-agent--make :id "c4c4c4c4-0000-4000-8000-000000000000" :harness 'claude :state 'running)
                  t)))
    (romacs-agent-log-queue-tests--chat session
      (romacs-agent-log-queue-tests--queue "a")
      (romacs-agent-log-queue-tests--queue "b")
      (goto-char (point-max))
      (should (romacs-agent-log-queue-not-here-p))
      (should-error (romacs-agent-log-queue-drop) :type 'user-error)
      (should-error (romacs-agent-log-queue-sooner) :type 'user-error)
      (should (equal (romacs-agent-log-queue-tests--rows) '("a" "b")))
      (romacs-agent-log-queue-tests--row 1)
      (should-not (romacs-agent-log-queue-not-here-p))
      (should (romacs-agent-log-queue-not-here-p -1))
      (should-not (romacs-agent-log-queue-not-here-p 1))
      ;; Edit inapt with a draft; drop inapt on the one being edited.
      (should-not (romacs-agent-log-queue-cannot-edit-p))
      (romacs-agent-log-queue-tests--key romacs-agent-log-queue-map "e")
      (romacs-agent-log-queue-tests--row 1)
      (should (romacs-agent-log-queue-cannot-edit-p))
      (should (romacs-agent-log-queue-cannot-drop-p)))))

(ert-deftest romacs-agent-log-queue-a-held-message-gone-leaves-a-draft ()
  ;; Taken from the queue while held (its records failed it): putting it
  ;; back says so, and the composer keeps its text as a draft.
  (let ((session (romacs-agent-test-attach
                  (romacs-agent--make :id "c5c5c5c5-0000-4000-8000-000000000000" :harness 'claude :state 'running)
                  t)))
    (romacs-agent-log-queue-tests--chat session
      (romacs-agent-log-queue-tests--queue "gone soon")
      (romacs-agent-log-queue-tests--row 1)
      (romacs-agent-log-queue-tests--key romacs-agent-log-queue-map "e")
      ;; Saved while held: a desktop keeps it as the queue does.
      (should (equal (plist-get (romacs-agent-log--desktop-save nil) :draft) ""))
      (romacs-agent--dequeue session (car (romacs-agent-queue session)))
      ;; Gone, then saved before RET: the composer's text is the draft.
      (should (equal (plist-get (romacs-agent-log--desktop-save nil) :draft) "gone soon"))
      (should-error (romacs-agent-log-queue-tests--key romacs-agent-log-mode-map "RET") :type 'user-error)
      (should-not romacs-agent-log-queue--editing)
      (should (equal (buffer-substring-no-properties romacs-agent-log--input (point-max)) "gone soon")))))

(ert-deftest romacs-agent-log-queue-streamed-text-reads-neither-queue-nor-header ()
  "Text streamed makes no queued row and reads no header, however much it
is; a message changed in place shows all the same, and so does usage."
  (romacs-agent-test-with-store
    (let ((session (romacs-agent-test-attach
                    (romacs-agent--make :id "abcdabcd-0000-4000-8000-000000000000" :harness 'claude :state 'running
                                        :context-window 100)
                    t))
          (rows (symbol-function 'romacs-agent-log-queue-rows))
          (inputs (symbol-function 'romacs-agent-ui--header-inputs))
          (made nil) (sent nil))
      (romacs-agent-log-queue-tests--writing sent
        (romacs-agent-log-queue-tests--chat session
          (romacs-agent-log-queue-tests--queue "first")
          (romacs-agent-log-queue-tests--queue "second")
          (romacs-agent--raise session (list :type 'delta :text "word "))
          (cl-letf (((symbol-function 'romacs-agent-log-queue-rows)
                     (lambda (&rest args) (push 'rows made) (apply rows args)))
                    ((symbol-function 'romacs-agent-ui--header-inputs)
                     (lambda (&rest args) (push 'header made) (apply inputs args))))
            (dotimes (_ 100) (romacs-agent--raise session (list :type 'delta :text "word ")))
            (should-not made)
            (should (string-search "word word" (buffer-substring-no-properties (point-min) romacs-agent-log--end)))
            (romacs-agent-queue-edit session (car (romacs-agent-queue session)) "said anew")
            (should (memq 'rows made))
            (should (equal (romacs-agent-log-queue-tests--rows) '("said anew" "second")))
            (romacs-agent--raise session (list :type 'usage :context-used 40))
            (should (string-search "40%" header-line-format))))))))

;;; What it keeps of the store's windows

(ert-deftest romacs-agent-log-queue-a-stale-order-loses-nothing ()
  ;; The worst the queue view leaves: a restore's order write that failed,
  ;; retried after the user moved a message, lands last.  It puts places
  ;; back as they were; every message, as last said, is still kept.
  (romacs-agent-test-with-store
    (make-directory (file-name-directory (romacs-agent-store--file)) t)
    (let* ((id "c8c8c8c8-0000-4000-8000-000000000000")
           (session (romacs-agent-test-attach (romacs-agent--make :id id :harness 'claude :state 'running) t)))
      (romacs-agent-send-later session "a" nil nil nil nil t)
      (romacs-agent-send-later session "b" nil nil nil nil t)
      (let ((stale (mapcar (lambda (item) (cons (romacs-agent-item-id item) (romacs-agent-item-position item)))
                           (romacs-agent-queue session))))
        (should (romacs-agent-queue-move session (car (romacs-agent-queue session)) 1))
        (should (romacs-agent-queue-edit session (car (romacs-agent-queue session)) "b, said anew"))
        (should (equal (mapcar #'car (romacs-agent-store-queued id)) '("b, said anew" "a")))
        ;; The stale order lands after.
        (romacs-agent-store--queued-places id stale)
        (should (equal (sort (mapcar #'car (romacs-agent-store-queued id)) #'string<) '("a" "b, said anew")))))))

(ert-deftest romacs-agent-log-queue-keys-run-in-the-chat ()
  ;; Its row's keys and the menu's rows run commands of this mode.
  (dolist (key '("n" "p" "e" "RET" "d" "M-p" "M-n"))
    (let ((command (keymap-lookup romacs-agent-log-queue-map key)))
      (should (commandp command))
      (should (memq 'romacs-agent-log-mode (command-modes command)))))
  (let (commands)
    (map-keymap (lambda (_ binding)
                  ;; A menu row's (menu-item NAME COMMAND . PROPS).
                  (when (eq (car-safe binding) 'menu-item) (setq binding (nth 2 binding)))
                  (when (symbolp binding) (push binding commands)))
                romacs-agent-menu-map)
    (dolist (command '(romacs-agent-log-queue-edit romacs-agent-log-queue-drop
                       romacs-agent-log-queue-sooner romacs-agent-log-queue-later))
      (should (memq command commands)))))

(ert-deftest romacs-agent-log-queue-rows-scale ()
  ;; Many waiting: one row each, drawn in time linear in their number.
  (let* ((items (lambda (n) (mapcar (lambda (i) (romacs-agent-item (format "message %d" i) :kind 'next)) (number-sequence 1 n))))
         (time (lambda (n) (let ((list (funcall items n)) (start (float-time)))
                             (romacs-agent-log-queue-rows list 80)
                             (- (float-time) start)))))
    ;; Its label, then one row each.
    (should (= (length (split-string (romacs-agent-log-queue-rows (funcall items 50) 80) "\n" t)) 51))
    (funcall time 200)
    ;; Ten times the rows, well under a hundred times the time.
    (let ((small (max (funcall time 200) 1e-4)) (large (funcall time 2000)))
      (should (< large (* 40 small))))))

;; romacs#313: messages left waiting by a harness's exit say, under the
;; queue, that they go once it is resumed: as long as it holds, once
;; however many exits or replays say it.

(defun romacs-agent-log-queue-tests--resume-lines ()
  "How many lines under the queue say its messages wait for a resume."
  (let ((text (buffer-substring-no-properties romacs-agent-log--end romacs-agent-log--input)))
    (cl-count-if (lambda (line) (string-search "delivery waits for a resume" line)) (split-string text "\n"))))

(ert-deftest romacs-agent-log-queue-an-exit-says-delivery-waits-for-a-resume ()
  (let* ((session (romacs-agent-test-attach
                   (romacs-agent--make :id "c3c3c3c3-0000-4000-8000-000000000000" :harness 'claude
                                       :state 'running :title "q" :dir (make-temp-file "q-" t))
                   t)))
    (unwind-protect
        (romacs-agent-log-queue-tests--chat session
          (romacs-agent-send-later session "after the turn")
          (romacs-agent-log--separator)
          (should (equal (romacs-agent-log-queue-tests--rows) '("after the turn")))
          (should (= (romacs-agent-log-queue-tests--resume-lines) 0))
          ;; Its harness exits live, its attachment goes: nothing resumes it.
          (romacs-agent--raise session '(:type exit :status 0 :seq 7))
          (delete-process (romacs-agent-connection session))
          (setf (romacs-agent-connection session) nil)
          (romacs-agent-log--separator)
          (should (= (romacs-agent-log-queue-tests--resume-lines) 1))
          ;; Its face is named, and the command says itself by its key.
          (let ((line (romacs-agent-log-queue--resume-line session)))
            (should (eq (get-text-property 4 'face line) 'romacs-agent-log-queued-resume))
            (should (string-search (key-description (where-is-internal 'romacs-agent-chat-resume nil t)) line)))
          ;; The same exit replayed, and another: said once still.
          (romacs-agent--raise session '(:type exit :status 0 :seq 7))
          (romacs-agent--raise session '(:type exit :status 1 :seq 9))
          (romacs-agent-log--separator)
          (should (= (romacs-agent-log-queue-tests--resume-lines) 1))
          ;; Resumed (starting), it is said no more.
          (setf (romacs-agent-state session) 'starting)
          (romacs-agent-log--separator)
          (should (= (romacs-agent-log-queue-tests--resume-lines) 0)))
      (delete-directory (romacs-agent-dir session) t))))

(ert-deftest romacs-agent-log-queue-a-replayed-exit-says-delivery-waits ()
  ;; Records read back with no attachment (a restart's), ending in an exit.
  (let ((session (romacs-agent--make :id "c4c4c4c4-0000-4000-8000-000000000000" :harness 'claude
                                     :state 'idle :title "q" :dir (make-temp-file "q-" t))))
    (unwind-protect
        (romacs-agent-log-queue-tests--chat session
          (romacs-agent--enqueue session (romacs-agent-item "kept" :kind 'next))
          (romacs-agent--raise session '(:type exit :status 0 :seq 3))
          (romacs-agent-log--separator)
          (should (= (romacs-agent-log-queue-tests--resume-lines) 1))
          ;; Nothing waiting: nothing said.
          (romacs-agent--dequeue session (car (romacs-agent-queue session)))
          (romacs-agent-log--separator)
          (should (= (romacs-agent-log-queue-tests--resume-lines) 0)))
      (delete-directory (romacs-agent-dir session) t))))

(ert-deftest romacs-agent-log-queue-a-stopped-session-promises-its-resume ()
  ;; Stopped here, it resumes for them: no line says they wait.
  (let ((session (romacs-agent--make :id "c5c5c5c5-0000-4000-8000-000000000000" :harness 'claude
                                     :state 'idle :title "q" :dir (make-temp-file "q-" t))))
    (unwind-protect
        (romacs-agent-log-queue-tests--chat session
          (romacs-agent--set-stopped session t)
          (romacs-agent--enqueue session (romacs-agent-item "kept" :kind 'next))
          (romacs-agent--raise session '(:type exit :status 0 :seq 3))
          (romacs-agent-log--separator)
          (should (= (romacs-agent-log-queue-tests--resume-lines) 0)))
      (delete-directory (romacs-agent-dir session) t))))

(ert-deftest romacs-agent-log-queue-the-resume-line-names-the-chat-s-own-key ()
  ;; The key the chat's active maps bind now, a local one too: never its
  ;; mode's map alone.
  (let ((session (romacs-agent--make :id "c6c6c6c6-0000-4000-8000-000000000000" :harness 'claude
                                     :state 'idle :title "q" :dir (make-temp-file "q-" t))))
    (unwind-protect
        (romacs-agent-log-queue-tests--chat session
          (romacs-agent--enqueue session (romacs-agent-item "kept" :kind 'next))
          (romacs-agent--raise session '(:type exit :status 0 :seq 3))
          (let ((map (make-sparse-keymap)))
            (define-key map (kbd "C-c z") #'romacs-agent-chat-resume)
            (use-local-map map))
          (should (string-search "C-c z" (romacs-agent-log-queue--resume-line session))))
      (delete-directory (romacs-agent-dir session) t))))

(ert-deftest romacs-agent-log-queue-says-what-claude-has-yet-to-take ()
  ;; Its lines are as Claude Code 2.1.354 wrote them for messages sent
  ;; while a command ran, two of them alike.
  (let* ((session (romacs-agent--make :id "held" :harness 'claude :state 'idle :caught-up t))
         (romacs-agent-event-functions (list #'romacs-agent-log--on-event))
         (seq 0))
    (romacs-agent-log-queue-tests--chat session
      (cl-labels ((journal (way line)
                    (romacs-agent--record session (romacs-mcp--object way line "seq" (cl-incf seq) "t" (float seq))))
                  (say (text uuid)
                    (journal "in" (romacs-mcp--object
                                   "type" "user" "uuid" uuid "romacsRequest" (1+ seq)
                                   "message" (romacs-mcp--object "role" "user" "content" text))))
                  (queue (uuid state)
                    (journal "out" (romacs-mcp--object "type" "command_lifecycle" "command_uuid" uuid "state" state)))
                  (held () (let ((rows (buffer-substring-no-properties romacs-agent-log--end romacs-agent-log--input)))
                             (cl-count-if (lambda (line) (string-match-p "and this · queued" line)) (split-string rows "\n"))))
                  (said () (how-many "and this" (point-min) romacs-agent-log--end)))
        (say "run it" "u1")
        (queue "u1" "queued")
        (queue "u1" "started")
        ;; Sent, and nothing reported: nothing claimed.
        (say "and this" "u2")
        (should (= 0 (held)))
        (queue "u2" "queued")
        (say "and this" "u3")
        (queue "u3" "queued")
        (should (= 2 (held)))
        (should (= 2 (said)))
        (queue "u2" "started")
        (should (= 1 (held)))
        (queue "u3" "started")
        (should (= 0 (held)))
        (should (= 2 (said)))
        ;; What it held goes with its harness.
        (say "and this" "u4")
        (queue "u4" "queued")
        (should (= 1 (held)))
        (journal "exit" 1)
        (should (= 0 (held)))
        (should (= 3 (said)))))))

(defun romacs-agent-log-queue-tests--dispatch (session via)
  "Release SESSION's queued message VIA the indicated dispatch path."
  (unless (eq via 'completion) (setf (romacs-agent-state session) 'idle))
  (pcase via
    ('filter
     (let ((host (romacs-agent-connection session)))
       (setf (romacs-agent-caught-up session) nil)
       (process-put host 'romacs-agent session)
       (romacs-agent--filter host '("{\"attached\":1}"))))
    ('renewal
     (romacs-agent-renew--hold session 'test)
     (romacs-agent-renew--release session 'test))
    ('completion (romacs-agent--complete-turn session '(:type done :seq 1 :text "done")))
    ('timer (romacs-agent--dispatch-soon session))))

(ert-deftest romacs-agent-log-queue-failed-transport ()
  (require 'romacs-agent-renew)
  (dolist (via '(completion renewal filter timer admission))
    (dolist (harness '(claude codex agy))
      (romacs-agent-test-with-store
        (make-directory (romacs-agent--state-root) t)
        (let* ((id (romacs-agent--uuid))
               (session (romacs-agent-test-attach
                         (romacs-agent--make :id id :harness harness :title "test" :harness-session "thread"
                                             :state (if (eq via 'admission) 'idle 'running)) t))
               (refusal (symbol-function 'romacs-agent-log--not-sent))
               (refusals 0) failed)
          (romacs-agent--apply-driver-state session '(:thread "thread" :session "thread"))
          (romacs-agent-log-queue-tests--chat session
            (cl-letf (((symbol-function 'romacs-agent-log--not-sent)
                       (lambda (answer) (cl-incf refusals) (funcall refusal answer)))
                      ((symbol-function 'process-send-string)
                       (lambda (p _) (setq failed t) (delete-process p) (error "Lost test transport"))))
              (if (not (eq via 'admission))
                  (progn
                    (romacs-agent-log-queue-tests--queue "later")
                    (romacs-agent-log-queue-tests--dispatch session via)
                    (let ((deadline (+ (float-time) 3)))
                      (while (and (not failed) (< (float-time) deadline))
                        (accept-process-output nil 0.01)))
                    (should failed)
                    (should (equal (romacs-agent-log-queue-tests--rows) '("later")))
                    (should (equal (mapcar #'car (romacs-agent-store-queued id)) '("later")))
                    (should (= (how-many "Lost test transport" (point-min) (point-max)) 1))
                    (should (zerop refusals)))
                (romacs-agent-log-queue-tests--compose "typed")
                (romacs-agent-log--submit 'send)
                (romacs-agent-log-queue-tests--answered)
                (should failed)
                (should (= refusals 1))
                (should-not (string-search "Lost test transport" (buffer-string)))
                (should-not (romacs-agent-store-queued id))
                (should (equal (romacs-agent-log--draft) "typed"))))))))))

(provide 'romacs-agent-log-queue-tests)
;;; romacs-agent-log-queue-tests.el ends here
