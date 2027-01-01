;;; rmc-card-tests.el --- The pages of a question's help card  -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'rmc)
(require 'rmc-test-ask)
(require 'romacs-popup)

(ert-deftest rmc-card-pages-have-no-empty-edge ()
  (should (equal (rmc--card-pages '("" "a" "" "b" "c" "" "" "d" "e" "") 3)
                 '(("a" "" "b") ("c") ("d" "e"))))
  (should (equal (rmc--card-pages '("a" "b" "c" "d" "e") 3) '(("a" "b" "c") ("d" "e"))))
  (should (equal (rmc--card-pages '("a" "" "") 2) '(("a")))))

;; Red when a short page pulls the row that turns the pages up.
(ert-deftest rmc-card-foot-stays-on-every-page ()
  (let ((pages '(("a" "b") ("c") ("d" "e"))))
    (dotimes (page 3)
      (let ((rows (rmc--card-page pages page 3 ??)))
        (should (= (length rows) 3))
        (should (get-text-property 0 'rmc-turn (nth 2 rows))))))
  ;; No row is made up where the card has none to spare, nor in a card of one page.
  (should (= (length (rmc--card-page '(("a" "b" "c") ("d")) 1 2 ??)) 2))
  (should (equal (rmc--card-page '(("a")) 0 5 ??) '("a"))))

;; Red when a card of one row keeps to itself that it has more, or which key shows it.
(ert-deftest rmc-card-of-one-row-says-that-it-has-more ()
  (let* ((rmc-tests--asker #'read-char-choice) (noninteractive nil) (help-char ?\C-h) (max-mini-window-height 2) (rmc-tests--rows 1)
         (text (concat "Seminar.org was changed by another program while you edited it.\nThe copy on disk has the exercises of chapter five.\n"
                       "Yours has the proofs of chapter six.\nWhich one do you want to keep? (d, m) ")))
    (dolist (columns '(28 35 58))
      ;; The question has a column less, for the glyph that would continue it.
      (cl-letf (((symbol-function 'romacs-popup-room) (lambda (_) (cons (1+ columns) 30))))
        (let* ((keys (apply #'vconcat (make-list 16 [?\C-h f8])))
               (cards (mapcar (lambda (state) (car (nth 2 state))) (nth 2 (rmc-tests--ask (vconcat keys [?d]) text '(?d ?m)))))
               (count (progn (should (string-match " 1/\\([0-9]+\\) · C-h\\'" (car cards))) (string-to-number (match-string 1 (car cards))))))
          (should (< 1 count 17))
          (cl-loop for card in cards for page from 1 to count do
                   (should (string-suffix-p (format " %d/%d · C-h" page count) card))
                   (should (<= (string-width card) (1+ columns))))
          ;; What the question has whole is not here again.
          (let ((told (mapconcat (lambda (card) (string-trim-right (replace-regexp-in-string " +[0-9]+/[0-9]+ · C-h\\'" "" card))) (take count cards) " ")))
            (should (string-search "chapter six." told))
            (should (string-prefix-p told (string-replace "\n" " " text)))))))))

;; Red when a card wider than its question touches the frame's left edge.
(ert-deftest rmc-card-keeps-the-margin-at-the-left ()
  "Unless its question is nearer the edge: then it starts with that."
  (cl-letf (((symbol-function 'romacs-popup-room) (lambda (_) '(60 . 20))))
    (pcase-dolist (`(,start . ,left) `((20 . ,romacs-layer-margin) (5 . 5)))
      (cl-letf (((symbol-function 'rmc--boxes) (lambda (_) `((,start 0 ,(+ start 20) 2)))))
        (should (equal (nth 1 (rmc--card-plan `(nil nil . ,(make-string 50 ?x)))) left))))))

;; Red when a narrow room hides a key that answers, or all of the question.
(ert-deftest rmc-narrow-question-says-every-key ()
  (let ((kinds (mapcar (lambda (key) (list key (format "kind %c" key))) (string-to-list "fvgmnace"))))
    (dolist (rows '(2 3))
      (cl-loop for columns from 24 to 60
               for said = (rmc--question "Find by kind" kinds (list columns rows))
               for shown = (rmc--refuse said t)
               do (should (string-match-p "\\`[^ \n]" said))
               do (should (rmc--fits-p shown columns rows))
               do (dolist (kind kinds) (should (string-match-p (format "\\_<%c\\_>" (car kind)) (substring shown (rmc--cursor shown)))))
               do (should (string-match-p "\\?\\(?:.help\\)? *\\'" said))))))

;; Red when a question is laid out for more columns than its box has: the rows
;; that wrap then push its last one, with the keys, out of sight.
(ert-deftest rmc-tall-question-has-the-room-of-its-box ()
  (require 'romacs-complete-panel)
  (let ((column (frame-char-width)))
    (with-temp-buffer
      (insert (rmc--question (concat "Provider error:\n" (apply #'concat (make-list 14 "  at handler (service/file.js:120:33)\n")) "Retry?")
                             '((?y "yes") (?n "no"))))
      (cl-letf (((symbol-function 'romacs--minibuffer-host) (lambda (_) (selected-frame)))
                ((symbol-function 'romacs-complete--prompt-room) (lambda (_) (* 140 column)))
                (romacs-complete-center-width 0.4))
        (let ((box (/ (romacs-complete--prompt-box (romacs-complete--measure-prompt (current-buffer) column (* 140 column)) (* 140 column) column) column)))
          (should (< box 70))
          (should (< (car (rmc--prompt-room)) box)))
        (goto-char (point-max))
        (insert (make-string 80 ?x))
        (should (> (car (rmc--prompt-room)) 80))))))

;; Red when the cut joins the start of one line to the end of another, which
;; reads as a line that was never there: a file nobody named, in one to delete.
(ert-deftest rmc-tall-question-is-cut-between-lines ()
  (cl-flet ((said (question columns rows)
              (let ((lines (split-string (substring-no-properties (rmc--question question '((?y "yes") (?n "no")) (list columns rows))) "\n")))
                (should (<= (length (rmc--card-rows lines columns)) rows))
                lines)))
    (let* ((steps (cl-loop for i from 1 to 14 collect (format "  at step%d (file%d.js:%d)" i (* 7 i) (* 31 i))))
           (trace (concat "Provider error:\n" (string-join steps "\n") "\nRetry?")))
      (cl-loop for rows from 4 to 12 for lines = (said trace 60 rows)
               do (should (string-match-p "\n… [0-9]+ more\nRetry" (string-join lines "\n")))
               do (dolist (line lines) (should (or (member line steps) (string-match-p "\\`\\(?:Provider error:\\'\\|… [0-9]+ more\\'\\|Retry\\? \\)" line))))))
    ;; The outer lines are cut where they are, also with none between them.
    (let ((two "Delete prod/2026/december/billing/items.db\n       test/2026/december/billing/cache.db?"))
      (pcase-let ((`(,above ,below) (said two 42 2)))
        (should (equal above "Delete prod/2026/december/billing/items.db"))
        (should (string-match-p "\\`test/2026.*….*cache\\.db\\? +y" below)))
      (should (string-match-p "\\`Delete prod/2026.*…\\'" (car (said two 34 2))))
      (should (string-match-p "\\`Delete prod/2026.*items\\.db… +y" (car (said two 80 1)))))
    ;; Lines wider than the room fill it, each with what is left of it.
    (let ((lines (said (concat "Provider error:\n" (make-string 900 ?a) "\n" (make-string 900 ?b) "\nRetry?") 134 9)))
      (should (< 700 (length (string-join lines))))
      (dolist (line lines) (should-not (string-match-p "a.*b" line))))
    ;; One that no room holds takes no short one with it, and leaves no row empty.
    (let ((long (make-string 1200 ?a)))
      (pcase-let ((`(,_ ,one ,two ,start . ,_) (said (concat "Provider error:\n  at step1\n  at step2\n" long "\n  at step3\nRetry?") 60 6)))
        (should (equal (list one two) '("  at step1" "  at step2")))
        (should (string-match-p "\\`a+…\\'" start)))
      (should (length= (said (concat "Provider error:\n" long "\n  at step2\nRetry?") 60 9) 9)))
    ;; One long line still keeps both its ends.
    (should (string-match-p "\\`File projx+…x* ?open\\? +y"
                            (string-join (said (concat "File proj" (make-string 90 ?x) " open?") 30 2) " ")))))

;; Red when a question under another says keys, which the other takes, or has
;; none after it: also laid out again meanwhile, and however a drawing ends.
(ert-deftest rmc-question-under-another-says-no-key ()
  (let ((choices '((?y "yes") (?n "no"))) said fail)
    (cl-letf (((symbol-function 'rmc--card-p) #'always))
      (cl-flet ((ask (name inner)
                  (rmc--with-help name choices nil nil
                                  (lambda (_ &optional refused)
                                    (push (cons name refused) said)
                                    (pcase fail ('nil) ('gone (throw 'gone nil)) (_ (signal fail nil))))
                                  (lambda (_) (funcall inner)))))
        (dolist (inner (list #'ignore (lambda () (signal 'quit nil))
                             (lambda () (run-hook-with-args 'text-scale-mode-hook))
                             (lambda () (ask "Third?" #'ignore))))
          (dolist (broken '(nil error quit gone))
            (dolist (back '(nil t))
              (setq said nil fail nil)
              (let ((inhibit-message t) debug-on-error)
                (catch 'gone
                  (condition-case nil
                      (ask "Outer?" (lambda ()
                                      (unless back (setq fail broken))
                                      (ask "Inner?" (lambda () (setq fail nil) (funcall inner) (when back (setq fail broken))))))
                    ((error quit) nil))))
              (let ((outer (seq-filter (lambda (at) (equal (car at) "Outer?")) said)))
                (should-not (cdar outer))
                (should (cdr outer))
                (dolist (at (cdr outer)) (should (eq (cdr at) 'under))))
              (should-not rmc--asking))))))))

(defvar romacs-layer--question)

;; Red when a refusal outlasts a key that was obeyed, or is back at a redraw.
(ert-deftest rmc-refusal-ends-with-the-next-key ()
  (let* ((choices '((?y "yes") (?n "no"))) (keys (list ?x ?\C-v ?y)) said
         (say (lambda (_ &optional refused) (push (and refused t) said) nil)))
    (cl-letf (((symbol-function 'rmc--card-p) #'always) ((symbol-function 'ding) #'ignore)
              ((symbol-function 'rmc--read-key)
               (lambda (_) (run-hooks 'text-scale-mode-hook) (push (pop keys) said) (car said))))
      (rmc--with-help "Sure?" choices nil nil say (lambda (show) (rmc--ask-with-keys choices say show nil))))
    (pcase-let ((`(,_ ,refused ,obeyed) (seq-split (reverse (delete-consecutive-dups said)) 2)))
      (should (equal refused '(t ?\C-v)))
      (should (equal obeyed '(nil ?y))))))

;; Red when a refused question, drawn again, hides the prompt that the next key answers.
;; SMELL(phantom-stub): the window host defines `romacs--echo-sync', a batch one has none
(ert-deftest rmc-refused-question-leaves-another-prompt-up ()
  "One that shows its prompt with `message' and reads, as from a timer."
  (let* ((choices '((?y "yes") (?n "no"))) (romacs-layer--question nil) echo toast seen
         (say (rmc--say-in-toast "Sure?" choices))
         (keys (list (lambda () ?x)
                     (lambda ()
                       (push toast seen)
                       (message "Old style prompt (x) ")
                       (let ((cursor-in-echo-area t)) (push echo seen) (push toast seen))
                       ?y))))
    (cl-letf (((symbol-function 'rmc--card-p) #'always) ((symbol-function 'ding) #'ignore)
              ((symbol-function 'rmc--toast-rooms) (lambda () '((60 2))))
              ((symbol-function 'message) (lambda (format &rest args) (setq echo (and format (apply #'format format args)))))
              ((symbol-function 'current-message) (lambda () echo))
              ((symbol-function 'romacs--echo-sync) (lambda () (setq toast echo)))
              ((symbol-function 'romacs-layer-toast) (lambda (text &rest _) (setq toast text)))
              ((symbol-function 'romacs-layer-question) (lambda (text) (setq romacs-layer--question text)))
              ((symbol-function 'rmc--read-key) (lambda (_) (funcall (pop keys)))))
      (rmc--with-help "Sure?" choices nil nil say (lambda (show) (rmc--ask-with-keys choices say show nil))))
    (pcase-let ((`(,refused ,prompt ,again) (reverse seen)))
      (should (string-search "not a choice" refused))
      (should (equal prompt "Old style prompt (x) "))
      (should (string-prefix-p "Sure?" again))
      (should-not (string-search "not a choice" again)))))

;; Red when a question's recursive edit says how it ends by a question that waits.
(ert-deftest rmc-edit-hint-waits-for-the-first-question ()
  (let ((rmc--edit-said "C-M-c returns") log)
    (cl-letf (((symbol-function 'rmc--card-p) #'always)
              ((symbol-function 'rmc--follow-question) (lambda (&rest _) #'ignore))
              ((symbol-function 'romacs-layer-toast-hide-text) (lambda (_) (push 'away log)))
              ((symbol-function 'message) (lambda (&rest _) (push 'hint log))))
      (rmc--while-asking #'ignore #'ignore
                         (lambda ()
                           (rmc--while-asking #'ignore #'ignore (lambda () (push 'third log)) #'ignore)
                           (push 'second log))
                         #'ignore))
    (should (equal (reverse log) '(away third second hint)))))

(defvar rmc-tests--choices)
(declare-function rmc-tests--ask-wide "ext:rmc-tests" (&rest question))

;; Red when what a setup hook asks first, in a minibuffer or by key, shows this
;; question's words or keys, or this one lacks them after or is left in a buffer.
(ert-deftest rmc-question-waits-for-its-own-setup ()
  (require 'rmc-tests (expand-file-name "rmc-tests" (file-name-directory (ert-test-file-name (ert-running-test)))))
  (dolist (inner (list (lambda () (read-string "Name: "))
                       (lambda () (read-multiple-choice "Inner?" '((?n "no") (?y "yes"))))
                       (lambda ()
                         (with-minibuffer-selected-window
                           (let ((read-char-choice-use-read-key t)) (read-multiple-choice "Inner?" '((?n "no") (?y "yes"))))))))
    (with-temp-buffer
      (insert "A document")
      (save-window-excursion
        (switch-to-buffer (current-buffer))
        (pcase-let* ((minibuffer-setup-hook (cons (lambda () (when (= (minibuffer-depth) 1) (funcall inner))) minibuffer-setup-hook))
                     (`(,answer ,_ ,states ,_) (rmc-tests--ask-wide [f8 ?n return f8 ?z f8 ?a] "Outer?" rmc-tests--choices)))
          (should (equal (car answer) ?a))
          (dolist (state (butlast states 2)) (should-not (string-search "Outer?" (or (nth 3 state) ""))))
          (should (string-match-p "\\`Outer\\? .*a all .*not a choice" (nth 3 (car (last states)))))
          (should-not (overlays-in (point-min) (point-max))))))))

;; Red when a question whose layout fails as it comes back stays dim or away
;; while it takes the keys, or is laid out for another that changed no room, or
;; one that a setup hook asks first has it said in the buffer of that.
(ert-deftest rmc-question-is-back-without-a-layout ()
  (let ((choices '((?y "yes") (?n "no"))) (inhibit-message t))
    (with-temp-buffer
      (insert "Outer? ")
      (setq-local cursor-type 'box)
      (cl-letf* (((symbol-function 'minibuffer-prompt-end) #'point-max)
                 ((symbol-function 'rmc--prompt-room) (lambda (&rest _) '(60 2)))
                 ((symbol-function 'rmc--refit-prompt) #'ignore)
                 (say (rmc--say-in-minibuffer "Outer?" choices))
                 (shown (lambda () (list cursor-type (mapcar (lambda (over) (list (overlay-get over 'before-string) (overlay-get over 'after-string)))
                                                             (overlays-in (point-min) (point-max))))))
                 (live (progn (funcall say 'same 'under) (funcall say 'full)
                              (should-not (overlays-in (point-min) (point-max)))
                              (funcall say 'open) (funcall shown))))
        (dolist (moved '(nil t))
          (funcall say 'same 'under)
          (when moved (funcall say 'full 'under))
          (should-not cursor-type)
          (cl-letf (((symbol-function 'rmc--prompt-room) (lambda (&rest _) (error "No room"))))
            (if moved (should-error (funcall say 'same)) (funcall say 'same)))
          (should (equal-including-properties (funcall shown) live)))))
    (cl-letf* (((symbol-function 'rmc--card-p) #'ignore) (romacs-layer--question nil)
               ((symbol-function 'romacs-layer-question) (lambda (text) (setq romacs-layer--question text)))
               (say (rmc--say-in-toast "Outer?" choices))
               (live (progn (funcall say nil) romacs-layer--question)))
      (should live)
      (dolist (moved '(nil t))
        (funcall say 'same 'under)
        (when moved (funcall say 'full 'under))
        (should-not romacs-layer--question)
        (cl-letf (((symbol-function 'rmc--question) (lambda (&rest _) (error "No room"))))
          (if moved (should-error (funcall say 'same)) (funcall say 'same)))
        (should (equal romacs-layer--question live)))
      ;; The same words asked in its recursive edit are not its own.
      (romacs-layer-question nil)
      (let ((other (rmc--say-in-toast "Outer?" choices)))
        (funcall other nil)
        (let ((theirs romacs-layer--question))
          (funcall say 'full 'under)
          (funcall say 'same)
          (should (eq romacs-layer--question theirs)))))))

;; Red when a question is not asked because the one under it cannot be drawn.
(ert-deftest rmc-question-asks-over-one-that-cannot-be-drawn ()
  (require 'rmc-tests (expand-file-name "rmc-tests" (file-name-directory (ert-test-file-name (ert-running-test)))))
  (let ((map (current-global-map)) (room (symbol-function 'rmc--prompt-room)))
    ;; With its card open, refused with it open, and refused without.
    (dolist (before '([??] [?? ?z] [?z]))
      (let (inner failed)
        (define-key map [f9]
          (lambda () (interactive)
            (cl-letf (((symbol-function 'rmc--prompt-room)
                       (lambda (&rest args) (if failed (apply room args) (setq failed t) (error "No room"))))
                      ((symbol-function 'rmc--read-key) (lambda (_) ?y)))
              (setq inner (let ((read-char-choice-use-read-key t))
                            (read-multiple-choice "Inner?" '((?y "yes") (?n "no"))))))))
        (unwind-protect
            (let ((answer (car (rmc-tests--ask-wide (vconcat before [f9 ?n]) "Outer?" rmc-tests--choices))))
              (should failed)
              (should (equal (list (car inner) (car answer) rmc--asking) '(?y ?n nil))))
          (define-key map [f9] nil))))))

;; Red when a trace is as heavy as the question, or its first line is not.
(ert-deftest rmc-tall-question-stresses-what-it-asks ()
  (cl-flet ((faces (text) (let ((question (copy-sequence text)))
                            (rmc--dress question)
                            (mapcar (lambda (line) (get-text-property 0 'face line)) (split-string question "\n")))))
    (should (equal (faces "Sure?") '(minibuffer-prompt)))
    (should (equal (faces "Delete a\nand b?") '(minibuffer-prompt minibuffer-prompt)))
    (should (equal (faces "Error:\n one\n two\nRetry?")
                   '(minibuffer-prompt (:inherit default :weight normal) (:inherit default :weight normal) minibuffer-prompt)))))

;; Red when a line wider than the box is left out whole, and rows stay empty.
(ert-deftest rmc-tall-question-keeps-the-start-of-a-long-line ()
  "In rows of its own, whatever is left out after it."
  (let ((word (lambda (letter length) (substring (mapconcat (lambda (n) (format "%c%d" letter n)) (number-sequence 1 length) " ") 0 length))))
    (pcase-dolist (`(,count . ,length) '((2 . 900) (3 . 500) (2 . 300)))
      (let* ((lines (cl-loop for i below count collect (funcall word (+ ?a i) length)))
             (said (split-string (rmc--question (concat "Provider error:\n" (string-join lines "\n") "\nRetry?") '((?y "yes") (?n "no")) '(57 9)) "\n")))
        (should (length= said 9))
        (should (equal (car said) "Provider error:"))
        (should (string-prefix-p (cadr said) (car lines)))
        (should (string-search (string-remove-suffix "…" (nth 5 said)) (car lines)))
        ;; One that the room has all of is whole.
        (should (string-suffix-p (if (= length 300) (car (last (split-string (car lines)))) "…") (nth 6 said)))
        ;; The row after a whole one has the start of the next.
        (should (string-match-p (if (= length 300) "\\`b1 b2.*…\\'" (format "\\`… %d more\\'" (1- count))) (nth 7 said)))
        (should (string-prefix-p "Retry? " (nth 8 said)))
        ;; No row has words of two lines.
        (dolist (row said) (should-not (string-match-p "a[0-9]+ .*[bc][0-9]\\|b[0-9]+ .*c[0-9]" row))))))
  ;; In a toast, of two rows, an end that needs less leaves its rest to the other.
  (pcase-dolist (`(,question . ,rows) '(("Provider error:\nOne thing.\nAnother.\nRetry?" "Provider error: … 2 more" "Retry? ")
                                        ("Mail\nOne thing.\nAnother.\nSend it with no subject?" "Mail … 2 more" "Send it with no subject? ")))
    (should (cl-every #'string-prefix-p rows (split-string (rmc--question question '((?y "yes") (?n "no")) '(37 2)) "\n")))))

;; Red when any way to cut a question loses a part of it, or takes a row it has not.
(defconst rmc-card-tests--prompts
  (list "Overwrite the old table of the tides in the harbour of the island?"
        "Provider error:\n  at step1\n\n  at step2\n  at step3\n\nRetry?" "Sure?\n\n\n\n" "Delete it?\n\n\nReally?"
        (concat "Provider error:\n  at step1\n  at step2\n" (mapconcat #'number-to-string (number-sequence 1000 1099)) "\n  at step3\nRetry?")
        (concat "Provider error:\n" (mapconcat #'number-to-string (number-sequence 1000 1099)) "\n  at step2\nRetry?")
        "Delete /srv/builds/production/important/private/alpha/TARGET\nOther 1\nOther 2\nOther 3\nOther 4\nOther 5\nOther 6\nConfirm?"
        "Remove these files?\nfile1\nfile2\nContinue?"
        (concat (propertize "Seminar on series and limits of functions.org" 'rmc-name t) " changed on disk; edit it?")
        (concat (propertize "Seminar on series.org" 'rmc-name t) " is locked by " (propertize "reader@harbour (pid 4242)" 'rmc-name t) "; edit it?")
        ;; What a line says does not tell which one it is.
        "Server wants to:\nEdit src/a.py\nDelete old files\nEdit src/b.py\nDelete old files permanently?"
        "Wait… for it\n… 3 more\nstep 1\n3 more\nstep 2\nProceed…?")
  "Prompts of each kind that a room can be too small for.")

(defun rmc-card-tests--solid (rows)
  "ROWS as one text without blanks."
  (replace-regexp-in-string "[ \n]+" "" (string-join rows)))

(defun rmc-card-tests--names (prompt)
  "The names in PROMPT, or nil."
  (cl-loop with at = 0 while (setq at (text-property-not-all at (length prompt) 'rmc-name nil prompt))
           for end = (or (next-single-property-change at 'rmc-name prompt) (length prompt)) collect (substring prompt at (setq at end))))

(defun rmc-card-tests--count (pieces text)
  "Each of PIECES with how often TEXT has it, not as a part of a longer one."
  (cl-loop for piece in (sort (delete-dups (remove "" pieces)) (lambda (one other) (length> one (length other))))
           for between = (split-string text (regexp-quote piece))
           collect (cons piece (1- (length between))) do (setq text (string-join between "\n"))))

(defun rmc-card-tests--rows (said)
  "The rows of SAID, but not one that counts lines and is none of them, `mine'."
  (seq-remove (lambda (row) (and (string-match-p "\\`… [0-9]+ more *\\'" row) (not (get-text-property 0 'mine row)))) (split-string said "\n")))

(defun rmc-card-tests--cuts (rows)
  "How many \"…\" ROWS have that are not `mine', their prompt's."
  (cl-loop for row in rows sum (cl-loop for at below (length row) count (and (eq (aref row at) ?…) (not (get-text-property at 'mine row))))))

(defun rmc-card-tests--told (say prompt choices columns most)
  "The rows, page after page, of a card of COLUMNS and MOST rows by a question.
SAY takes how it is said, of PROMPT and CHOICES."
  (let* ((plans nil) (first nil)
         (plan (lambda (how &optional spare)
                 (cdr (or (unless spare (assq how plans))
                          (car (push `(,how ,(rmc--help-rows (list (rmc--left-out (funcall say how) prompt) choices) columns (max 1 (- columns (or spare 0)))) 0 0 t ,most . 0) plans)))))))
    (cl-loop for turn from 0 for (pages page) = (rmc--card-shown turn plan) for shown = (cons page (nth page pages))
             until (equal shown first) append (cdr shown) do (unless first (setq first shown)))))

(ert-deftest rmc-question-in-any-room-loses-nothing ()
  (let ((named '((?y "edit" "Keep your text") (?n "cancel" "Change nothing") (?r "revert" "Load the file"))) (nameless '((?y) (?n) (help ?\C-h . cut))))
    (cl-loop
     for prompt in (mapcar (lambda (prompt) (propertize prompt 'mine t)) rmc-card-tests--prompts) do
     (dolist (columns '(20 28 42 80))
       (cl-loop
        for high in '(1 2 3 4 5 7 9) for room = (list columns high nil nil) do
        (dolist (choices (list named nameless))
          (let* ((asked (if (eq choices named) prompt (concat prompt " (y/n)? ")))
                 (cut (and (eq choices nameless) (or (rmc--cut-in room asked choices) (rmc--number asked)))) (saids nil)
                 (say (lambda (how)
                        (or cut (cdr (assq how saids)) (cdar (push (cons how (rmc--question-in room prompt choices how)) saids)))))
                 (said (funcall say 'full)) (rows (rmc-card-tests--rows said)) (shown (rmc-card-tests--solid rows)))
            (ert-info ((format "%S in %S of %S: %s" (substring prompt 0 (min 60 (length prompt))) high columns said))
              (should (rmc--fits-p said columns high))
              (should-not (string-search " 0 more" said))
              (if (eq choices nameless) (should (seq-every-p (lambda (key) (string-search key said)) '("y" "n")))
                ;; After its cursor every key that answers, or where none has room the help's.
                (let ((keys (split-string (rmc-tests--plain (substring said (rmc--cursor said))) "[ ·\n]+" t)))
                  (should (member (seq-intersection '("y" "n" "r" "?") keys) '(("y" "n" "r" "?") ("y" "n" "r") ("?"))))))
              (dolist (most '(2 3))
                (let* ((told (rmc-card-tests--told say asked (and (eq choices named) named) columns most)) (card (rmc-card-tests--solid told))
                       (pieces (mapcar (lambda (piece) (rmc-card-tests--solid (list piece))) (or (rmc-card-tests--names prompt) (split-string asked "\n")))))
                  ;; Each as often as it stands there, and once more only if the question has a part of it.
                  (cl-loop for (piece . times) in (rmc-card-tests--count pieces (concat shown "\n" card))
                           for (_ . stands) in (rmc-card-tests--count pieces (string-join pieces "\n"))
                           do (ert-info (piece) (should (<= stands times (+ stands (rmc-card-tests--cuts rows))))))
                  (when (eq choices named)
                    (dolist (choice named) (should (string-search (rmc-card-tests--solid (list (caddr choice))) card))))))))))))))

;; Red when what a question lacks is told by what lines say: a line like another, but for blanks
;; or more words, is taken for it, or a name that shows is said again.
(ert-deftest rmc-question-knows-which-line-it-lacks ()
  (let ((name (lambda (text) (propertize text 'rmc-name t))))
    (pcase-dolist (`(,prompt ,columns ,rows . ,left)
                   `(("Upload failed.\nThe harbour is closed\nRe try?\nand the tide is out\nRetry?" 20 4 . "The harbour is closed\nRe try?\nand the tide is out")
                     ("Sure?\nstep 1\nConfirm?\nstep 2\nConfirm?" 20 4 . "step 1\nConfirm?\nstep 2")
                     ("Confirm?\nstep 1\nstep 2\nstep 3\nConfirm? (step 1)" 20 3 . "step 1\nstep 2\nstep 3")
                     (,(concat "Copy " (funcall name "Seminar on series and limits of functions.org") " over " (funcall name "notes.org")) 28 2
                      . "Seminar on series and limits of functions.org")))
      (let ((said (rmc--question-in (list columns rows nil nil) prompt '((?y "edit") (?n "cancel") (?r "revert")) 'full)))
        (ert-info (said) (should (equal (rmc--left-out said prompt) left)))))))

;; Red when the row above the keys has not all its room, or the line that asks not its start: "…ermanently?"
;; does not say that it deletes.
(ert-deftest rmc-question-in-two-rows-says-what-it-asks ()
  (let ((files "Server wants to:\nEdit src/a.py\nDelete old files\nEdit src/b.py\nDelete old files permanently?") (keys "  y · n · C-h  "))
    (pcase-dolist (`(,prompt ,columns ,first ,last)
                   `((,files 20 "Server wants… 3 more" "Del…?") (,files 24 "Server wants to… 3 more" "Delete …?")
                     (,files 26 "Server wants to: … 3 more" "Delete ol…?") (,files 28 "Server wants to: … 3 more" "Delete…ently?")
                     (,files 40 "Server wants to: … 3 more" "Delete old f…permanently?")
                     ("Replace the old table of the tides?\nIt cannot be undone, continue?" 30 "Replace the old table of the …" "It cann…ntinue?")
                     ;; What needs no cut has none.
                     ("Tides\na\nb\nc\nRetry?" 22 "Tides … 3 more" "Retry?")))
      (should (equal (substring-no-properties (rmc--question-in (list columns 2 nil nil) prompt '((?y "Yes") (?n "No") (help ?\C-h . cut)) 'full))
                     (concat first "\n" last keys))))))

(defmacro rmc-card-tests--painted (&rest body)
  "Run BODY where plain rows are painted 25 pixels high and Chinese ones 29."
  (declare (indent 0) (debug t))
  `(cl-letf (((symbol-function 'frame-char-height) (lambda (&rest _) 25))
             ((symbol-function 'buffer-text-pixel-size) (lambda (&rest _) (cons 10 (rmc-card-tests--height (buffer-string))))))
     ,@body))

(defun rmc-card-tests--height (text)
  "The pixels of TEXT in `rmc-card-tests--painted'."
  (apply #'+ (mapcar (lambda (row) (if (string-match-p "\\cC" row) 29 25)) (split-string text "\n"))))

;; Red when rows are counted, not measured: the last, with the keys, is cut off.
(ert-deftest rmc-question-fits-as-it-is-painted ()
  (let ((max-mini-window-height 9))
    (cl-letf (((symbol-function 'romacs-popup-room) (lambda (_) '(60 . 20))))
      (rmc-card-tests--painted
        (let ((said (rmc--question (concat (string-join (make-list 14 "文件已经改动过了") "\n") "\nRetry?") '((?y "yes") (?n "no")) (rmc--prompt-room))))
          (should (<= 200 (rmc-card-tests--height said) 225))
          (should (string-match-p "\nRetry\\? .*yes.*no" said))
          ;; The one row there is stays, however tall.
          (setq max-mini-window-height 1)
          (should (string-prefix-p "文件? " (rmc--question "文件?" '((?y "yes") (?n "no")) (rmc--prompt-room)))))))))

;; Red when a card has as many tall rows as plain ones would be: choices are cut off.
(ert-deftest rmc-card-pages-fit-as-they-are-painted ()
  (let ((choices (mapcar (lambda (key) (list key (string key) "文件已经改动过了")) (string-to-list "abcdefghij"))) (most 0))
    (dolist (bottom '(150 200 260 330 450))
      (cl-letf (((symbol-function 'romacs-popup-room) (lambda (_) '(60 . 20)))
                ((symbol-function 'romacs-chrome-bottom) (lambda (&rest _) bottom))
                ((symbol-function 'romacs-chrome-top) (lambda (&rest _) 0))
                ((symbol-function 'rmc--boxes) (lambda (_) '((20 0 60 45)))))
        (rmc-card-tests--painted
          (pcase-let* ((`(,rows ,_ ,_ ,_ ,room . ,edge) (rmc--card-plan `(nil ,choices)))
                       (pages (rmc--card-turns rows room))
                       (shown (cl-loop for page below (length pages) collect (string-join (rmc--card-page pages page room ??) "\n"))))
            (dolist (page shown)
              (setq most (max most (rmc-card-tests--height page)))
              (should (<= (+ edge rmc--card-gap rmc--card-air (* 2 (romacs-popup-padding 'card)) (rmc-card-tests--height page) romacs-layer-margin) bottom))
              (should (eq (and (cdr pages) t) (and (string-match-p "/[0-9]+ · \\? " page) t))))
            (dolist (choice choices)
              (should (string-match-p (format "^%c " (car choice)) (string-join shown "\n"))))))))
    (should (= most 290))))

;; Red when a question in a box as wide as its pane is laid out for the middle of the frame.
(ert-deftest rmc-question-has-the-width-of-its-pane ()
  (require 'romacs-complete-panel)
  (let ((romacs-complete-position 'window) (column (frame-char-width)))
    (cl-letf (((symbol-function 'romacs--minibuffer-host) (lambda (_) (selected-frame)))
              ((symbol-function 'romacs-complete--prompt-room) (lambda (_) (* 140 column)))
              ((symbol-function 'romacs-complete--window-placement) (lambda (&rest _) (list 0 0 (* 32 column) 1))))
      (should (= (car (rmc--prompt-room)) 31)))))

;; Red when a toast is no higher than plain rows: the last of tall ones is cut off.
(ert-deftest rmc-toast-is-as-high-as-its-rows-are-painted ()
  (let ((romacs-layer-toast-lines 2))
    (cl-letf (((symbol-function 'display-graphic-p) #'always) ((symbol-function 'frame-creation-function) #'romacs--create-frame)
              ((symbol-function 'window-text-pixel-size) (lambda (&rest _) (cons 10 (* 3 (frame-char-height))))))
      (unwind-protect
          (progn (romacs-layer-toast "文件\nRetry?")
                 (should (= (frame-text-height (romacs-layer--frame-of (caar romacs-layer--toasts) (romacs-chrome-root-frame)))
                            (* 3 (frame-char-height)))))
        (romacs-layer--toast-time-up (caar romacs-layer--toasts))))))

;; Red when each page of a long help reads all that is left of it.
(ert-deftest rmc-card-pages-read-each-row-a-few-times ()
  (let* ((rows (mapcar (lambda (n) (format "%d" n)) (number-sequence 1 400))) (read 0)
         (count (lambda (rows) (cl-incf read (length rows)))) pages)
    (unwind-protect (progn (advice-add 'rmc--lines :before count) (setq pages (rmc--card-pages rows 10)))
      (advice-remove 'rmc--lines count))
    (should (equal (apply #'append pages) rows))
    (should (= (length pages) 40))
    (should (< read (* 4 (length rows))))))

(defmacro rmc-card-tests--short-pane (&rest body)
  "Run BODY with a pane 84 pixels high inside a taller frame."
  (declare (indent 0))
  `(rmc-card-tests--painted
    (require 'romacs-layer)
    (let* ((romacs-layer--toasts nil) (romacs-layer-toast-max 1) (romacs-layer-toast-position 'window)
           (romacs-layer-toast-min-columns 20) (pane 84)
           (plain (+ 12 (* 2 romacs-layer--toast-padding) (* romacs-layer-toast-lines (frame-char-height)))))
      (cl-letf (((symbol-function 'frame-creation-function) #'romacs--create-frame)
                ((symbol-function 'romacs-layer--toast-window) #'selected-window)
                ((symbol-function 'romacs-chrome-window-edges) (lambda (_) (list 0 0 (- (frame-native-width) 8) pane)))
                ((symbol-function 'romacs-chrome-bottom) (lambda (&rest _) (* 4 plain)))
                ((symbol-function 'window-text-pixel-size)
                 (lambda (window &rest _)
                   (with-current-buffer (window-buffer window)
                     (cons 10 (rmc-card-tests--height (buffer-string)))))))
        (unwind-protect (progn ,@body)
          (romacs-layer-question nil)
          (romacs-layer-toast-clear))))))

;; A tall error can borrow the top margin, but never cross the pane's bottom.
(ert-deftest rmc-toast-stays-in-its-pane-unless-it-cannot-fit ()
  (rmc-card-tests--short-pane
    (dolist (case '(("First\nsecond" error) ("第一行\n第二行" error) ("第一行\n第二行" nil)))
      (romacs-layer-toast (car case) (cadr case))
      (let* ((frame (romacs-layer--frame-of (caar romacs-layer--toasts) (romacs-chrome-root-frame)))
             (box (romacs-layer--box frame)))
        (should (frame-visible-p frame))
        (should (= (nth 3 (romacs-layer--toast-area)) pane))
        (should (<= (nth 3 box) pane))
        (should (= (nth 2 box) (- (frame-native-width) 8 12)))
        (romacs-layer-question "Continue?")
        (romacs-layer-toast "Continue?")
        (should (frame-visible-p frame))
        (should (> (nth 3 (romacs-layer--box frame)) pane))
        (romacs-layer-question nil)
        (setq pane 60)
        (romacs-layer--toast-stack)
        (should (frame-visible-p frame))
        (should (> (nth 3 (romacs-layer--box frame)) pane))
        (setq pane 84)))))

(ert-deftest rmc-toast-an-older-error-waits-for-the-newest ()
  (rmc-card-tests--short-pane
    (let ((romacs-layer-toast-max 2))
      (romacs-layer-toast "第一行\n第二行" 'error)
      (let ((older (romacs-layer--frame-of (caar romacs-layer--toasts) (romacs-chrome-root-frame))))
        (romacs-layer-toast "Saved")
        (let ((newer (romacs-layer--frame-of (caar romacs-layer--toasts) (romacs-chrome-root-frame))))
          (should (frame-visible-p newer))
          (should (= (nth 2 (romacs-layer--box newer)) (- (frame-native-width) 8 12)))
          (should-not (frame-visible-p older))
          (romacs-layer--toast-time-up (caar romacs-layer--toasts))
          (should (frame-visible-p older)))))))

;; Red when a message with no room in the pane takes the question over it along to the frame.
(ert-deftest rmc-question-stays-in-its-pane-as-a-message-leaves-it ()
  (rmc-card-tests--short-pane
    (let ((romacs-layer-toast-min-columns 5) (edge (frame-native-width)) (card (get-buffer-create " *help*")))
      (cl-letf* ((end (- edge 10)) ((symbol-function 'romacs-chrome-window-edges) (lambda (_) (list 0 0 end pane)))
                 ((symbol-function 'window-measure-room) (lambda (&rest _) '(0 0 0)))
                 (width (symbol-function 'frame-native-width))
                 ((symbol-function 'frame-native-width) (lambda (&optional frame) (if (and frame (frame-parent frame)) (funcall width frame) edge)))
                 (height (symbol-function 'frame-native-height))
                 ((symbol-function 'frame-native-height) (lambda (&optional frame) (if (and frame (frame-parent frame)) (funcall height frame) (* 4 plain))))
                 (box (lambda (toast) (romacs-layer--box (romacs-layer--frame-of (car toast) (romacs-chrome-root-frame))))))
        (unwind-protect
            (dolist (text '("Saved" "第一行\n第二行\n第三行"))
              (romacs-layer-question "Go on?")
              (romacs-layer-toast "Go on?")
              (pcase-let* ((asked (car romacs-layer--toasts)) (at (funcall box asked)) (`(,_ ,_ ,right ,bottom) at))
                (with-current-buffer card (setq romacs-layer-choice t))
                (romacs-layer-show card :position `(pixel 0 ,(+ bottom 2)) :columns 50 :lines 1 :parameters '((romacs-popup-kind . card)))
                (romacs-layer-toast text)
                (let ((said (funcall box (car romacs-layer--toasts))) (help (romacs-layer--box (romacs-layer--frame-of card (romacs-chrome-root-frame)))))
                  (should (= right (- end 12)))
                  (should (equal (funcall box asked) at))
                  (should (= (nth 2 said) (- edge 12)))
                  (dolist (other (list at help))
                    (should (or (>= (nth 0 said) (nth 2 other)) (>= (nth 1 said) (nth 3 other)) (<= (nth 3 said) (nth 1 other)))))
                  ;; The frame alone grows.
                  (setq edge (+ edge 10))
                  (romacs-layer--toast-follow (romacs-chrome-root-frame))
                  (should (= (nth 2 (funcall box (car romacs-layer--toasts))) (- edge 12)))
                  (should (equal (funcall box asked) at))
                  (setq edge (- edge 10)))
                (romacs-layer--toast-time-up (caar romacs-layer--toasts))
                (should (equal (funcall box asked) at))
                (romacs-layer-hide card)
                (romacs-layer-question nil)))
          (kill-buffer card))))))

;; Below the list, leave the bottom margin.  Over it, clear the prompt's counter.
(ert-deftest rmc-question-keeps-the-margin-below-a-long-list ()
  (rmc-card-tests--short-pane
    (let* ((list (get-buffer-create " *list*")) (floor (* 4 plain)) host prompt
           (pixels (symbol-function 'window-pixel-height)) (height (symbol-function 'frame-native-height)))
      (cl-letf (((symbol-function 'romacs--minibuffer-host) (lambda (&rest _) host))
                ((symbol-function 'window-pixel-height)
                 (lambda (window) (if (eq window (minibuffer-window)) prompt (funcall pixels window))))
                ((symbol-function 'frame-native-height)
                 (lambda (&optional frame) (if (and frame (frame-parent frame)) (funcall height frame) floor))))
        (unwind-protect
            (pcase-dolist (`(,end ,lines) `((60 nil) (,(- floor 30) 1) (,(- floor 30) 2)))
              (setq host nil prompt (* (or lines 1) (frame-char-height)))
              (setq host (romacs-layer-show list :position '(pixel 0 30) :columns (frame-width) :lines (/ (- end 30) (float (frame-char-height)))))
              (romacs-layer-question "Go on?")
              (romacs-layer-toast "Go on?")
              (pcase-let ((`(,_ ,top ,_ ,bottom) (romacs-layer--box (romacs-layer--frame-of (caar romacs-layer--toasts) (romacs-chrome-root-frame)))))
                (should (<= bottom (- floor romacs-layer-margin)))
                (if lines
                    (should (= top (+ (nth 1 (romacs-layer--box host)) prompt romacs-layer-margin)))
                  (should (> top (nth 3 (romacs-layer--box host))))))
              (romacs-layer-question nil))
          (kill-buffer list))))))

;; Red when a question in a low frame goes where its help has no room.
(ert-deftest rmc-question-in-a-low-frame-leaves-room-for-its-help ()
  (rmc-card-tests--short-pane
    (let ((list (get-buffer-create " *list*")) (height (symbol-function 'frame-native-height)) (floor 0) host without)
      (cl-letf (((symbol-function 'romacs--minibuffer-host) (lambda (&rest _) host))
                ((symbol-function 'romacs-chrome-top) (lambda (&rest _) 30))
                ((symbol-function 'romacs-chrome-window-edges) (lambda (_) (list 0 30 (- (frame-native-width) 8) floor)))
                ((symbol-function 'romacs-chrome-bottom) (lambda (&rest _) floor))
                ((symbol-function 'frame-native-height)
                 (lambda (&optional frame) (if (and frame (frame-parent frame)) (funcall height frame) floor))))
        (unwind-protect
            (dolist (low (number-sequence 120 200 5))
              (setq host nil floor low)
              (setq host (romacs-layer-show list :position '(pixel 0 34) :columns (frame-width) :lines (/ (- floor 54) (float (frame-char-height)))))
              (romacs-layer-question "Go on?")
              (romacs-layer-toast "Go on?")
              (unless (nthcdr 3 (rmc--card-plan '(nil nil . "1\n2\n3\n4\n5\n6"))) (push floor without))
              (romacs-layer-question nil))
          (kill-buffer list)))
      (should-not without))))

;; Red when a question's words have the accent of its keys, a changed prompt face is lost, or
;; another prompt or message changes too.
(ert-deftest rmc-question-leaves-the-accent-to-its-keys ()
  (let ((shown (lambda () (cadr (assq 'minibuffer-prompt face-remapping-alist)))) seen)
    (rmc-card-tests--short-pane
      (dolist (own '(nil t))
        (let ((modified (get 'minibuffer-prompt 'face-modified)))
          (unwind-protect
              (progn
                (put 'minibuffer-prompt 'face-modified own)
                (romacs-layer-question "Go on?")
                (romacs-layer-toast "Go on?")
                (should (eq (with-current-buffer (caar romacs-layer--toasts) (funcall shown)) (if own nil 'bold))))
            (put 'minibuffer-prompt 'face-modified modified)))
        (romacs-layer-question nil)
        (romacs-layer-toast "Saved")
        (should-not (with-current-buffer (caar romacs-layer--toasts) (funcall shown))))
      ;; Those the user has for every buffer.
      (let ((mine (default-value 'face-remapping-alist)))
        (unwind-protect
            (dolist (all '(((minibuffer-prompt warning) (shadow italic)) ((shadow italic))))
              (setq-default face-remapping-alist all)
              (dolist (question '("Go on?" nil))
                (romacs-layer-question question)
                (romacs-layer-toast (or question "Saved"))
                (with-current-buffer (caar romacs-layer--toasts)
                  (should (equal face-remapping-alist (if (and question (not (cdr all))) (cons '(minibuffer-prompt bold) all) all)))))
              (romacs-layer-question nil))
          (setq-default face-remapping-alist mine))))
    (let ((look (lambda () (interactive) (push (funcall shown) seen))) (noninteractive nil) (y-or-n-p-use-read-key nil))
      (dolist (rmc-tests--asker '(y-or-n-p read-string))
        (let ((map (current-global-map)))
          (unwind-protect
              (progn (define-key map [f9] look) (rmc-tests--ask (vconcat [f9] (if (eq rmc-tests--asker 'y-or-n-p) "n" "\r")) "Go on? "))
            (define-key map [f9] nil)))))
    (should (equal (nreverse seen) '(bold nil)))))

;; Red when a question is cut though the frame has room, or takes what the user gave the minibuffer.
(ert-deftest rmc-question-has-half-of-the-frame ()
  "Of 25 rows it has 12, and a prompt its quarter, 6."
  (let* ((noninteractive nil) (rmc-tests--rows 60) (steps (mapconcat (lambda (n) (format "Edit %d.py\n" n)) (number-sequence 1 10)))
         (rows (lambda (question)
                 (length (split-string (nth 3 (car (nth 2 (rmc-tests--ask-wide [f8 ?n] question '((?y "yes") (?n "no")))))) "\n")))))
    (pcase-dolist (`(,most . ,shown) '((0.25 . 12) (3 . 3) (0.12 . 3) (0.4 . 10) (20 . 12)))
      (let ((max-mini-window-height most))
        (ert-info ((format "%s of the frame" most))
          (should (= (funcall rows (concat "Server wants to:\n" steps "Proceed?")) shown))
          (should (equal max-mini-window-height most)))))
    ;; A name gives way before the help does, but not where the user gave the minibuffer as much.
    (let ((named (concat (propertize (string-join (make-list 80 "seminar") " ") 'rmc-name t) " changed; edit it?")))
      (should (<= (funcall rows named) 6))
      (let ((max-mini-window-height 0.5)) (should (> (funcall rows named) 6)))
      ;; Whose it is, as of a lock, is worth more than the help's rows.
      (should (> (funcall rows (propertize named 'rmc-name "Locked by")) 6)))
    (let ((rmc-tests--asker #'read-string) (map (current-global-map)) most)
      (define-key map [f9] (lambda () (interactive) (setq most max-mini-window-height)))
      (unwind-protect (rmc-tests--ask [f9 ?\r] "Name?") (define-key map [f9] nil))
      (should (equal most 0.25)))))

;; Red when a grown question leaves its help no rows.
(ert-deftest rmc-question-leaves-its-card-two-rows ()
  (let ((root (romacs-chrome-root-frame)) room)
    ;; SMELL(test-stub): a batch frame has no rows of a size to leave.
    (cl-letf (((symbol-function 'romacs-complete--room) (lambda (&rest _) room))
              ((symbol-function 'frame-char-height) (lambda (&rest _) 10)) ((symbol-function 'frame-native-height) (lambda (&rest _) 240)))
      (let ((around (+ rmc--card-gap rmc--card-air (* 2 (romacs-popup-padding 'card)) romacs-layer-margin)))
        (pcase-dolist (`(,rows . ,height) '((30 . 120) (10 . 80) (3 . 20)))
          (setq room (+ around (* 10 rows)))
          (should (= (rmc--question-height root 'host) height)))))))

;; Red when the count of what is approved unseen is as faint as a hint.
(ert-deftest rmc-count-of-lines-left-out-is-in-secondary-text ()
  (let* ((cut (rmc--cut "Server wants to:\none\ntwo\nthree\nProceed?" 24 2 (lambda (text) (length< (split-string text "\n") 3))))
         (at (string-search "3 more" cut)))
    (should at)
    (should (memq 'romacs-ui-muted (ensure-list (plist-get (get-text-property at 'face cut) :inherit))))))

;; Red when a menu's keys look live while a question over it has them, or stay dim after it.
(ert-deftest rmc-question-dims-the-menu-under-it ()
  (let* ((noninteractive nil) (menu (generate-new-buffer " *menu*")) (map (current-global-map))
         (dim (lambda () (with-current-buffer menu (eq (get-char-property (point-min) 'face) 'romacs-ui-muted)))) during)
    (with-current-buffer menu (insert (propertize "n Next section" 'face 'romacs-popup-key)))
    (define-key map [f9] (lambda () (interactive) (push (funcall dim) during)))
    (define-key map [f10] (lambda () (interactive) (with-current-buffer menu (erase-buffer) (insert "n Next section")) (push (funcall dim) during)))
    (define-key map [f11] (lambda () (interactive) (throw 'gone 'thrown)))
    (define-key map [f12] (lambda () (interactive) (read-multiple-choice "Inner?" '((?i "in")))))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-layers) (lambda (&rest _) `((:kind panel :buffer ,menu)))))
          (let ((rmc-tests--asker (lambda (&rest question)
                                    (catch 'gone (condition-case nil (apply #'read-multiple-choice question) (error 'failed))))))
            (pcase-dolist (`(,keys ,answer ,dims) '(([f9 ?n] (?n "no") (t)) ([f9 ?\C-g] quit (t)) ([f9 f11] thrown (t))
                                                    ([f10 ?n] (?n "no") (t)) ([f12 ?i f9 ?n] (?n "no") (t))))
              (setq during nil)
              (should (equal (car (rmc-tests--ask-wide keys "Delete?" '((?y "yes") (?n "no")))) answer))
              (should (equal during dims))
              (should-not (funcall dim)))))
      (dolist (key '([f9] [f10] [f11] [f12])) (define-key map key nil))
      (kill-buffer menu))))

;; Red when one of two questions undims a menu that the other is still over, or a part of it stays live.
(ert-deftest romacs-popup-dims-a-menu-until-its-last-question-ends ()
  (with-temp-buffer
    (insert "n Next section\np Previous")
    (narrow-to-region 1 5)
    (cl-letf* ((menu (current-buffer)) ((symbol-function 'romacs-layers) (lambda (&rest _) `((:kind panel :buffer ,menu))))
               (dim (lambda () (save-restriction (widen) (mapcar (lambda (at) (eq (get-char-property at 'face) 'romacs-ui-muted)) (list 1 (1- (point-max))))))))
      (dolist (order (list #'identity #'reverse))
        (pcase-let ((`(,one ,other) (funcall order (list (romacs-popup-dim-menus) (romacs-popup-dim-menus)))))
          (funcall one)
          (should (equal (funcall dim) '(t t)))
          (funcall other)
          (should (equal (funcall dim) '(nil nil))))))))

;; Red when a menu whose buffer is gone fails the question over it, or leaves its hooks behind.
(ert-deftest rmc-question-asks-over-a-menu-that-is-gone ()
  (let* ((noninteractive nil) (gone (generate-new-buffer " *menu*"))
         (hooks (lambda () (list rmc--asking window-size-change-functions minibuffer-setup-hook))) (before (funcall hooks)))
    (kill-buffer gone)
    (cl-letf (((symbol-function 'romacs-layers) (lambda (&rest _) `((:kind panel :buffer ,gone) (:kind panel :buffer nil)))))
      (unwind-protect
          (progn
            (should (equal (car (rmc-tests--ask-wide [?n] "Delete?" '((?y "yes") (?n "no")))) '(?n "no")))
            (should (equal (funcall hooks) before)))
        (pcase-setq `(,rmc--asking ,window-size-change-functions ,minibuffer-setup-hook) before)))))

(provide 'rmc-card-tests)
;;; rmc-card-tests.el ends here
