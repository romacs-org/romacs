;;; rmc-tests.el --- The help of a multiple choice question  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; What rmc-test-ask.el types at a question, and what shows.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'rmc)
(require 'novice)
(require 'romacs-popup)
(require 'rmc-test-ask)

(defconst rmc-tests--choices
  '((?a "all" "Every one of them") (?n "none" "Leave them as they are")))

(ert-deftest rmc-help-moves-no-window ()
  "`?' explains the choices over the windows, which keep their places, the
question open; the answer or a quit takes the help away."
  (dolist (end '((?n . (?n "none" "Leave them as they are")) (?\C-g . quit) (escape . quit)))
    (pcase-let ((`(,answer ,before (,asked ,during) ,after)
                 (rmc-tests--ask (vector 'f8 ?? 'f8 (car end)) "Which?" rmc-tests--choices)))
      (should (equal (car during) (car before)))
      (should (eq (nth 1 during) (nth 1 asked)))
      (should (equal (length (nth 2 during)) 1))
      (should (string-match-p "a +all +Every one of them\nn +none +Leave them as they are" (car (nth 2 during))))
      (should (equal answer (cdr end)))
      (should (equal after before)))))

(defun rmc-tests--pages (key &rest question)
  "The card's texts at QUESTION, each after one more KEY, up to an answer."
  (mapcar (lambda (state) (car (nth 2 state)))
          (nth 2 (apply #'rmc-tests--ask (vector 'f8 key 'f8 key 'f8 key 'f8 key 'f8 ?n) question))))

(defun rmc-tests--turns (pages key said)
  "Check that PAGES say SAID in order, count and name KEY, then start again."
  (cl-loop for page in pages for text in said for n from 1
           do (should (string-search text page))
           do (should (string-search (format "%d/%d" n (length said)) page))
           do (should (string-search (key-description (vector key)) page)))
  (should (equal (nth (length said) pages) (car pages))))

(ert-deftest rmc-help-longer-than-its-card-turns ()
  "`?', which a card names, brings the rest, of the choices or a caller's
text, in the minibuffer and in a dialog, where a click asked.  So does
`help-char', named where `?' is an answer."
  (let ((help-char ?\C-h) (rmc-tests--rows 2) (said '("one" "two" "three")))
    (rmc-tests--turns (cdr (rmc-tests--pages ?? "Which?" '((?a "all" "one") (?n "none" "two") (?s "some" "three")))) ?? said)
    (dolist (use-dialog-box-override '(nil t))
      (dolist (key '(?? ?\C-h))
        (rmc-tests--turns (rmc-tests--pages key "Which?" '((?a "all") (?n "none")) "one\ntwo\nthree" "*Rmc Help*") ?? said)))
    (rmc-tests--turns (cdr (rmc-tests--pages ?\C-h "Which?" '((?? "all" "one") (?n "none" "two") (?s "some" "three")))) ?\C-h said)
    (should (equal (caar (rmc-tests--ask [?\C-h ??] "Which?" '((?? "what") (?n "none")))) ??))))

(ert-deftest rmc-question-is-alone-while-its-card-shows ()
  "The card has the keys then: the prompt gives them up and gets them back,
whatever was typed, asked in between or closed by hand."
  (let ((map (current-global-map)) (full "Which? |a all · n none · ? help"))
    (define-key map [f9] (lambda () (interactive) (insert "typed")))
    (define-key map [f10] (lambda () (interactive) (read-multiple-choice "Inner?" '((?i "in")))))
    (define-key map [f11] (lambda () (interactive)
                            (mapc #'kill-buffer (seq-filter (lambda (b) (buffer-local-value 'rmc--card b)) (buffer-list)))))
    (unwind-protect
        (pcase-let ((`(,answer ,_ ,states ,_)
                     (rmc-tests--ask-wide [f8 f9 ?? f8 f10 f8 ?i f8 ?? f8 f11 f8 ?? ?a] "Which?" rmc-tests--choices)))
          (should (equal (car answer) ?a))
          (should (equal (mapcar (lambda (state) (nth 3 state)) states)
                         (list full "Which? typed|" "Inner? |i in" "Which? typed|" "Which? typed|" "Which? typed|a all · n none · ? help"))))
      (dolist (key '([f9] [f10] [f11])) (define-key map key nil)))))

(ert-deftest rmc-every-answer-has-its-key-on-screen ()
  "A help of one page that tells every choice has the question alone over it.
The others have it with the names.  The help's key is for the card's last row to say."
  (let ((words "Which? |a all · n none") (alone "Which? |") (named '((?a "all") (?n "none"))))
    (pcase-dolist (`(,rows ,choices ,help . ,said)
                   `((100 ,rmc-tests--choices nil ,alone ,alone) (1 ,rmc-tests--choices nil ,words ,words)
                     (100 ,rmc-tests--choices "Why" ,alone ,alone) (3 ,rmc-tests--choices "Why" ,words ,words)
                     (2 ,rmc-tests--choices "Why" ,words ,words)
                     (100 ,named "Why" ,words ,words) (2 ,named "1\n2\n3" ,words ,words)))
      (let ((rmc-tests--rows rows))
        (cl-loop for state in (nth 2 (rmc-tests--ask [?? f8 ?? f8 ?? f8 ?n] "Which?" choices help))
                 for one in said
                 do (should (nth 2 state))
                 do (should (equal (nth 3 state) one)))))))

;; Red when what a bare key does is behind the pages of a long question.
(ert-deftest rmc-help-starts-with-the-keys-that-say-nothing ()
  (let* ((lines (mapconcat (lambda (n) (format "Line %d of what it wants" n)) (number-sequence 1 9) "\n"))
         (first (lambda (columns &rest choices)
                  (cl-letf (((symbol-function 'romacs-popup-room) (lambda (_) `(,columns . 30))))
                    (let ((rmc-tests--rows 4) (max-mini-window-height 2))
                      (car (split-string (car (nth 2 (car (nth 2 (rmc-tests--ask [?? f8 ?n] (concat "Server:\n" lines "\nGo on?") choices))))) "\n"))))))
         (steal '((?s "steal it all" "Take their lock") (?n "nothing at all" "Change nothing"))))
    (should (equal (funcall first 60 '(?s "steal" "Take their lock") '(?n "leave" "Change nothing")) "Line 1 of what it wants"))
    (should (string-match-p "\\`s  steal it all" (apply first 24 steal)))
    ;; Yes and no need no name, but with more to say even their names hide it.
    (should (equal (funcall first 12 '(?y "Yes") '(?n "No")) "Server:"))
    (should (string-match-p "\\`y  Yes" (funcall first 12 '(?y "Yes" "Delete all") '(?n "No"))))
    (should (string-match-p "\\`y  yes  Try again" (funcall first 60 '(?y "yes" "Try again") '(?n "no" "Stop") '(?l "log"))))))

;; Red when the help starts with keys that the question names, or gives such a page to each.
(ert-deftest rmc-help-starts-with-what-the-question-lacks ()
  (let ((question "Server wants to:\nEdit src/a.py\nDelete old files\nEdit src/b.py\nGo on?") (max-mini-window-height 2)
        (pages (lambda (rows &rest question) (let ((rmc-tests--rows rows)) (mapcar (lambda (state) (car (nth 2 state))) (nth 2 (apply #'rmc-tests--ask [?? f8 ?? f8 ?? f8 ?n] question))))))
        (three '("Edit src/a.py\n1/3 · ? next" "Delete old files\n2/3 · ? next" "Edit src/b.py\n3/3 · ? first")) (plain '((?y "Yes") (?n "No"))))
    (cl-letf (((symbol-function 'romacs-popup-room) (lambda (_) '(28 . 30))))
      (should (equal (funcall pages 2 question plain) three))
      (should (equal (car (funcall pages 60 question '((?y "Yes" "Do it") (?n "No"))))
                     "Edit src/a.py\nDelete old files\nEdit src/b.py\n\ny  Yes  Do it\nn  No"))
      ;; Short choices share a page, after it.
      (should (equal (nth 1 (funcall pages 4 question '((?a "All" "Do it") (?n "None" "Leave it")))) "a  All   Do it\nn  None  Leave it\n\n2/2 · ? first"))
      ;; With nothing to say there is none, nor a key for it.
      (should (equal (funcall pages 60 "Go on?" plain) '(nil nil nil)))
      (should-not (string-search "?" (string-remove-prefix "Go on?" (nth 3 (car (nth 2 (rmc-tests--ask [f8 ?n] "Go on?" plain))))))))))

(ert-deftest rmc-question-and-card-settle-at-once ()
  "The keys take a row the card could have: where that row lets it tell every
choice the question gives it up, else keeps it, and drawn again both stay."
  (let ((map (current-global-map)) (choices '((?a "one" "Does") (?n "two") (?s "three"))) (boxes (symbol-function 'rmc--boxes)))
    (define-key map [f9] (lambda () (interactive)
                           (rmc--draw-card (seq-find (lambda (b) (buffer-local-value 'rmc--card b)) (buffer-list)))))
    (unwind-protect
        (cl-letf (((symbol-function 'rmc--boxes)
                   (lambda (root)
                     (pcase-let ((`((,left ,top ,right ,bottom) . ,_) (funcall boxes root))
                                 (keys (with-current-buffer (window-buffer (minibuffer-window)) (string-search "·" (rmc-tests--shown)))))
                       (list (list left top right (+ bottom (if keys 1 0))))))))
          (pcase-dolist (`(,rows ,said) '((3 "Which? |") (2 "Which? |a one · n two · s three")))
            (let* ((rmc-tests--rows rows)
                   (states (mapcar #'cddr (nth 2 (rmc-tests--ask [?? f8 f9 f8 f9 f8 ?n] "Which?" choices)))))
              (should (equal (nth 1 (car states)) said))
              (should (equal (nth 1 states) (car states)))
              (should (equal (nth 2 states) (car states))))))
      (define-key map [f9] nil))))

(ert-deftest rmc-refused-key-is-said-after-the-keys ()
  "With a card or none, until the help turns, and nothing else is drawn."
  (dolist (rmc-tests--rows '(3 -100))
    (let ((show (symbol-function 'romacs-popup-show)) (full "Which? |a all · n none") (help (if (< rmc-tests--rows 0) " · ? help" "")) (shown 0))
      (cl-letf (((symbol-function 'romacs-popup-room) (lambda (_) '(60 . 30)))
                ((symbol-function 'romacs-popup-show) (lambda (&rest args) (cl-incf shown) (apply show args))))
        (should (equal (mapcar (lambda (state) (nth 3 state))
                               (nth 2 (rmc-tests--ask [?? ?z f8 ?? f8 ?n] "Which?" '((?a "all") (?n "none")) "1\n2\n3\n4\n5")))
                       (list (concat full help " " (romacs-icon 'agent-failed) " " rmc--refusal) (concat full help))))
        (should (= shown (if (< rmc-tests--rows 0) 0 2)))))))

(ert-deftest rmc-refused-key-always-has-its-room ()
  "However wide the room, on the last row: for its mark, and for its words too
unless they would take one more row."
  (let ((rows (lambda (text) (length (split-string text "\n")))) forms)
    (dolist (question '("narrow-to-region is disabled. Use it?" "ファイルを上書きしますか？"))
      (dolist (how '(full named keys alone))
        (cl-loop for columns from 24 to 90
                 for said = (rmc--question question rmc-tests--disabled (list columns 9) how)
                 for keys = (rmc--refuse said nil) for room = (- (length said) (length keys))
                 for refused = (rmc--refuse said t)
                 do (should (rmc--fits-p refused columns (funcall rows keys)))
                 ;; Not broken for the mark: that has a row then.
                 when (>= columns (+ (string-width question) 3)) do (should (string-prefix-p question said))
                 do (should (<= (rmc--widest (split-string refused "\n")) (rmc--widest (split-string said "\n"))))
                 do (should (or (string-suffix-p rmc--refusal refused)
                                (not (rmc--fits-p (concat refused "    " rmc--refusal) columns (funcall rows keys)))))
                 do (cl-pushnew room forms))))
    (should (equal (sort forms #'<) '(1 2 15)))))

(ert-deftest rmc-help-leaves-typed-text-and-its-undo ()
  "Undo takes back what was typed, before the card opened or while it shows,
and after a question within; the prompt stays whole."
  (let ((map (current-global-map)) (full (concat "Which?  a all · n none · ? help " (make-string 15 ?\s))) texts)
    (define-key map [f9] (lambda () (interactive) (insert "typed")))
    (define-key map [f10] (lambda () (interactive) (read-multiple-choice "Inner?" '((?i "in")))))
    (define-key map [f11] (lambda () (interactive) (push (rmc-tests--plain (buffer-string)) texts)))
    (unwind-protect
        (dolist (keys '([f9 ?? f11 ?\C-_ f11 ?a] [?? f9 f10 ?i f11 ?\C-_ f11 ?a] [?? f9 f10 ?? ?i ?? f11 ?\C-_ f11 ?a]))
          (setq texts nil)
          (should (eq (caar (rmc-tests--ask keys "Which?" rmc-tests--choices)) ?a))
          (should (equal texts (list full (concat full "typed")))))
      (dolist (key '([f9] [f10] [f11])) (define-key map key nil)))))

(ert-deftest rmc-keys-show-where-the-card-does-not ()
  "An error while the card is drawn, or no room for it, leaves the choices."
  (let ((full "Which? |a all · n none · ? help"))
    (let ((rmc-tests--rows -100))
      (should (equal (mapcar (lambda (state) (cddr state)) (nth 2 (rmc-tests--ask [?? f8 ?n] "Which?" rmc-tests--choices)))
                     `((nil ,full)))))
    (let ((map (current-global-map)) (show (symbol-function 'romacs-popup-show)) (left 0) seen)
      (define-key map [f9] (lambda () (interactive)
                             (let ((help (lookup-key (current-local-map) "?"))) (ignore-errors (funcall help)))
                             (push (cddr (rmc-tests--state)) seen)))
      (unwind-protect
          ;; The first card fails, then one that already showed.
          (dolist (shown '(0 1))
            (setq left shown seen nil)
            (cl-letf (((symbol-function 'romacs-popup-show)
                       (lambda (&rest args) (if (< (cl-decf left) 0) (error "No card") (apply show args)))))
              (rmc-tests--ask (vconcat (make-vector (1+ shown) 'f9) [?n]) "Which?" rmc-tests--choices))
            (should (equal (car seen) (list nil full))))
        (define-key map [f9] nil)))))

(ert-deftest rmc-card-goes-though-its-prompt-cannot-refit ()
  "An error while the prompt takes its keys back leaves no card over them."
  (let ((map (current-global-map)))
    (define-key map [f9] (lambda () (interactive)
                           (cl-letf (((symbol-function 'romacs-complete--prompt-follow) (lambda (_) (error "No refit"))))
                             (should-error (rmc--hide-card (seq-find (lambda (b) (buffer-local-value 'rmc--card b)) (buffer-list)))))))
    (unwind-protect
        (should (equal (mapcar #'cddr (nth 2 (rmc-tests--ask-wide [?? f8 f9 f8 ?n] "Which?" rmc-tests--choices)))
                       '((("a  all   Every one of them\nn  none  Leave them as they are") "Which? |")
                         (nil "Which? |a all · n none · ? help"))))
      (define-key map [f9] nil))))

(ert-deftest rmc-dialog-answers-its-help-keys-unopened ()
  "A dialog whose help was not asked for at once explains itself too."
  (let ((use-dialog-box-override t) (help-char ?\C-h))
    (dolist (key '(?? ?\C-h))
      (pcase-let ((`(,answer ,_ (,asked ,helped) ,_) (rmc-tests--ask (vector 'f8 key 'f8 ?n) "Which?" rmc-tests--choices)))
        (should (eq (car answer) ?n))
        (should-not (nth 2 asked))
        (should (string-search "Every one of them" (car (nth 2 helped))))))))

(ert-deftest rmc-question-leaves-the-callers-string ()
  (let ((prompt (copy-sequence "Which?")))
    (rmc--question prompt rmc-tests--choices)
    (should (equal-including-properties prompt "Which?"))))

(ert-deftest rmc-question-names-no-help-key-it-answers-with ()
  "With `?' and `help-char' both choices, no key is left for the help."
  (let ((help-char ?\C-h) (rmc-tests--rows 2) (choices '((?? "what" "Does") (?\C-h "how" "Does") (?n "none" "Does"))))
    (should (equal (rmc-tests--plain (rmc--question "Which?" choices)) "Which?  ? what · C-h how · n none"))
    (let ((card (caar (mapcar (lambda (state) (nth 2 state)) (nth 2 (rmc-tests--ask [f8 ?n] "Which?" choices nil t))))))
      (should (string-suffix-p "1/3" card)))))

(ert-deftest rmc-blank-help-says-the-choices ()
  (dolist (help '("" " \n"))
    (should (string-search "Every one of them"
                           (caar (mapcar (lambda (state) (nth 2 state)) (nth 2 (rmc-tests--ask [?? f8 ?n] "Which?" rmc-tests--choices help))))))))

(defconst rmc-tests--disabled '((?n "no") (?y "yes") (?\s "only once") (?! "use and enable all")))

(ert-deftest rmc-toast-short-of-rows-has-every-key ()
  "The names go together, never a choice, and a refused key is said after them."
  (let ((bare "Use this command?  \nn · y · SPC · ! · ? help") (long "Lecture.org has changes. Close it now?")
        (read-char-choice-use-read-key t) (question (symbol-function 'romacs-layer-question)) asked)
    (cl-letf (((symbol-function 'romacs-layer--toast-area) (lambda () '(0 0 420 200 38)))
              ((symbol-function 'romacs-layer-question)
               (lambda (text) (when text (push (rmc-tests--plain text) asked)) (funcall question text))))
      (rmc-tests--ask [?? ?z ?n] "Use this command?" rmc-tests--disabled)
      (setq asked `(,(nth 1 asked) ,(car asked) ,(car (last asked))))
      (rmc-tests--ask [?z ?n] long rmc-tests--disabled))
    ;; By a card the question has no key of it, in no row more, each time in as many columns.
    (pcase-let ((`(,marked ,cut ,alone ,refused ,full) asked))
      (should (equal (mapcar #'string-trim-right (list full alone cut)) (list bare (string-remove-suffix " · ? help" bare) "Lecture.org has changes. Close it\nnow?  n · y · SPC · ! · ? help")))
      (should (string-match-p "\\`Use this command\\? +\nn · y · SPC · ! +[^ ]\\'" refused))
      (should (string-match-p "help +[^ ] *\\'" marked))
      (pcase-dolist (`(,one . ,other) `((,full . ,alone) (,full . ,refused) (,cut . ,marked)))
        (should (= (rmc--widest (split-string one "\n")) (rmc--widest (split-string other "\n")))))
      (should (= (length (split-string cut "\n")) (length (split-string marked "\n")))))))

(defconst rmc-tests--questions
  '(("Restore a revision?" ((?r "restore") (?v "view") (?c "cancel")))
    ("narrow-to-region is disabled. Use it?" ((?n "no") (?y "yes") (?\s "once") (?! "enable all")))
    ("File export.tar.gz is large (95 MiB), really open?" ((?y "yes") (?n "no") (?l "literally")))
    ("Continue connecting?" ((?a "always") (?s "session only") (?n "no") (?d "details"))))
  "Questions that are asked, with their choices.")

(ert-deftest rmc-choice-keeps-its-name ()
  "All the names are in one row, or none, and are each time their row fits.
Every key is said, a blank apart where no row fits them else, and no two rows
have choices.  The help's key has its own
name but where that would wrap them."
  (pcase-dolist (`(,prompt ,choices) rmc-tests--questions)
    (let* ((join (lambda (say) (mapconcat say choices " · ")))
           (names (funcall join (lambda (choice) (concat (key-description (vector (car choice))) " " (cadr choice)))))
           (keys (funcall join (lambda (choice) (key-description (vector (car choice)))))))
      (dolist (how '(full named keys))
        (cl-loop for columns from 20 to 160
                 for text = (rmc-tests--plain (rmc--question prompt choices (list columns 4) how)) for rows = (split-string text "\n")
                 for named = (seq-filter (lambda (row) (string-search names row)) rows)
                 for help = (if (eq how 'full) (length " · ?   ") 3)
                 do (should (<= (apply #'max (mapcar #'string-width rows)) columns))
                 for tight = (> (+ (string-width keys) (if (eq how 'full) (length " · ?  ") 2)) columns)
                 for said = (if tight (string-replace " · " " " keys) keys)
                 do (should (or named (seq-some (lambda (row) (string-search said row)) rows)))
                 do (should (or named (not (seq-some (lambda (choice) (string-search (concat " " (cadr choice)) (string-remove-prefix prompt text))) choices))))
                 when (and (not (eq how 'keys)) (<= (+ (string-width names) help) columns)) do (should named)
                 when (eq how 'full) do (should (string-match-p (if tight " \\? *\\'" "\\(?:· \\|\n\\)\\?\\(?: help\\)? *\\'") text))
                 when (and (eq how 'full) (<= (+ (string-width prompt) 2 (string-width names) help) columns))
                 do (should (length= rows 1))
                 when (and (eq how 'full) (<= (+ (string-width prompt) 2 (string-width names) help 5) columns))
                 do (should (string-search "? help" text)))))))

(ert-deftest rmc-question-says-what-its-page-does-not ()
  "On each page every choice is told, by the question or by the page: its name
too, where one row holds the names."
  (pcase-dolist (`(,prompt ,choices) rmc-tests--questions)
    (dolist (columns '(24 60 160))
      (cl-letf (((symbol-function 'romacs-popup-room) (lambda (_) (cons columns 30))))
        (dolist (rmc-tests--rows '(1 3 5 7))
          (pcase-dolist (`(,_ ,_ (,page . ,_) ,asked)
                         (nth 2 (rmc-tests--ask (vector ?? 'f8 ?? 'f8 ?? 'f8 (caar choices)) prompt
                                                (mapcar (lambda (choice) (append choice '("Does"))) choices) "1\n2\n3\n4\n5\n6\n7\n8\n9")))
            (let ((told (string-remove-prefix prompt (replace-regexp-in-string "[ |\n]+" " " asked))))
              ;; Told once: by the one or the other, and by the question as the pages turn.
              (ert-info ((format "%S rows of %S columns: %S over %S" rmc-tests--rows columns asked page))
                (should (eq (string-blank-p told) (and (seq-every-p (lambda (choice) (string-search (cadr choice) page)) choices)
                                                       (not (string-match-p "/[0-9]+ · " page)) 0))))
              (dolist (choice choices)
                (should (or (string-blank-p told)
                            (string-search (concat (key-description (vector (car choice))) (if (>= columns 60) (concat " " (cadr choice)) "")) told)))))))))))

(ert-deftest rmc-refused-key-is-explained-on-its-card ()
  "Where the keys leave no room for the words, the card's last row ends in the
mark and them, in one piece, until the help turns."
  (let ((map (current-global-map)) said)
    (define-key map [f9] (lambda () (interactive)
                           (let ((card (seq-find (lambda (b) (buffer-local-value 'rmc--card b)) (buffer-list))))
                             (push (list (rmc-tests--plain (rmc-tests--shown))
                                         (with-current-buffer card
                                           (mapconcat (lambda (over) (or (overlay-get over 'after-string) "")) (overlays-in (point-min) (point-max)))))
                                   said))))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-popup-room) (lambda (_) '(28 . 30))))
          (let ((rmc-tests--rows 2))
            (rmc-tests--ask [?? f9 ?z f9 ?z f9 ?? f9 ?n] "Which?" '((?a "all") (?n "none")) "1\n2\n3")))
      (define-key map [f9] nil))
    (let ((full "Which? |a all · n none") (refusal (concat " " (romacs-icon 'agent-failed) " not a choice")))
      (should (equal (reverse said) `((,full "") (,full ,refusal) (,full ,refusal) (,full "")))))))

;; Red when a card's foot too short for the words cuts them, or an older refusal
;; stays there, or is back after another question.
(ert-deftest rmc-refusal-is-said-once-and-whole ()
  (let ((map (current-global-map)) (rmc-tests--card-columns 60) said)
    (define-key map [f9] (lambda () (interactive)
                           (let ((card (seq-find (lambda (b) (buffer-local-value 'rmc--card b)) (buffer-list))))
                             (push (cons (rmc-tests--plain (rmc-tests--shown))
                                         (with-current-buffer card
                                           (mapconcat (lambda (over) (or (overlay-get over 'after-string) "")) (overlays-in (point-min) (point-max)))))
                                   said))))
    (define-key map [f10] (lambda () (interactive) (setq rmc-tests--card-columns 27)))
    (define-key map [f11] (lambda () (interactive) (insert "draft")))
    (define-key map [f12] (lambda () (interactive) (delete-minibuffer-contents)))
    (define-key map [f5] (lambda () (interactive) (let ((read-char-choice-use-read-key t)) (read-multiple-choice "Sure?" '((?y "yes")))))) ; Its card is put away meanwhile.
    (unwind-protect
        (cl-flet ((ask (columns keys)
                    (setq said nil)
                    (cl-letf (((symbol-function 'romacs-popup-room) (lambda (_) (cons columns 30))))
                      (let ((rmc-tests--rows 2)) (rmc-tests--ask keys "Which?" '((?a "all") (?n "none")) "1\n2\n3")))
                    (reverse said)))
          (pcase-let ((`((,wide . ,foot) (,back . ,cleared) (,narrow . ,none)) (ask 28 [?? ?z f9 f5 ?y f9 f10 ?z f9 ?n])))
            (should-not (string-search "\u2717" wide)) (should (string-search "not a choice" foot))
            (should (equal back wide)) (should (equal cleared ""))
            (should (equal narrow (concat wide " " (romacs-icon 'agent-failed)))) (should (equal none "")))
          (setq rmc-tests--card-columns 60)
          (pcase-let ((`((,_ . ,foot) (,alone . ,none)) (ask 41 [?? f11 ?z f9 f12 ?z f9 ?n])))
            (should (string-search "not a choice" foot))
            (should (string-suffix-p "not a choice" alone)) (should (equal none ""))))
      (dolist (key '([f5] [f9] [f10] [f11] [f12])) (define-key map key nil)))))

(ert-deftest rmc-card-page-ends-between-choices ()
  "A choice and what it does are on one page, and no row is left out."
  (let* ((choices '((?n "no" "Leave it disabled") (?y "yes" "Enable it, and never ask again whatever happens")
                    (?\s "once" "Use it this once, and leave it disabled") (?! "enable all" "Use it, and enable all for this session")))
         (heads '("n " "y " "SPC" "! ")))
    (cl-loop for columns from 36 to 60
             for rows = (rmc--card-rows (rmc--choice-lines choices columns) columns)
             do (dolist (most '(4 5 6))
                  (let ((pages (rmc--card-pages rows most)))
                    (should (equal (apply #'append pages) rows))
                    (dolist (page pages)
                      (should (<= (length page) most))
                      (should (seq-some (lambda (head) (string-prefix-p head (car page))) heads))))))
    ;; One longer than a page goes on over its end.
    (let ((rows (rmc--card-rows (rmc--choice-lines (list (nth 1 choices)) 24) 24)))
      (should (equal (apply #'append (rmc--card-pages rows 2)) rows)))))

(ert-deftest rmc-question-too-long-gives-up-its-middle ()
  "Every key stands after a question no room holds, in a toast and in the
minibuffer, also after a refused key, and the help says it whole."
  (let* ((name "project-archive-2026-12-30-daily-database-export.tar.gz")
         (question (symbol-function 'romacs-layer-question)) asked toast)
    (cl-flet ((ask (typed) (nth 2 (rmc-tests--ask typed "Outer?" rmc-tests--choices)))
              (cut-p (text &optional card)
                (and (if card (string-search "literally" card) (string-search "y · n · l" text))
                     (string-prefix-p "File project-archive" text) (string-search "…" text)
                     (string-search "really open?" text))))
      (cl-letf (((symbol-function 'romacs-popup-room) (lambda (_) '(40 . 30)))
                ((symbol-function 'romacs-layer--toast-area) (lambda () '(0 0 420 68 38)))
                ((symbol-function 'sit-for) #'ignore)
                ((symbol-function 'romacs-layer-question)
                 (lambda (text) (when text (push (rmc-tests--plain text) asked)) (funcall question text))))
        (define-key (current-global-map) [f9]
                    (lambda () (interactive)
                      (let ((read-char-choice-use-read-key toast)) (files--ask-user-about-large-file 100000000 "open" name t))))
        (unwind-protect
            (let ((max-mini-window-height 2))
              (let ((states (ask [f9 f8 ?? f8 ?z f8 ?n ?a])))
                (dolist (state states)
                  (should (cut-p (nth 3 state) (car (nth 2 state)))))
                ;; The card's rows break inside the name.
                (should (string-search (concat "File" name "islarge") (replace-regexp-in-string "[ \n]" "" (car (nth 2 (nth 1 states)))))))
              (setq toast t)
              (ask [f9 ?? ?z ?n ?a])
              (should asked)
              (should (cut-p (car (last asked))))
              (dolist (text asked)
                ;; From the help on its card has the keys.
                (should (cut-p text "literally"))
                (should (rmc--fits-p text 38 2))))
          (define-key (current-global-map) [f9] nil))))))

(ert-deftest rmc-prompt-short-of-rows-has-every-key ()
  "A minibuffer that cannot hold the names has all the keys, also by a card."
  (pcase-dolist (`(,max-mini-window-height ,said ,by-card)
                 '((2 "Use this command? |\nn · y · SPC · ! · ? help" "Use this command? |n · y · SPC · !")
                   (4 "Use this command? |\nn · y · SPC · ! · ? help" "Use this command? |n · y · SPC · !")))
    (cl-letf (((symbol-function 'romacs-popup-room) (lambda (_) '(40 . 30))))
      (let ((rmc-tests--rows 2))
        (should (equal (mapcar (lambda (state) (nth 3 state))
                               (nth 2 (rmc-tests--ask [f8 ?? f8 ?n] "Use this command?" rmc-tests--disabled)))
                       (list said by-card)))))))

(ert-deftest rmc-question-follows-its-room-and-font ()
  "Every key stands in a frame made narrow and in larger text, with a card or
without, and in a wide one again the names are back."
  (let* ((map (current-global-map)) (columns 80) (max-mini-window-height 2)
         (font (lambda () (if face-remapping-alist 2 1)))
         (room (lambda (new) (lambda ()
                               (interactive)
                               (setq columns new)
                               (run-hook-with-args 'window-size-change-functions (romacs-chrome-root-frame))
                               (sleep-for 0.01))))
         (named "narrow-to-region is disabled. Use it? |\nn no · y yes · SPC only once · ! use and enable all")
         (bare "narrow-to-region is disabled. Use\nit? |n · y · SPC · ! · ? help"))
    (define-key map [f9] (funcall room 40))
    (define-key map [f10] (funcall room 80))
    (define-key map [f11] (lambda () (interactive) (text-scale-set 2)))
    (define-key map [f12] (lambda () (interactive) (text-scale-set 0)))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-popup-room) (lambda (_) (cons columns 30)))
                  ((symbol-function 'default-font-width) font)
                  ;; Rows stay, for the columns are what is asked about.
                  ((symbol-function 'default-font-height) (lambda () 1)))
          (dolist (keys '([f8 f9 f8 f10 f8 ?n] [f8 f11 f8 f12 f8 ?n]
                          ;; The card has one page of two.
                          [?? f8 f9 f8 f10 f8 ?n] [?? f8 f11 f8 f12 f8 ?n]))
            (let ((rmc-tests--rows (if (eq (aref keys 0) ??) 2 100)))
              (setq columns 80)
              (when (eq (aref keys 0) ??)
                (setq named "narrow-to-region is disabled. Use it? |\nn no · y yes · SPC only once · ! use and enable all"
                      bare "narrow-to-region is disabled. Use\nit? |n · y · SPC · !"))
              (should (equal (mapcar (lambda (state) (nth 3 state))
                                     (nth 2 (rmc-tests--ask keys "narrow-to-region is disabled. Use it?" rmc-tests--disabled
                                                            (and (eq (aref keys 0) ??) "1\n2\n3"))))
                             (list named bare named))))))
      (dolist (key '([f9] [f10] [f11] [f12])) (define-key map key nil)))))

(ert-deftest rmc-prose-fills-the-card-as-wide-as-it-is ()
  "Its other rows and the question say how wide; lines of the caller's stay."
  (let ((help (disabled-command--prose "One two three\nfour five.\n  kept as\n  it is\nsix\nseven\n\neight")))
    (should (equal (mapcar #'substring-no-properties (rmc--help-rows (cons nil (cons nil help)) 12 80))
                   '("One two" "three four" "five." "  kept as" "  it is" "six seven" "" "eight")))
    (should (equal (car (rmc--help-rows (cons nil (cons nil (concat help "\n" (make-string 30 ?x)))) 12 80)) "One two three four five."))))

(ert-deftest rmc-question-is-asked-again-after-a-recursive-edit ()
  "What was asked there and how that ended leave its toast and its help."
  (let ((map (current-global-map)) (read-char-choice-use-read-key t) (toast (symbol-function 'romacs-layer-toast)) said)
    (define-key map [f9] (lambda () (interactive) (read-multiple-choice "Inner?" '((?i "in")))))
    ;; As isearch and `perform-replace' do when they end.
    (define-key map [f10] (lambda () (interactive) (romacs-layer-question "Search") (romacs-layer-question nil)))
    (define-key map [f11] (lambda () (interactive) (let ((read-char-choice-use-read-key t)) (read-multiple-choice "Outer?" rmc-tests--choices))))
    (define-key map [f12] (lambda () (interactive) (condition-case nil (read-multiple-choice "Inner?" '((?i "in"))) (quit nil))))
    (unwind-protect
        (dolist (inner '([f9 ?i] [f10] [f9 ?? ?i f10] [f12 ?\C-g]))
          (setq said nil)
          (cl-letf (((symbol-function 'romacs-layer-toast)
                     (lambda (text &rest args) (push (list (rmc-tests--plain text) (equal text romacs-layer--question)) said) (apply toast text args))))
            (let ((read-char-choice-use-read-key nil))
              (rmc-tests--ask (vconcat [f11 ?\C-r] inner [?\C-\M-c ?? ?n ?a]) "First?" rmc-tests--choices)))
          (should (equal (car said) '("Outer?                           " t)))
          (should-not romacs-layer--question))
      (dolist (key '([f9] [f10] [f11] [f12])) (define-key map key nil)))))

(ert-deftest rmc-question-in-a-toast-says-less-by-its-card ()
  "As in the minibuffer, in the size it had."
  (let ((read-char-choice-use-read-key t) (question (symbol-function 'romacs-layer-question)) (rmc-tests--rows 3) asked)
    (cl-letf (((symbol-function 'romacs-layer-question) (lambda (text) (when text (push text asked)) (funcall question text))))
      (rmc-tests--ask [?? ?? ?n] "Which?" rmc-tests--choices "1\n2\n3"))
    (setq asked (mapcar #'rmc-tests--plain (nreverse asked)))
    (should (equal (string-trim-right (car asked)) "Which?  a all · n none · ? help"))
    (should (equal (string-trim-right (car (last asked))) "Which?  a all · n none"))
    (should (= (length (seq-uniq (mapcar #'length asked))) 1))))

(ert-deftest rmc-card-ends-where-its-toast-does ()
  "Wider than the toast, it grows to the left."
  (cl-letf (((symbol-function 'romacs-popup-room) (lambda (_) '(80 . 30)))
            ((symbol-function 'frame-native-width) (lambda (&rest _) 520))
            ((symbol-function 'rmc--askers) (lambda (_) '(toast)))
            ((symbol-function 'rmc--boxes) (lambda (_) '((470 0 500 1)))))
    (pcase-let ((`(,_ ,left ,width . ,_) (rmc--card-plan `(nil nil . ,(make-string 60 ?x)))))
      (should (> width 60))
      (should (= (+ left width) 500)))))

(ert-deftest rmc-disabled-command-says-what-it-does ()
  "After the keys typed and why it is disabled.  The question has the answers."
  (let ((map (current-global-map)) card asked)
    (define-key map [f9] (lambda () (interactive)
                           (disabled-command-function 'narrow-to-region)))
    (define-key map [f10] (lambda () (interactive)
                            (setq card (car (rmc-tests--cards)) asked (rmc-tests--plain (rmc-tests--shown)))))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-popup-room) (lambda (_) '(80 . 30))))
          (rmc-tests--ask [f9 f10 ?n ?a] "Outer?" rmc-tests--choices))
      (define-key map [f9] nil) (define-key map [f10] nil))
    (should (equal asked "narrow-to-region is disabled. Use it? |\nn no · y always · SPC once · ! enable all this session"))
    (should (string-prefix-p "Itisdisabledbecauseitoftenconfusesnewusers." (string-replace "\n" "" card)))
    (should (string-prefix-p "You typed C-x n n. It is disabled because it often confuses new users.\n\nRestrict editing"
                             (disabled-command--help 'narrow-to-region [?\C-x ?n ?n])))
    (should (string-prefix-p "It is" (disabled-command--help 'narrow-to-region [?\C-f])))))

(ert-deftest rmc-cursor-stands-by-the-question-in-every-form ()
  "Whatever a card leaves to say, a key refused or not, and where the question is
cut: what follows it moves nothing."
  (dolist (prompt '("Which?" "narrow-to-region is disabled. Use it?" "File project-archive-2026-12-30-daily-export.tar.gz is large, open?"))
    (cl-loop for columns from 20 to 90 by 10
             do (dolist (rows '(2 5))
                  (let ((before (lambda (how refused)
                                  (let ((said (rmc--refuse (rmc--question prompt rmc-tests--disabled (list columns rows) how) refused)))
                                    (substring-no-properties said 0 (rmc--cursor said))))))
                    (should (string-suffix-p " " (funcall before 'full nil)))
                    (dolist (how '(full named keys alone))
                      (should (equal (funcall before how nil) (funcall before 'full nil)))
                      (should (equal (funcall before how t) (funcall before 'full nil)))))))))

;; Red when a row too narrow for a character, or for a key, is laid out for ever or fails.
(ert-deftest rmc-question-is-laid-out-in-any-room ()
  (dolist (prompt '("日本" "ab 日本語 c" "file?" "x"))
    (dolist (how '(full named keys alone))
      (cl-loop for columns from 1 to 12
               do (dolist (rows '(1 2 3))
                    (should (rmc--cursor (rmc--refuse (rmc--question prompt '((?y "yes") (?\s "once")) (list columns rows) how) t))))))))

(ert-deftest rmc-help-goes-with-a-key-read-at-once ()
  "With `read-char-choice-use-read-key' too, a quit takes the help away."
  (let ((read-char-choice-use-read-key t) (show (symbol-function 'romacs-popup-show)) shown)
    (dolist (end '((?n . (?n "none" "Leave them as they are")) (?\C-g . quit) (?\e . quit)))
      (setq shown nil)
      (cl-letf (((symbol-function 'romacs-popup-show)
                 (lambda (&rest args) (apply show args) (push (rmc-tests--cards) shown))))
        (pcase-let ((`(,answer ,before ,_ ,after) (rmc-tests--ask (vector ?? (car end)) "Which?" rmc-tests--choices)))
          (should (string-search "Every one of them" (caar shown)))
          (should (equal answer (cdr end)))
          (should (equal after before))
          (should-not (get-buffer "*Multiple Choice Help*")))))))

(ert-deftest rmc-escape-can-answer-and-control-g-cannot ()
  (dolist (read-char-choice-use-read-key '(nil t))
    (should (equal (car (rmc-tests--ask [escape] "Which?" '((?\e "leave") (?n "none")))) '(?\e "leave")))
    (should (eq (car (rmc-tests--ask [?\C-g] "Which?" '((?\C-g "bell") (?n "none")))) 'quit))))

(ert-deftest rmc-help-belongs-to-its-question ()
  "A question within another, a buffer of the help's name and a buffer
killed by hand leave each other's help alone."
  (let ((mine (get-buffer-create "*Rmc Help*")) inner)
    (unwind-protect
        (let ((map (current-global-map)))
          (define-key map [f9] (lambda () (interactive)
                                 (setq inner (read-multiple-choice "Inner?" '((?i "inside" "Within") (?x "other")) nil "*Rmc Help*"))))
          (define-key map [f10] (lambda () (interactive)
                                  (mapc #'kill-buffer (seq-filter (lambda (b) (buffer-local-value 'rmc--card b)) (buffer-list)))))
          (with-current-buffer mine (insert "kept"))
          (pcase-let ((`(,answer ,_ (,outer ,within ,back ,again) ,_)
                       (rmc-tests--ask [f8 f9 f8 ?i f8 f10 ?\C-h f8 ?a] "Outer?" rmc-tests--choices nil "*Rmc Help*")))
            (should (equal (car answer) ?a))
            (should (equal (car inner) ?i))
            (should (string-search "Every one" (car (nth 2 outer))))
            (should (equal (length (nth 2 within)) 1))
            (should (string-search "inside" (car (nth 2 within))))
            (should (equal (nth 2 back) (nth 2 outer)))
            (should (equal (nth 2 again) (nth 2 outer))))
          (should (equal (with-current-buffer mine (buffer-string)) "kept")))
      (define-key (current-global-map) [f9] nil)
      (define-key (current-global-map) [f10] nil)
      (kill-buffer mine))))

(ert-deftest rmc-card-belongs-to-the-question-asked-last ()
  "What asks over a card, by a key or in a prompt, has the screen to itself.
The card is back as its own question is read on, however the other ended."
  (let* ((map (current-global-map)) (latin (symbol-function 'romacs-key-or-latin)) (use-short-answers nil) asker inside seen
         (note (lambda () (push (cons inside (and (seq-some (lambda (text) (string-search "Every one of them" text)) (rmc-tests--cards)) t)) seen))))
    (define-key map [f10] (lambda () (interactive) (funcall note)))
    (define-key map [f9] (lambda () (interactive)
                           (pcase-let ((`(,by-key ,_ . ,call) asker))
                             (let ((read-char-choice-use-read-key by-key) (y-or-n-p-use-read-key by-key) (noninteractive nil))
                               (setq inside t)
                               (condition-case nil (apply call) (quit nil))
                               (setq inside nil)))))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-key-or-latin) (lambda (&rest args) (funcall note) (apply latin args))))
          (pcase-dolist (`(,by-key ,before ,after) '((nil [f10] [f10 ?a]) (t [?\C-r] [?\C-\M-c ?a])))
            (dolist (one '((t [?n] read-multiple-choice "Kill?" ((?y "yes") (?n "no")))
                           (t [?n] y-or-n-p "Sure?")
                           (t [?n] map-y-or-n-p "Take %s?" ignore (one))
                           (nil [f10 ?n] read-multiple-choice "Kill?" ((?y "yes") (?n "no")))
                           (nil [f10 ?n] y-or-n-p "Sure?")
                           (nil [f10 ?n ?o ?\r] yes-or-no-p "Sure?")
                           (nil [f10 ?n ?\r] completing-read "Name: " ("n"))))
              (dolist (keys (list (nth 1 one) (if (car one) [?\C-g] [f10 ?\C-g])))
                (setq asker one seen nil)
                (let ((read-char-choice-use-read-key by-key))
                  (rmc-tests--ask (vconcat [??] before [f9] keys after) "Which?" rmc-tests--choices))
                (ert-info ((format "%S by key: %S, over one by key: %S" (nth 2 one) keys by-key))
                  (should (equal (seq-uniq (seq-filter #'car seen)) '((t))))
                  (should (equal (car seen) '(nil . t)))
                  (should-not rmc--asking))))))
      (define-key map [f9] nil)
      (define-key map [f10] nil))))

(ert-deftest rmc-question-read-at-once-shows-over-a-prompt ()
  "Asked while a prompt is open, a question shows until its key comes."
  (let ((map (current-global-map)) (show (symbol-function 'romacs-popup-show)) shown inner)
    (cl-flet ((texts () (mapcar (lambda (layer) (with-current-buffer (plist-get layer :buffer) (buffer-string))) (romacs-layers))))
      (define-key map [f9] (lambda () (interactive)
                             (let ((read-char-choice-use-read-key t))
                               (setq inner (condition-case nil (read-multiple-choice "Inner?" rmc-tests--choices) (quit 'quit))))))
      (unwind-protect
          (cl-letf (((symbol-function 'romacs-popup-show) (lambda (&rest args) (apply show args) (push (texts) shown))))
            (dolist (end `((?n . ,(cadr rmc-tests--choices)) (?\C-g . quit)))
              (setq shown nil)
              (pcase-let ((`(,answer ,_ (,back) ,_) (rmc-tests--ask (vector 'f9 ?? ?x (car end) 'f8 ?a) "Outer?" rmc-tests--choices)))
                (should (equal inner (cdr end)))
                (should (eq (car answer) ?a))
                (should-not (nth 2 back)))
              (should (length= shown 1))
              (dolist (texts shown)
                (should (= (seq-count (lambda (text) (string-search "Inner?" text)) texts) 1)))
              (should-not (texts))))
        (define-key map [f9] nil)))))

(ert-deftest rmc-card-hangs-from-under-its-question ()
  "No text shows between the two: the question is over the card's edge."
  (let ((map (current-global-map)) (raise (symbol-function 'raise-frame)) (show (symbol-function 'romacs-popup-show)) events)
    (define-key map [f9] (lambda () (interactive)
                           (let ((read-char-choice-use-read-key t)) (read-multiple-choice "Inner?" rmc-tests--choices))))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-popup-show)
                   (lambda (&rest args)
                     (push (cons 'card (< (cdr (plist-get (cddr args) :anchor))
                                          (nth 3 (car (rmc--boxes (romacs-chrome-root-frame))))))
                           events)
                     (apply show args)))
                  ((symbol-function 'raise-frame)
                   (lambda (&optional frame)
                     (push (cons 'raised (eq frame (car (rmc--askers (romacs-chrome-root-frame))))) events)
                     (funcall raise frame))))
          (rmc-tests--ask [f9 ?? ?n ?a] "Outer?" rmc-tests--choices))
      (define-key map [f9] nil))
    ;; Above it, then the question above that.
    (should (equal (seq-drop-while (lambda (event) (not (eq (car event) 'card))) (reverse events))
                   '((card . t) (raised . t))))))

(ert-deftest rmc-card-covers-a-waiting-prompt-but-no-question ()
  "The card's side and rows, 25 pixels each with 24 round them."
  (pcase-dolist (`(,top ,bottom ,prompt ,floor ,rows ,place)
                 '((121 191 nil 690 2 (t 18 . 191))
                   (121 191 (15 68 635 113) 690 40 (t 18 . 191))
                   ;; No side has all rows clear of the prompt: over it, where there is more room.
                   (121 191 (15 68 635 113) 230 9 (nil 2 . 121))
                   (121 166 (15 68 635 113) 230 2 (nil 2 . 121))
                   (55 100 (15 120 635 165) 230 9 (t 4 . 100))
                   ;; The prompt is below the question: below both.
                   (55 100 (390 104 1010 149) 690 3 (t 20 . 149))
                   ;; Above the question where that is clear of it, or has all there is.
                   (250 320 (15 68 635 113) 330 4 (nil 4 . 250))
                   (250 320 (15 68 635 113) 330 9 (nil 7 . 250))
                   (250 320 nil 330 9 (nil 7 . 250))
                   ;; Too low a frame for two rows, then for one but over the header, then for any.
                   (55 125 nil 192 9 (t 1 . 125))
                   (55 125 nil 160 9 (nil 1 . 55))
                   (35 105 nil 140 9 nil)))
    (should (equal (rmc--card-place (list 200 top 624 bottom) prompt (cons 43 floor) 24 25 rows) place)))
  ;; Part of a row more is no reason to go over the header.
  (dolist (floor '(156 164))
    (should (pcase (rmc--card-place '(514 54 934 99) nil (cons 42 floor) 30 25.0 6) (`(t ,most . 99) (<= 1 most 2)))))
  ;; But it can be what a row higher than a line needs.
  (should (pcase (rmc--card-place '(514 150 934 220) nil '(42 . 328) 30 25.0 4.64) (`(nil ,most . 150) (> most 3.5)))))

(ert-deftest rmc-help-that-cannot-show-leaves-nothing ()
  "The question is still answered, and no buffer or hook stays."
  (let ((hooks (lambda () (list (length (buffer-list)) window-size-change-functions minibuffer-setup-hook
                                (bound-and-true-p romacs-echo-area-functions))))
        before)
    (rmc-tests--ask [?n] "Which?" rmc-tests--choices)
    (setq before (funcall hooks))
    (dolist (read-char-choice-use-read-key '(nil t))
      (cl-letf (((symbol-function 'romacs-popup-show) (lambda (&rest _) (error "No card"))))
        (ignore-errors (rmc-tests--ask [?? ?n] "Which?" rmc-tests--choices)))
      (should (equal (funcall hooks) before)))))

;; Red when a question calls what only a display has loaded; this file loads it too.
(ert-deftest rmc-asks-in-a-batch-run-of-its-own ()
  "The help, a key that is no choice and an answer, with nothing else loaded."
  (with-temp-buffer
    (let ((form '(let ((read-char-choice-use-read-key t) (unread-command-events (list ?? ?z ?n)))
                   (message "Answer %s" (cadr (read-multiple-choice "Which?" '((?y "yes" "Do it") (?n "no")) "More"))))))
      (should (eql 0 (call-process (expand-file-name invocation-name invocation-directory) nil t nil
                                   "--batch" "-Q" "--eval" (prin1-to-string form))))
      (should (string-search "Answer no" (buffer-string))))))

;; Red when fitting tries one column at a time: over a second for 400 lines.
(ert-deftest rmc-long-question-is-fitted-in-few-tries ()
  (let ((tries 0) (lay (symbol-function 'rmc--lay-out)))
    (cl-letf (((symbol-function 'rmc--lay-out) (lambda (&rest args) (cl-incf tries) (apply lay args))))
      (let ((said (rmc--question (apply #'concat (make-list 400 "ab\n")) rmc-tests--choices '(80 8))))
        (should (<= (length (split-string said "\n")) 8))
        (should (< tries 30))))))

;; Red when a question that leaves no column to itself hides its keys, or the
;; search for its width stops at the first that does not fit.
(ert-deftest rmc-question-gives-up-no-more-than-it-must ()
  (let ((large "File long-file-name-full-of-dashes-0123456789.json is large (50M), really open?") (three '((?y "yes") (?n "no") (?l "literally"))))
    (let ((tiny (rmc--question large three '(17 1))))
      (should (rmc--fits-p tiny 17 1))
      (dolist (key '("y" "n" "l")) (should (string-search key tiny))))
    (dolist (columns '(24 25 26 27 28))
      (let* ((said (car (split-string (rmc--question large three (list columns 3)) " \\? "))) (best 0))
        (dotimes (width (string-width large))
          (cl-letf (((symbol-function 'rmc--most) (lambda (&rest _) width)))
            (when (rmc--fits-p (rmc--question large three (list columns 3)) columns 3) (setq best width))))
        (should (equal said (cl-letf (((symbol-function 'rmc--most) (lambda (&rest _) best)))
                              (car (split-string (rmc--question large three (list columns 3)) " \\? ")))))))))

;; Red when the gap before the mark takes the row's last column from it.
(ert-deftest rmc-refusal-mark-has-a-column-beside-any-draft ()
  (let ((question (rmc--question "Which?" rmc-tests--choices '(59 2) 'alone)))
    (dolist (case '((40 . t) (49 . t) (50 . nil) (51 . nil) (70 . nil)))
      (let ((said (rmc--refuse question t (make-string (car case) ?x) 59)))
        (should (string-suffix-p (romacs-icon 'agent-failed) said))
        (should (eq (and (text-property-any 0 (length said) 'rmc-gap t said) t) (cdr case)))))))

;; Red when the redraw after a refusal, which can take a row, forgets it.
(ert-deftest rmc-refusal-stays-when-the-room-changes ()
  (let ((map (current-global-map)) said)
    (define-key map [f9] (lambda () (interactive) (run-hooks 'text-scale-mode-hook)
                           (push (and (string-search (romacs-icon 'agent-failed) (rmc-tests--shown)) t) said)))
    (unwind-protect
        (cl-letf (((symbol-function 'romacs-popup-room) (lambda (_) '(28 . 30))))
          (rmc-tests--ask [?z f9 ?? f9 ?z f9 ?n] "Which?" '((?a "all") (?n "none")) "1\n2"))
      (define-key map [f9] nil))
    (should (equal (reverse said) '(t nil t)))))

;; Red when a refused question's redraw takes the screen from one asked over it, or its card is back before it.
(ert-deftest rmc-refused-question-leaves-the-screen-to-the-next ()
  (let ((read-char-choice-use-read-key t) (map (current-global-map)) (question (symbol-function 'romacs-layer-question))
        (draw (symbol-function 'rmc--draw-card)) (name (lambda () (car (split-string (or romacs-layer--question "none") "[ ?]")))) shown drawn)
    (define-key map [f9] (lambda () (interactive) (read-multiple-choice "Inner?" rmc-tests--choices)))
    (cl-letf (((symbol-function 'rmc--draw-card) (lambda (buffer) (push (funcall name) drawn) (funcall draw buffer)))
              ((symbol-function 'romacs-layer-question)
               (lambda (text)
                 (funcall question text)
                 (when (and text (not shown) (string-prefix-p "Inner?" text))
                   (setq shown "" shown (progn (run-hooks 'text-scale-mode-hook) (funcall name)))))))
      (should (equal (caar (rmc-tests--ask [?? ?z ?\C-r f9 ?a ?\C-\M-c ?n] "Which?" rmc-tests--choices)) ?n)))
    (define-key map [f9] nil)
    (should (equal shown "Inner"))
    (should (equal drawn '("Which" "Which")))))

(ert-deftest rmc-return-is-no-answer ()
  "Where nothing takes nil for an answer, Return and \\`C-j' are refused."
  (dolist (key '(?\r ?\n)) (should (equal (caar (rmc-tests--ask (vector key ?n) "Kill it?" '((?y "yes") (?n "no")))) ?n)))
  (should (equal (caar (rmc-tests--ask [?\r] "Kill it?" '((?\r "yes") (?n "no")))) ?\r)))

(provide 'rmc-tests)
;;; rmc-tests.el ends here
