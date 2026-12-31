;;; rmc-help-form-tests.el --- The help of a caller's `help-form'  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'rmc-test-ask)

(defconst rmc-help-form-tests--askers
  '((y-or-n-p nil "Take it?") (read-char-choice ?n "Take it?" (?y ?n)))
  "What asks with a `help-form', what it returns for `n', and its arguments.")

;; Red when a caller's `help-form' splits a window for its help.
(ert-deftest rmc-help-form-is-a-card-by-its-prompt ()
  "It moves no window, turns its pages, waits while another question asks and
goes with an answer or a quit."
  (let ((map (current-global-map)) (help-char ?\C-h) (rmc-tests--rows 2) (noninteractive nil))
    (define-key map [f9] (lambda () (interactive) (let ((help-form "Within")) (y-or-n-p "Inner?"))))
    (unwind-protect
        (pcase-dolist (`(,rmc-tests--asker ,no . ,question) rmc-help-form-tests--askers)
          (dolist (end `((?n . ,no) (?\C-g . quit)))
            (pcase-let* ((help-form '(concat "one\n" "two\nthree"))
                         (`(,answer ,before ,during ,after)
                          (apply #'rmc-tests--ask (vector 'f8 ?\C-h 'f8 ?\C-h 'f8 'f9 'f8 ?\C-h 'f8 ?y 'f8 (car end)) question))
                         (cards (mapcar #'caddr during)))
              (should (equal answer (cdr end)))
              (should (equal after before))
              (should (equal (seq-uniq (mapcar #'car during)) (list (car before))))
              (should (string-match-p "\\`one\n1/3 · C-h next" (car (nth 1 cards))))
              (should (string-match-p "\\`two\n2/3" (car (nth 2 cards))))
              (should (equal cards `(nil ,(nth 1 cards) ,(nth 2 cards) nil ("Within") ,(nth 2 cards))))
              (should-not (or rmc--asking (get-buffer " *Char Help*"))))))
      (define-key map [f9] nil))))

;; Red when a key read at once finds no help, or that splits a window.
(ert-deftest rmc-help-form-is-a-card-by-a-key-read-at-once ()
  "Also within a question whose own card shows, which is back after."
  (let ((map (current-global-map)) (show (symbol-function 'romacs-popup-show)) (help-char ?\C-h) (rmc-tests--rows 60)
        (noninteractive nil) asker shown inner)
    (define-key map [f9] (lambda () (interactive)
                           (let ((help-form "Within\nand more") (y-or-n-p-use-read-key t) (read-char-choice-use-read-key t))
                             (setq inner (condition-case nil (apply asker) (quit 'quit))))))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-popup-show)
                   (lambda (&rest args) (prog1 (apply show args) (push (rmc-tests--state) shown)))))
          (pcase-dolist (`(,ask ,no . ,question) rmc-help-form-tests--askers)
            (dolist (end `((?n . ,no) (?\C-g . quit)))
              (setq asker (cons ask question) shown nil inner nil)
              (pcase-let ((`(,answer ,before (,outer ,back) ,after)
                           (rmc-tests--ask (vector ?? 'f8 'f9 ?\C-h (car end) 'f8 ?n) "Which?" '((?a "all" "Every one") (?n "none")))))
                (should (equal inner (cdr end)))
                (should (eq (car answer) ?n))
                (should (equal after before))
                (should (equal back outer))
                (should (member '("Within\nand more") (mapcar #'caddr shown)))
                (should (equal (seq-uniq (mapcar #'car shown)) (list (car before))))
                (should-not (or rmc--asking (get-buffer " *Char Help*") romacs-layer--question))))))
      (define-key map [f9] nil))))

;; Red when a refused question's redraw takes the screen from the help of one asked over it.
(ert-deftest rmc-help-form-keeps-the-screen-from-a-refused-question ()
  "In a recursive edit, as the font changes size."
  (let ((read-char-choice-use-read-key t) (map (current-global-map)) (read (symbol-function 'read-key)) (help-char ?\C-h)
        (rmc-tests--rows 60) (noninteractive nil) (choices '((?a "all" "Every one") (?n "none"))) asker inner shown)
    (define-key map [f9] (lambda () (interactive)
                           (let ((help-form "Within") (y-or-n-p-use-read-key t)) (setq inner (apply asker)))))
    ;; In the minibuffer.
    (define-key map [f10] (lambda () (interactive)
                            (let ((help-form "Within")) (setq inner (y-or-n-p "Take it?")))))
    (define-key map [f11] (lambda () (interactive) (run-hooks 'text-scale-mode-hook)
                            (push (rmc-tests--cards) shown)))
    (unwind-protect
        ;; A bell would end the keys typed.
        (cl-letf (((symbol-function 'ding) #'ignore)
                  ((symbol-function 'read-key)
                   (lambda (&rest args)
                     (when (string-prefix-p "Take" (or romacs-layer--question ""))
                       (run-hooks 'text-scale-mode-hook)
                       (push (cons (substring romacs-layer--question 0 4) (rmc-tests--cards)) shown))
                     (apply read args))))
          (pcase-dolist (`(,ask ,no . ,question) rmc-help-form-tests--askers)
            (setq asker (cons ask question) shown nil inner 'none)
            (pcase-let ((`(,answer ,before ,_ ,after) (rmc-tests--ask [?? ?z ?\C-r f9 ?\C-h ?n ?\C-\M-c ?n] "Which?" choices)))
              (should (equal inner no))
              (should (eq (car answer) ?n))
              (should (equal shown '(("Take" "Within") ("Take"))))
              (should (equal after before))
              (should-not (or rmc--asking (get-buffer " *Char Help*") romacs-layer--question))))
          (setq shown nil inner 'none)
          (should (eq (caar (rmc-tests--ask [?? ?z ?\C-r f10 ?\C-h f11 ?y ?\C-\M-c ?n] "Which?" choices)) ?n))
          (should (equal (cons inner shown) '(t ("Within")))))
      (dolist (key '([f9] [f10] [f11])) (define-key map key nil)))))

;; Red when a question cut where it is asked is nowhere to be read whole.
(ert-deftest rmc-help-form-card-says-a-question-that-is-cut ()
  (let ((help-form "Within") (help-char ?\C-h) (read-char-choice-use-read-key t) (rmc-tests--rows 60) (noninteractive nil)
        (rmc-tests--asker #'read-char-choice) (show (symbol-function 'romacs-popup-show)) shown)
    (cl-letf (((symbol-function 'romacs-popup-show)
               (lambda (&rest args) (prog1 (apply show args) (push (car (rmc-tests--cards)) shown)))))
      (pcase-dolist (`(,room . ,card) '(((40 2) . "Within") ((12 2) . "Overwrite the old tide table?\n\nWithin")))
        (setq shown nil)
        (cl-letf (((symbol-function 'rmc--toast-rooms) (lambda () (list room))))
          (rmc-tests--ask [?\C-h ?n] "Overwrite the old tide table?" '(?y ?n)))
        (should (equal (substring-no-properties (car shown)) card))))))

;; Red when a question read by key over an open minibuffer says nothing till its help shows.
(ert-deftest rmc-key-question-shows-over-an-open-minibuffer ()
  "From the first key, refused or answered, and what it was asked over is back.
One too long for its toast has the keys that answer it."
  (let ((map (current-global-map)) (read (symbol-function 'read-key)) (rmc-tests--rows 60) (noninteractive nil) asker said inner)
    (define-key map [f9] (lambda () (interactive)
                           (let ((y-or-n-p-use-read-key t) (read-char-choice-use-read-key t))
                             (setq inner (condition-case nil (apply asker) (quit 'quit))))))
    (define-key map [f10] #'recursive-edit)
    (unwind-protect
        (cl-letf (((symbol-function 'ding) #'ignore)
                  ((symbol-function 'read-key)
                   (lambda (&rest args)
                     (push (mapcar (lambda (toast) (substring-no-properties (nth 1 toast))) romacs-layer--toasts) said)
                     (apply read args))))
          (pcase-dolist (`(,rmc-tests--asker ,over ,into ,out . ,question)
                         '((read-string [] [] [?\r] "Name?") (read-string [] [f10] [?\C-\M-c ?\r] "Name?")
                           (completing-read [] [] [?\r] "File?" ("tides"))
                           (read-multiple-choice [??] [] [?n] "Which?" ((?a "all" "Every one") (?n "none")))
                           (read-multiple-choice [?? ?z] [] [?n] "Which?" ((?a "all" "Every one") (?n "none")))))
            (pcase-dolist (`(,ask ,no . ,args)
                           `(,@rmc-help-form-tests--askers (y-or-n-p nil ,(concat "Take it " (string-join (make-list 60 "or not") " ") "?"))))
              (dolist (end `((?n . ,no) (?\C-g . quit)))
                (setq asker (cons ask args) said nil)
                (pcase-let ((`(,_ ,_ (,before ,after) ,_)
                             (apply #'rmc-tests--ask (vconcat over [f8] into (list 'f9 (car end)) (substring out 0 (length into)) [f8] (substring out (length into))) question)))
                  (ert-info ((format "%s %s %s" rmc-tests--asker over ask))
                    (should (equal inner (cdr end)))
                    (should (string-match-p (if (eq ask 'y-or-n-p) "\\`Take it\\(?:.\\|\n\\)*\\? +y.yes · n.no *\\'" "\\`Take it\\?") (caar said)))
                    (should-not (cdr said))
                    ;; It is back without its refusal.
                    (cl-callf (lambda (said) (replace-regexp-in-string (format " *%s.*" (romacs-icon 'agent-failed)) "" said)) (nth 3 before))
                    (should (equal after before))
                    (should-not (or romacs-layer--question romacs-layer--toasts)))))))
          ;; Without layers the echo area says it.
          (setq asker '(y-or-n-p "Take it?") said nil)
          (cl-letf (((symbol-function 'rmc--put-toast) (lambda (&rest _) (error "No layers"))) (rmc-tests--asker #'read-string)
                    ((symbol-function 'rmc--card-p) #'ignore))
            (rmc-tests--ask [f9 ?n ?\r] "Name?")
            (should-not inner)))
      (dolist (key '([f9] [f10])) (define-key map key nil)))))

(defun rmc-help-form-tests--key-question (lines room keys &rest question)
  "Type KEYS at QUESTION, a function and its arguments, by key over a minibuffer.
Its toast has LINES as an option and the ROOM (BOTTOM COLUMNS).  Return the
texts of its toast at the first key, of its card, nil for none, and of its toast
at the last key."
  (let ((read (symbol-function 'read-key)) (show (symbol-function 'romacs-popup-show)) (romacs-layer-toast-lines lines)
        (y-or-n-p-use-read-key t) (read-char-choice-use-read-key t) (help-char ?\C-h) (rmc-tests--rows 60) (noninteractive nil)
        (rmc-tests--asker #'read-string) (map (current-global-map)) said now card)
    (define-key map [f9] (lambda () (interactive) (apply question)))
    (cl-letf (((symbol-function 'romacs-layer--toast-area) (lambda () `(0 0 420 . ,room)))
              ((symbol-function 'ding) #'ignore)
              ((symbol-function 'read-key)
               (lambda (&rest args)
                 (setq now (substring-no-properties (nth 1 (car romacs-layer--toasts))) said (or said now))
                 (apply read args)))
              ((symbol-function 'romacs-popup-show)
               (lambda (&rest args) (prog1 (apply show args) (setq card (substring-no-properties (car (rmc-tests--cards))))))))
      (unwind-protect (rmc-tests--ask (vconcat [f9] keys [?\r]) "Name?") (define-key map [f9] nil)))
    (list said card now)))

(defconst rmc-help-form-tests--server
  "[eglot] Server wants to:\n  Rename `tides.el' to `moon.el'\n  Delete `foo.txt'\nProceed? "
  "A question of more lines than a toast has.")

;; Red when a question read by key asks to confirm what it does not show.
(ert-deftest rmc-key-question-has-the-rows-it-needs ()
  (dolist (lines '(1 2))
    (should (equal (string-trim-right (rmc-tests--plain (car (rmc-help-form-tests--key-question lines '(200 34) [?n] 'y-or-n-p rmc-help-form-tests--server))))
                   (concat rmc-help-form-tests--server " y yes · n no")))
    (should (equal (car (rmc-help-form-tests--key-question lines '(200 24) [?n] 'read-char-choice "Overwrite the table of tides? [Type y, n, q or !] " '(?y ?n)))
                   "Overwrite the table of\ntides? [Type y, n, q or\n!] "))))

;; Red when a question with no room loses a key that answers, or is nowhere to be read whole.
(ert-deftest rmc-key-question-without-room-has-its-keys-and-help ()
  (let ((long (concat "Overwrite " (string-join (make-list 20 "this and") " ") " that?")))
    (pcase-dolist (`(,lines ,columns ,said . ,question)
                   `((1 30 "\\`\\[.*…  y · n · C-h *\\'" y-or-n-p ,rmc-help-form-tests--server)
                     (1 18 "\\`.*  y · n · C-h *\\'" y-or-n-p ,rmc-help-form-tests--server)
                     (2 24 "\\`\\[.*Proceed\\?  y · n · C-h *\\'" y-or-n-p ,rmc-help-form-tests--server)
                     (2 24 "\\`Ov.*….*\\[Type y, n, q or !] C-h help \\'"
                        read-char-choice ,(concat long " [Type y, n, q or !] ") (?y ?n))))
      (pcase-let ((`(,toast ,card ,by) (apply #'rmc-help-form-tests--key-question lines (list (if (= lines 1) 50 68) columns) [?\C-h ?n] question)))
        (ert-info ((format "%s %s %S" lines columns toast))
          (should (string-match-p said (string-replace "\n" " " toast)))
          (should (length< (split-string toast "\n") (1+ lines)))
          ;; The help that shows says itself what turns it.
          (should (string-match-p "y\\(?:,\\|\\(?: yes\\)? ·\\) n" (rmc-tests--plain by)))
          (should-not (string-search "C-h" by))
          ;; The question's last line shows, and what is cut is in the card.
          (should (rmc--says-p (concat card "\nProceed?") (string-trim-right (nth 1 question)))))))))

;; Red when an option for more rows than the pane has takes the room of the keys or of the help.
(ert-deftest rmc-key-question-leaves-the-pane-room-for-its-help ()
  (let ((question (concat (mapconcat (lambda (n) (format "  Delete `%d.txt'\n" n)) (number-sequence 1 7)) "Proceed? ")))
    ;; Of the 72 pixels, a row each, the help needs all but 6.
    (dolist (lines '(1 2 6 18))
      (let ((toast (car (rmc-help-form-tests--key-question lines '(72 40) [?\C-h ?n] 'y-or-n-p question))))
        (should (length< (split-string toast "\n") 7))
        (should (string-match-p "y yes · n no · C-h\\(?: help\\)? *\\'" (rmc-tests--plain toast)))))))

;; Red when a question cut to its room drops keys that its caller takes, but named in no brackets.
(ert-deftest rmc-key-question-without-room-has-the-keys-its-caller-takes ()
  (let* ((question "Please type y, n, !, i, +, or C-v/M-v to scroll: ") (keys '(?+ ?! ?i ?y ?n ?\s))
         (ask (lambda (columns) (rmc-help-form-tests--key-question 2 (list 68 columns) [?\C-h ?n] 'read-char-choice question keys))))
    (should (equal (car (funcall ask 60)) question))
    (pcase-let ((`(,toast ,card) (funcall ask 22)))
      (should (string-match-p "\\`Ple.*….*  \n\\+ ! i y n SPC C-h *\\'" toast))
      (should (rmc--says-p (or card "") question)))
    ;; The line that its keys follow shows, so its card has only what does not.
    (pcase-let ((`(,toast ,card) (rmc-help-form-tests--key-question 2 '(68 40) [?\C-h ?n] 'read-char-choice "Two files changed.\ntides.org\nmoon.org\nharbour.org\nProceed? (y or n) " '(?y ?n ?q ?r))))
      (should (string-match-p "\nProceed\\? +y · n · q · r" toast))
      (should-not (string-search "Proceed" card)))
    ;; A caller's own `C-h' is named once.
    (let ((said (car (rmc-help-form-tests--key-question 1 '(50 26) [?n] 'read-char-choice "tides changed on disk; really edit the buffer? " '(?y ?n ?r ?? ?\C-h)))))
      (should (string-match-p "y · n · r · \\? · C-h *\\'" said)))))

;; Red when the keys take a long file name's question, or its help does not say it.
(ert-deftest rmc-key-question-of-a-changed-file-keeps-its-words ()
  (let* ((name "monthly-report-with-household-spending-for-the-last-quarter.txt") (whole (concat name " changed on disk; edit it?"))
         (ask (lambda (function &rest args)
                (cl-letf (((symbol-function 'discard-input) #'ignore))
                  (apply #'rmc-help-form-tests--key-question 2 '(68 30) [?\C-h ?n]
                         (lambda (&rest args) (condition-case nil (apply function args) (file-supersession 'kept))) args))))
         (says (lambda (said end &optional left)
                 (should (string-match-p (concat "\\`mont[^…]*…\\(?:.\\|\n\\)*edit[ \n]it\\?[ \n]+" end) (car said)))
                 (should (rmc--says-p (nth 1 said) (or left whole))))))
    (let ((said (funcall ask #'ask-user-about-supersession-threat (concat "/srv/tides/" name))))
      (funcall says said "y · n · r · \\?" name)
      ;; The name alone gives way: why it asks stays.
      (should (string-search "…rter.txt changed on disk;" (car said)))
      (should (string-match-p "\\`monthly\\(?:.\\|\n\\)*\\.\ntxt\n\ny +edit +Keep your text; it\n +wins on save\nn +cancel +Change nothing\nr +revert +Load the file;\n +drops any edits\\'" (nth 1 said))))
    ;; A caller that names some of its keys has them once, in the line of all.
    (funcall says (funcall ask #'read-char-choice (concat whole " (y, n, r or C-h) ") '(?y ?n ?r ??)) "y · n · r · \\? · C-h")
    ;; An end that says what its keys do is of the question: cut, and in the help.
    (let* ((question "Pick one (y = save the new data and replace all previous copies, n = keep the older version, C-v to scroll) ")
           (said (funcall ask #'read-char-choice question '(?y ?n ?q))))
      (should (string-match-p "\\`Pick one (y[^…]*…\\(?:.\\|\n\\)*y · n · q · C-h" (car said)))
      (should (rmc--says-p (or (nth 1 said) "") question)))))

;; Red when a page of the help ends inside an answer, or does not say that there are more.
(ert-deftest rmc-question-of-a-changed-file-has-whole-answers-and-a-count ()
  (let ((noninteractive nil) (max-mini-window-height 2)
        (rmc-tests--asker (lambda (file) (condition-case nil (ask-user-about-supersession-threat file) (file-supersession 'kept)))))
    (cl-letf (((symbol-function 'discard-input) #'ignore) ((symbol-function 'romacs-popup-room) (lambda (_) '(28 . 30))))
      (pcase-dolist (`(,rmc-tests--rows . ,end) '((3 . "1/4 · \\? next") (6 . "n .*Change nothing\nr .*Load the file;\n +drops any edits\n1/2 · \\? next")))
        (pcase-let ((`(,answer ,_ (,asked ,helped) ,_) (rmc-tests--ask [f8 ?? f8 ?n] "/srv/Seminar on series and limits.org")))
          (should (eq answer 'kept))
          (should (string-match-p "\\`Sem.*….*\\.org changed on disk;\nedit it\\? |y · n · r · \\?" (nth 3 asked)))
          (should (string-match-p "it\\? |\\(?:y · n · r\\)?\\'" (nth 3 helped)))
          (should (string-match-p (concat "\\`y .*Keep your text;\n +it wins on save\n" end "\\'") (car (nth 2 helped)))))))))

;; Red when the help has whose lock it is run on from the file's name.
(ert-deftest rmc-help-of-a-locked-file-says-who-has-the-lock ()
  (let ((noninteractive nil) (rmc-tests--rows 60) (max-mini-window-height 2)
        (rmc-tests--asker (lambda (&rest args) (condition-case nil (apply #'ask-user-about-lock args) (file-locked 'locked)))))
    (cl-letf* (((symbol-function 'discard-input) #'ignore) (columns nil) ((symbol-function 'romacs-popup-room) (lambda (_) (cons columns 30)))
               (say (lambda (file owner keys) (car (nth 2 (rmc-tests--ask keys file owner))))))
      ;; Who differ by their host alone, and one longer than a row.
      (dolist (owner '("editor@research-eu (pid 1234)" "editor@research-us (pid 1234)" "editor-in-chief@laboratory (pid 1234)"))
        (setq columns 28)
        (should (string-search (concat "Locked by " owner)
                               (string-replace "\n" " " (car (nth 2 (funcall say "/srv/Seminar on series and limits.org" owner [?? f8 ?q]))))))
        (setq columns 100)
        (should (string-search (concat "notes.org is locked by " owner "; edit") (nth 3 (funcall say "/srv/notes.org" owner [f8 ?q]))))
        (setq columns 34 max-mini-window-height 3)
        (should (string-search (if (< (length owner) 30) owner "editor-in-chief") (string-replace "\n" " " (nth 3 (funcall say "/srv/doc.md" owner [f8 ?q]))))))
      ;; The file's name gives way first, and each answer has a row in the least of helps.
      (setq columns 29)
      (should (string-search "\nby editor@lab (pid 1234);" (nth 3 (funcall say "/srv/Seminar on series and limits.org" "editor@lab (pid 1234)" [f8 ?q]))))
      (let ((rmc-tests--rows 2))
        (should (equal (mapcar (lambda (state) (car (nth 2 state))) (nth 2 (rmc-tests--ask [?? f8 ?? f8 ?? f8 ?q] "/srv/doc.md" "editor@lab (pid 1234)")))
                       '("s  steal    Take their lock\n1/3 · ? next" "p  proceed  Last save wins\n2/3 · ? next" "q  quit     Change nothing\n3/3 · ? first")))))))

;; Red when the question of a locked file names keys without what they do, or answers otherwise.
(ert-deftest rmc-question-of-a-locked-file-names-its-answers ()
  (let ((noninteractive nil) (rmc-tests--rows 60)
        (rmc-tests--asker (lambda (&rest args) (condition-case nil (apply #'ask-user-about-lock args) (file-locked 'locked)))))
    (cl-letf (((symbol-function 'discard-input) #'ignore))
      (pcase-dolist (`(,key . ,answer) '((?s . t) (?p) (?q . locked) (?\C-g . locked)))
        (let ((said (rmc-tests--ask-wide (vector 'f8 key) "/srv/tides.txt" "moon@harbour")))
          (should (eq (car said) answer))
          (should (equal (string-replace "\n" "" (nth 3 (car (nth 2 said))))
                         "tides.txt is locked by moon@harbour; edit it? |s steal · p proceed · q quit · ? help")))))))

(defun rmc-help-form-tests--boxes ()
  "The boxes of the card that shows and of its question, and the card's text."
  (when-let* ((card (seq-find (lambda (layer) (eq (plist-get layer :kind) 'card)) (romacs-layers))) (root (romacs-chrome-root-frame)))
    (list (romacs-layer--box (romacs-layer--frame-of (plist-get card :buffer) root)) (car (rmc--boxes root)) (car (rmc-tests--cards)))))

;; Red when a key ends the question without an answer, or that lets the edit through.
(ert-deftest rmc-question-of-a-file-without-an-answer-changes-nothing ()
  (let* ((noninteractive nil) (rmc-tests--rows 60) (create-lockfiles nil) (file (make-temp-file "changed-file" nil ".txt" "tides\n"))
         (buffer (find-file-noselect file)) (edit (lambda (ask &rest args) (with-current-buffer buffer (apply ask args) (insert "X")))))
    (unwind-protect
        (cl-letf (((symbol-function 'discard-input) #'ignore) ((symbol-function 'ding) #'ignore))
          (pcase-dolist (`(,key ,signal . ,question) `((?n file-supersession ask-user-about-supersession-threat ,file)
                                                       (?q file-locked ask-user-about-lock ,file "moon@harbour")))
            (pcase-let* ((rmc-tests--asker (lambda (&rest question) (condition-case err (apply edit question) (file-error (car err)))))
                         (`(,said ,_ (,refused) ,_) (apply #'rmc-tests--ask-wide (vector ?\C-\M-c 'f8 key) question)))
              ;; The question is still there after the key that would leave it.
              (should (string-search "not a choice" (nth 3 refused)))
              (should (eq said signal))
              (should (equal (with-current-buffer buffer (buffer-string)) "tides\n")))))
      (with-current-buffer buffer (set-buffer-modified-p nil))
      (kill-buffer buffer)
      (delete-file file))))

;; Red when a question and its help have two widths, an empty row between them or a line twice.
(ert-deftest rmc-question-and-its-help-have-one-outline ()
  (let ((map (current-global-map)) (read (symbol-function 'read-key)) (noninteractive nil) (help-char ?\C-h) (rmc-tests--rows 60)
        (read-char-choice-use-read-key t) (y-or-n-p-use-read-key t) (rmc-tests--asker #'read-string) asker seen)
    (define-key map [f9] (lambda () (interactive) (apply asker)))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-popup-room) (lambda (_) '(50 . 30)))
                  ((symbol-function 'romacs-layer--toast-area) (lambda () '(0 0 80 200 50)))
                  ((symbol-function 'read-key)
                   (lambda (&rest args)
                     (push (cons (substring-no-properties (nth 1 (car romacs-layer--toasts))) (rmc-help-form-tests--boxes)) seen)
                     (apply read args))))
          (pcase-dolist (`(,help-form . ,question)
                         `((nil read-multiple-choice "Use it?" ((?y "yes" "Load the newer text of the list") (?n "no" "Keep the copy in memory"))
                                "A newer revision of the reading list is on disk.")
                           ("It loads the newer text of the list, which is on disk." y-or-n-p "Use it?")))
            (setq asker question seen nil)
            (rmc-tests--ask [f9 ?? ?n ?\r] "Name?")
            (pcase-let ((`((,said ,card ,asks ,text) (,alone . ,_)) seen))
              (should (equal (list (car card) (nth 2 card)) (list (car asks) (nth 2 asks))))
              (should (string-prefix-p "Use it?" said))
              (should-not (seq-some #'string-blank-p (split-string said "\n")))
              (should-not (string-search "Use it?" text))
              (should (<= (length (split-string said "\n")) (length (split-string alone "\n")))))))
      (define-key map [f9] nil))))

;; Red when the help of a question that the minibuffer cuts does not say it.
(ert-deftest rmc-help-form-says-the-question-that-the-minibuffer-cuts ()
  (let ((help-form "Within") (help-char ?\C-h) (noninteractive nil) (rmc-tests--rows 60) (max-mini-window-height 2)
        (rmc-tests--asker #'read-char-choice) (long (concat (string-join (make-list 20 "tide") " ") " changed; edit anyway?")))
    (cl-letf (((symbol-function 'romacs-popup-room) (lambda (_) '(36 . 30))))
      (dolist (question (list "Edit anyway?" long))
        (let ((card (rmc-tests--plain (car (nth 2 (car (nth 2 (rmc-tests--ask [?\C-h f8 ?n] question '(?y ?n)))))))))
          (should (string-search "Within" card))
          (should (eq (rmc--says-p card question) (eq question long)))))
      ;; It shows a path whole, which so takes more rows than one shortened does.
      (let ((question "Rename '/srv/tides/archive/december/harbour/notes.txt' to '/srv/tides/archive/january/harbour/notes.txt'? ") (max-mini-window-height 4))
        (should (rmc--says-p (rmc-tests--plain (car (nth 2 (car (nth 2 (rmc-tests--ask [?\C-h f8 ?n] question '(?y ?n))))))) question))))))

;; Red when the minibuffer cuts a question's start off, or lays out one that it holds.
(ert-deftest rmc-minibuffer-question-is-cut-as-one-by-key ()
  (let* ((help-char ?\C-h) (noninteractive nil) (rmc-tests--rows 60) (max-mini-window-height 2) read asked helped
         (rmc-tests--asker #'read-char-choice) (whole (concat (string-join (make-list 20 "tide") " ") " changed; edit anyway?"))
         (ask (lambda (question keys)
                (cl-letf* (((symbol-function 'romacs-popup-room) (lambda (_) '(36 . 30))) (reader (symbol-function 'read-char-from-minibuffer))
                           ((symbol-function 'read-char-from-minibuffer) (lambda (prompt &rest args) (push prompt read) (apply reader prompt args))))
                  (pcase-let ((`(,answer ,_ ,(and during `((,_ ,_ ,_ ,said) . ,_)) ,_) (rmc-tests--ask keys question '(?y ?n))))
                    (should (eq answer ?n))
                    (should (equal (pop read) question))
                    (setq asked said helped (nth 3 (nth 1 during)))
                    (rmc-tests--plain (or (car (nth 2 (car (last during)))) "")))))))
    (dolist (help-form '(nil "Within"))
      (should (rmc--says-p (funcall ask (concat whole " (y or n) ") [f8 ?\C-h f8 ?n]) whole))
      (should (string-match-p "\\`tide [^…]*…[^…]*edit[ \n]anyway\\?[ \n]+(y or n) C-h" asked))
      ;; The card that shows says what turns it.
      (should (string-match-p "anyway\\?[ \n]+(y or n)[ |]*\\'" helped)))
    (funcall ask (concat whole " ") [f8 ?\C-h f8 ?n])
    (should (string-match-p "\\`tide [^…]*…[^…]*edit[ \n]anyway\\?[ |]+[ \n]*y · n · C-h" asked))
    (should (string-match-p "anyway\\?[ |]+[ \n]*y · n[ |]*\\'" helped))
    ;; Nor does one that another is asked over: the keys are that one's.
    (should-not (string-search "C-h" (rmc--cut-in '(36 2 nil nil) (concat whole " (y or n) ") '((?y) (?n) (help ?\C-h . cut)) 'alone)))
    ;; One that has its room is as its reader shows it.
    (funcall ask "Edit it? (y or n) " [f8 ?n])
    (should (string-match-p "\\`Edit it\\? (y or n) *|?\\'" asked))))

;; Red when a caller's own way to show its prompt is lost, or its keys go out of sight for it.
(ert-deftest rmc-minibuffer-question-that-shows-other-text-is-read-as-given ()
  (let ((noninteractive nil) (rmc-tests--rows 60) (max-mini-window-height 2) (rmc-tests--asker #'read-char-choice))
    (cl-letf (((symbol-function 'romacs-popup-room) (lambda (_) '(36 . 30))))
      (dolist (own (list (propertize "HIDDEN " 'invisible t) (propertize "@" 'display "confidential-")))
        (let ((prompt (concat own (make-string 60 ?x) ".pdf changed; edit? (y/n) ")) read)
          (define-key (current-global-map) [f9] (lambda () (interactive) (push (list (minibuffer-prompt) (overlays-in (point-min) (point-max))) read)))
          (unwind-protect (should (eq (car (rmc-tests--ask [f9 ?n] prompt '(?y ?n))) ?n))
            (define-key (current-global-map) [f9] nil))
          (pcase-let ((`((,asked ,laid)) read))
            (should-not laid)
            (dolist (property '(invisible display))
              (should (equal (get-text-property 0 property asked) (get-text-property 0 property prompt))))))))))

;; Red when a question that its room holds takes `C-h' from the user's own binding.
(ert-deftest rmc-minibuffer-question-leaves-the-user-their-help-key ()
  (let ((help-char ?\C-h) (noninteractive nil) (rmc-tests--asker #'read-char-choice) (old (lookup-key read-char-from-minibuffer-map [?\C-h])) (mine 0))
    (define-key read-char-from-minibuffer-map [?\C-h] (lambda () (interactive) (cl-incf mine)))
    (unwind-protect (should (eq (car (rmc-tests--ask [?\C-h ?n] "Go on?" '(?y ?n))) ?n))
      (define-key read-char-from-minibuffer-map [?\C-h] old))
    (should (= mine 1))))

;; Red when a file name that lost its directories passes for one said whole.
(ert-deftest rmc-key-question-card-says-a-path-whole ()
  (let* ((help-form "Within") (question "Overwrite /srv/tides/archive/2026/december/harbour/measurements/notes.txt? ")
         (said (rmc-help-form-tests--key-question 2 '(200 40) [?\C-h ?n] 'y-or-n-p question)))
    (should (string-search "/…/" (car said)))
    (should (rmc--says-p (nth 1 said) question))
    (should (string-suffix-p "\n\nWithin" (nth 1 said)))))

;; Red when a question's cost grows with text that no toast shows.
(ert-deftest rmc-key-question-measures-what-can-show ()
  (let ((wrap (symbol-function 'romacs-layer--toast-line)) (width (symbol-function 'romacs-layer--toast-width)) (measured 0) (long (make-string 32000 ?x)))
    (cl-letf (((symbol-function 'romacs-layer--toast-area) (lambda () '(0 0 420 50 40)))
              ((symbol-function 'romacs-layer--toast-line)
               (lambda (line &rest args) (cl-incf measured (length line)) (apply wrap line args))))
      (rmc--cut-to-keys (concat long "? (y or n) ") ?\C-h)
      (should (< 0 measured 10000)))
    ;; In the minibuffer the whole is tried first, by no more than its first rows.
    (setq measured 0)
    ;; SMELL(test-stub): it counts what the real one is given.
    (cl-letf (((symbol-function 'romacs-layer--toast-width) (lambda (text) (cl-incf measured (length text)) (funcall width text))))
      (should (rmc--cut-in '(40 2 nil nil) (concat long "? (y or n) ") '((?y) (?n) (help ?\C-h . cut))))
      (should (< 0 measured 500000)))))

;; Red when a toast that fails as it shows leaves its question on the screen.
(ert-deftest rmc-key-question-whose-toast-fails-is-gone ()
  (let ((map (current-global-map)) (toast (symbol-function 'romacs-layer-toast)) (noninteractive nil) failed)
    (define-key map [f9] (lambda () (interactive)
                           (setq failed (condition-case err (rmc-read-key "Take it?") (error (cadr err))))))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-layer-toast) (lambda (&rest args) (apply toast args) (error "No room")))
                  (rmc-tests--asker #'read-string))
          (rmc-tests--ask [f9 ?\C-g] "Name?")
          (should (equal failed "No room"))
          (should-not (or romacs-layer--question romacs-layer--toasts)))
      (romacs-layer-question nil)
      (define-key map [f9] nil))))

;; Red when a key question with help takes down for good the toast it was asked over.
(ert-deftest rmc-help-form-gives-the-toast-back-to-the-question-under-it ()
  (let ((romacs-layer--question nil) (choices '((?y "yes") (?n "no"))) (inhibit-message t) during)
    (cl-letf (((symbol-function 'rmc--card-p) #'always) ((symbol-function 'rmc--show-card) #'ignore)
              ((symbol-function 'rmc--toast-rooms) (lambda () '((60 2))))
              ((symbol-function 'romacs-layer-question) (lambda (text) (setq romacs-layer--question text)))
              ((symbol-function 'read-key) (lambda (&rest _) (push romacs-layer--question during) ?n)))
      (let ((say (rmc--say-in-toast "Outer?" choices)))
        (rmc--with-help "Outer?" choices nil nil say
                        (lambda (_)
                          (let ((asked (progn (funcall say nil) romacs-layer--question)))
                            (should (eq (rmc--read-key-by-card "Take it?" "Take it?" "Within" '(?\C-h) (lambda (_) "Take it?")) ?n))
                            (should (equal during '("Take it?")))
                            (should (string-search "Outer?" romacs-layer--question))
                            (should (equal romacs-layer--question asked)))))))))

;; Red when a question takes the toast of another with its words for its own,
;; or has none again after that.
(ert-deftest rmc-help-form-question-asked-again-over-itself ()
  ;; With help open on the first, on the one over it, on both and on neither.
  (pcase-dolist (`(,first . ,helped) '((nil) (nil . t) (t) (t . t)))
    (let ((romacs-layer--question nil) (inhibit-message t) (help-char ?\C-h) (help-form "Within") (prompt "Take it?") (outer nil) (keys nil))
      (cl-letf (((symbol-function 'rmc--card-p) #'always) ((symbol-function 'rmc--show-card) #'ignore)
                ((symbol-function 'minibuffer-depth) (lambda () 1)) ((symbol-function 'romacs-layer-toast) #'ignore)
                ((symbol-function 'rmc--toast-rooms) (lambda () '((60 2))))
                ((symbol-function 'romacs-layer-question) (lambda (text) (setq romacs-layer--question text)))
                ((symbol-function 'read-key) (lambda (&rest _) (funcall (or (pop keys) (error "No key"))))))
        (let ((inner (lambda (key)
                       (lambda ()
                         (let ((theirs romacs-layer--question))
                           (should-not (eq theirs outer))
                           (run-hooks 'text-scale-mode-hook)
                           (should (eq romacs-layer--question theirs))
                           key)))))
          (setq keys (list (lambda ()
                             (setq outer romacs-layer--question)
                             (setq keys (if helped (list (funcall inner help-char) (funcall inner ?y)) (list (funcall inner ?y))))
                             (should (eq (rmc-read-key prompt) ?y))
                             (should (and outer (eq romacs-layer--question outer)))
                             ?n)))
          (when first (push (lambda () help-char) keys))
          (should (eq (rmc-read-key prompt) ?n))
          (should-not (or keys rmc--asking romacs-layer--question)))))))

;; Red when what a setup hook asks first, by key or with its help open, shows
;; the question whose setup that is, or has that left in another buffer.
(ert-deftest rmc-help-form-asked-before-the-setup-of-a-question ()
  (let ((help-form "Within") (help-char ?\C-h) (rmc-tests--rows 60) (choices '((?a "all" "Every one") (?n "none"))) got)
    (pcase-dolist (`(,inner . ,keys)
                   (list (cons (lambda () (with-minibuffer-selected-window (let ((y-or-n-p-use-read-key t)) (y-or-n-p "Take it?")))) [?\C-h ?y])
                         (cons (lambda () (y-or-n-p "Take it?")) [?\C-h f8 ?y])))
      (with-temp-buffer
        (insert "A document")
        (save-window-excursion
          (switch-to-buffer (current-buffer))
          (pcase-let* ((minibuffer-setup-hook (cons (lambda () (when (= (minibuffer-depth) 1) (setq got (list (funcall inner))))) minibuffer-setup-hook))
                       (`(,answer ,before ,states ,after) (let ((noninteractive nil)) (rmc-tests--ask (vconcat keys [f8 ?? f8 ?a]) "Outer?" choices)))
                       (`(,asked ,helped) (last states 2)))
            (should (equal got '(t)))
            (should (equal (car answer) ?a))
            (dolist (state (butlast states 2))
              (should (equal (nth 2 state) '("Within")))
              (should-not (string-search "Outer?" (nth 3 state))))
            (should (string-match-p "\\`Outer\\? .*a all" (nth 3 asked)))
            (should-not (nth 2 asked))
            (should (equal (length (nth 2 helped)) 1))
            (should (equal after before))
            (should-not (or rmc--asking romacs-layer--question (overlays-in (point-min) (point-max))))))))))

;; Red when a refused question says so again after a key question with help over it.
(ert-deftest rmc-help-form-leaves-no-old-refusal ()
  (let ((map (current-global-map)) (help-char ?\C-h) (rmc-tests--rows 60) (choices '((?a "all" "Every one") (?n "none"))))
    (define-key map [f9] (lambda () (interactive) (let ((help-form "Within") (y-or-n-p-use-read-key t)) (y-or-n-p "Take it?"))))
    (unwind-protect
        (cl-letf (((symbol-function 'ding) #'ignore))
          (dolist (help '([] [??]))
            (pcase-let* ((`(,_ ,_ (,refused ,back) ,_)
                          (let ((noninteractive nil)) (rmc-tests--ask-wide (vconcat help [?z f8 f9 ?\C-h ?n f8 ?n]) "Which?" choices)))
                         (said (lambda (state) (string-search "not a choice" (nth 3 state)))))
              (should (funcall said refused))
              (should-not (funcall said back))
              (should (string-match-p "\\`Which\\? " (nth 3 back)))
              (should (equal (nth 2 back) (nth 2 refused))))))
      (define-key map [f9] nil))))

;; Red when a `help-form' is evaluated to know its text and again to show it.
(ert-deftest rmc-help-form-is-evaluated-once-without-layers ()
  (let* ((help-char ?\C-h) (read-char-choice-use-read-key t) (made 0) (rmc-tests--asker #'read-char-choice)
         (help-form (lambda () (if (> (cl-incf made) 1) (error "Made again") "Within")))
         (help-form `(funcall ,help-form)))
    (cl-letf (((symbol-function 'rmc--card-p) #'ignore))
      (should (eq (car (rmc-tests--ask [?\C-h ?n] "Take it?" '(?y ?n))) ?n)))
    (should (= made 1))))

(provide 'rmc-help-form-tests)
;;; rmc-help-form-tests.el ends here
