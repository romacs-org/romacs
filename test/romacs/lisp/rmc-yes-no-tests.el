;;; rmc-yes-no-tests.el --- `y-or-n-p' as a question like the others  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; What it shows, in the minibuffer and in the toast it has by key, and that a
;; key it shows answers it.

;;; Code:

(require 'ert)
(require 'rmc-test-ask)

(defun rmc-yes-no-tests--minibuffer (keys)
  "Type KEYS at a yes-or-no question: (ANSWER SHOWN …), SHOWN at each <f8>.
A bar is the text cursor, and the blanks at the end are left out."
  (let* ((rmc-tests--asker #'y-or-n-p) (noninteractive nil) (rmc-tests--rows 60) (help-char ?\C-h)
         (said (rmc-tests--ask-wide keys "Take it?")))
    (cons (car said) (mapcar (lambda (state) (string-trim-right (nth 3 state))) (nth 2 said)))))

(defun rmc-yes-no-tests--by-key (keys &optional columns prompt)
  "Type KEYS at a yes-or-no question by key, over a minibuffer, as those there.
Its toast has two rows of COLUMNS and it asks PROMPT, if not nil."
  (let ((map (current-global-map)) (read (symbol-function 'read-key)) (y-or-n-p-use-read-key t) (noninteractive nil)
        (rmc-tests--asker #'read-string) (rmc-tests--rows 60) (help-char ?\C-h) said answer)
    (define-key map [f9] (lambda () (interactive) (setq answer (y-or-n-p (or prompt "Take it?")))))
    (unwind-protect
        (cl-letf (((symbol-function 'ding) #'ignore)
                  ((symbol-function 'romacs-layer--toast-area) (lambda () `(0 0 420 68 ,(or columns 60))))
                  ((symbol-function 'read-key)
                   (lambda (&rest args)
                     (push (string-trim-right (rmc-tests--plain (nth 1 (car romacs-layer--toasts)))) said)
                     (apply read args))))
          (rmc-tests--ask (vconcat [f9] keys [?\r]) "Name?"))
      (define-key map [f9] nil))
    (cons answer (nreverse said))))

;; Red when the question people meet most says its keys in words of its own.
(ert-deftest rmc-yes-no-shows-its-choices-as-every-question ()
  (should (equal (rmc-yes-no-tests--minibuffer [f8 ?n]) '(nil "Take it? |y yes · n no")))
  (should (equal (rmc-yes-no-tests--by-key [?n]) '(nil "Take it?  y yes · n no")))
  ;; The key of the help only where that has some.
  (let ((help-form "Within"))
    (should (equal (rmc-yes-no-tests--minibuffer [f8 ?y]) '(t "Take it? |y yes · n no · C-h help")))
    (should (equal (rmc-yes-no-tests--by-key [?y]) '(t "Take it?  y yes · n no · C-h help")))))

;; Red when the key that leaves a recursive edit ends a question with no answer: callers fail on that,
;; or take it for one.
(ert-deftest rmc-question-is-not-left-without-an-answer ()
  (let ((noninteractive nil) (rmc-tests--rows 60) (inner nil) (used nil))
    (cl-letf (((symbol-function 'discard-input) #'ignore) ((symbol-function 'ding) #'ignore) ((symbol-function 'sit-for) #'ignore)
              ((symbol-function 'rmc-yes-no-tests--command) (lambda () (interactive) (setq used t))))
      (pcase-dolist (`(,answer ,key . ,question)
                     `((t ?y y-or-n-p "Take it?")
                       ((?y "yes") ?y read-multiple-choice "Take it?" ((?y "yes") (?n "no")))
                       (?y ?y read-char-choice "Take it (y/n)? " (?y ?n))
                       (yes ?y x-popup-dialog t ("Take it?" ("Yes" . yes) ("No" . no)))
                       (nil ?n disabled-command-function rmc-yes-no-tests--command [?x])))
        (let ((rmc-tests--asker (car question)))
          (ert-info ((format "%s" (car question)))
            (should (equal (car (apply #'rmc-tests--ask-wide (vector ?\C-\M-c key) (cdr question))) answer))
            (should (eq (car (apply #'rmc-tests--ask-wide [?\C-\M-c ?\C-\]] (cdr question))) 'quit)))))
      (should-not used)
      ;; An edit begun in the question is left, and that alone.
      (let ((rmc-tests--asker #'read-multiple-choice)
            (minibuffer-setup-hook (list (lambda () (local-set-key [f9] (lambda () (interactive) (recursive-edit) (setq inner t)))))))
        (should (equal (car (rmc-tests--ask-wide [f9 ?\C-\M-c ?\C-\M-c ?y] "Take it?" '((?y "yes") (?n "no")))) '(?y "yes")))
        (should inner)))))

;; Red when a key that answered no longer does, or one shown does not.
(ert-deftest rmc-yes-no-answers-by-the-keys-of-query-replace ()
  (dolist (ask '(rmc-yes-no-tests--minibuffer rmc-yes-no-tests--by-key))
    (pcase-dolist (`(,key . ,answer) '((?y . t) (?Y . t) (?\s . t) (?n) (?N) (?\d)))
      (should (eq (car (funcall ask (vector key))) answer)))
    (let ((query-replace-map (copy-keymap query-replace-map)))
      (define-key query-replace-map "y" 'skip)
      (define-key query-replace-map "n" nil)
      (define-key query-replace-map " " nil)
      (define-key query-replace-map "Y" nil)
      (define-key query-replace-map "j" 'act)
      (pcase-let ((`(,answer ,shown . ,_) (funcall ask (if (eq ask 'rmc-yes-no-tests--minibuffer) [f8 ?j] [?j]))))
        (should answer)
        (should (string-match-p "\\`Take it\\?[ |]+j yes · \\(?:y\\|N\\|DEL\\) no\\'" shown))))))

;; Red when a refused key is a mark alone though its words have room.
(ert-deftest rmc-yes-no-refusal-has-its-words-where-they-fit ()
  (let ((question "Delete old files permanently? ") (rmc-tests--asker #'y-or-n-p) (noninteractive nil))
    ;; The question and its answers have 43 columns, a blank and the refusal 15.
    (dolist (columns '(56 57 58 59 60 80))
      (cl-letf (((symbol-function 'ding) #'ignore) ((symbol-function 'romacs-popup-room) (lambda (_) (cons (1+ columns) 30))))
        (let ((said (nth 3 (car (nth 2 (rmc-tests--ask [?z f8 ?n] question))))))
          (ert-info ((format "%s: %s" columns said))
            (should (eq (and (string-search "not a choice" said) t) (>= columns 58)))))))))

;; Red when the key of the help is refused where the question says it all.
(ert-deftest rmc-yes-no-help-key-is-never-refused ()
  (cl-letf (((symbol-function 'ding) #'ignore))
    (dolist (key '(?? ?\C-h))
      (should (equal (rmc-yes-no-tests--minibuffer (vector 'f8 key 'f8 ?n)) '(nil "Take it? |y yes · n no" "Take it? |y yes · n no")))
      (should (equal (rmc-yes-no-tests--by-key (vector key ?y)) '(t "Take it?  y yes · n no" "Take it?  y yes · n no"))))))

;; Red when a key that is no choice is refused otherwise than elsewhere.
(ert-deftest rmc-yes-no-refuses-a-key-as-every-question ()
  (cl-letf (((symbol-function 'ding) #'ignore))
    (dolist (asked `(,(rmc-yes-no-tests--minibuffer [?z f8 ?y]) ,(cons t (cddr (rmc-yes-no-tests--by-key [?z ?y])))))
      (should (car asked))
      (should (string-match-p "n no +.\\(?: not a choice\\)?\\'" (nth 1 asked))))))

;; Red when `?' opens the help of Romacs, whose keys take the answer that follows.
(ert-deftest rmc-yes-no-has-its-help-by-question-mark ()
  (cl-letf (((symbol-function 'ding) #'ignore))
    (dolist (help-form '(nil "Within"))
      (dolist (ask '(rmc-yes-no-tests--minibuffer rmc-yes-no-tests--by-key))
        (should-not (car (funcall ask [?? ?n])))
        (should (car (funcall ask [?? ?y])))))
    ;; What it shows is what `help-char' does: the help, or that there is none.
    (dolist (help-form '(nil "Within"))
      (should (equal (rmc-yes-no-tests--minibuffer [?? f8 ?n]) (rmc-yes-no-tests--minibuffer [?\C-h f8 ?n])))
      (should (equal (rmc-yes-no-tests--by-key [?? ?n]) (rmc-yes-no-tests--by-key [?\C-h ?n]))))
    ;; One that answers still does.
    (let ((query-replace-map (copy-keymap query-replace-map)))
      (define-key query-replace-map "?" 'act)
      (should (car (rmc-yes-no-tests--minibuffer [??])))
      (should (car (rmc-yes-no-tests--by-key [??]))))))

;; Red when a narrow toast drops a key before a word, or hides a question that nothing says whole.
(ert-deftest rmc-yes-no-gives-up-words-before-keys ()
  (should (equal (rmc-yes-no-tests--by-key [?y] 12) '(t "Take it?  \ny · n")))
  (let ((said (nth 1 (rmc-yes-no-tests--by-key [?y] 24 "Overwrite the old table of the tides in the harbour?"))))
    (should (string-match-p "…" said))
    (should (string-match-p "y · n · C-h\\'" said))))

;; Red when what it asks of its caller's history changes.
(defvar rmc-yes-no-tests--history nil)
(ert-deftest rmc-yes-no-keeps-its-history ()
  (let ((y-or-n-p-history-variable 'rmc-yes-no-tests--history) (rmc-yes-no-tests--history nil) (history-delete-duplicates nil))
    (rmc-yes-no-tests--minibuffer [?y])
    (rmc-yes-no-tests--minibuffer [?n])
    (should (equal rmc-yes-no-tests--history '("n" "y")))))

;; Red when a question names a key that its reader takes for something else, or fails without one.
(ert-deftest rmc-yes-no-names-the-keys-that-its-reader-answers-by ()
  (pcase-dolist (`(,keys ,yes ,minibuffer ,by-key)
                 '((([f9] act [f10] skip) f9 "<f9> yes · <f10> no" "<f9> yes · <f10> no")
                   (("\C-h" act "n" skip) ?\C-h "C-h yes · n no" "C-h yes · n no")
                   ;; The minibuffer has a use of its own for RET.
                   (("\r" act "j" act "n" skip) ?j "j yes · n no" "j yes · n no")
                   (([?a ?b] act [?c ?d] skip) quit "" "")))
    (let ((query-replace-map (make-sparse-keymap)) (help-form nil))
      (while keys (define-key query-replace-map (pop keys) (pop keys)))
      (define-key query-replace-map "\C-g" 'quit)
      (let ((key (if (eq yes 'quit) ?\C-g yes)) (answer (if (eq yes 'quit) 'quit t)))
        (should (equal (rmc-yes-no-tests--minibuffer (vector 'f8 key)) (list answer (string-trim-right (concat "Take it? |" minibuffer)))))
        (when (eq answer t)
          (should (equal (rmc-yes-no-tests--by-key (vector key)) (list answer (concat "Take it?  " by-key)))))))))

;; Red when a dialog's own `C-h' does not answer, or its help is not named.
(ert-deftest rmc-dialog-names-the-key-of-its-help ()
  (let* ((help-char ?\C-h) (noninteractive nil) (rmc-tests--rows 60) (use-dialog-box-override t)
         (shown (lambda (said) (string-trim-right (nth 3 (car (nth 2 said)))))))
    (let* ((rmc-tests--asker (lambda (&rest items) (x-popup-dialog t (cons "Take it?" items))))
           (said (rmc-tests--ask-wide [f8 ?\C-h] (romacs-menu-answer ?\C-h "Yes" 'act) '("No" . skip))))
      (should (eq (car said) 'act))
      (should (equal (funcall shown said) "Take it? |C-h Yes · n No")))
    (let* ((help-form "Within") (rmc-tests--asker #'y-or-n-p) (said (rmc-tests--ask-wide [f8 ?\C-h f8 ?y] "Take it?")))
      (should (eq (car said) t))
      (should (equal (funcall shown said) "Take it? |y Yes · n No · C-h help"))
      (should (equal (nth 2 (nth 1 (nth 2 said))) '("Within"))))))

;; Red when names that have no room are nowhere, as the help has a text.
(ert-deftest rmc-help-says-the-names-that-the-question-has-no-room-for ()
  (let ((max-mini-window-height 2) (rmc-tests--rows 60) (question "Use this command?")
        (choices '((?y "try it and enable it") (?n "do not try it") (?! "enable all of them"))) (help-char ?\C-h))
    (dolist (use-dialog-box-override '(nil t))
      (pcase-dolist (`(,columns . ,named) '((90) (30 . t)))
        (cl-letf (((symbol-function 'romacs-popup-room) (lambda (_) (cons columns 30))))
          (let ((card (rmc-tests--plain (car (nth 2 (car (nth 2 (rmc-tests--ask [?? f8 ?n] question choices "It narrows."))))))))
            (should (string-search "It narrows." card))
            (should (eq (and (string-search "enable all of them" card) t) named))))))))

;; Red when so many answers take the question's rows, or have no names anywhere.
(ert-deftest rmc-question-with-many-answers-has-its-start-and-their-keys ()
  (let* ((keys (number-sequence ?a ?t)) (choices (mapcar (lambda (key) (list key (format "kind %c of it" key))) keys))
         (max-mini-window-height 2) (rmc-tests--rows 60) (help-char ?\C-h))
    (cl-letf (((symbol-function 'romacs-popup-room) (lambda (_) '(44 . 30))))
      (dolist (use-dialog-box-override '(nil t))
        (pcase-let ((`(,answer ,_ (,asked ,helped) ,_) (rmc-tests--ask [f8 ?? f8 ?t] "Find which kind of the tides?" choices "Text")))
          (should (eq (car answer) ?t))
          (should (equal (string-trim-right (nth 3 asked)) (concat "Find which kind of the tides? |\n" (mapconcat #'string keys " ") " ?")))
          (dolist (choice choices) (should (string-search (cadr choice) (car (nth 2 helped)))))))
      ;; Where the keys have no room either their help does.
      (cl-letf (((symbol-function 'romacs-popup-room) (lambda (_) '(36 . 30))))
        (pcase-let ((`(,answer ,_ (,asked ,helped) ,_) (rmc-tests--ask [f8 ?? f8 ?t] "Find which kind of the tides?" choices "Text")))
          (should (eq (car answer) ?t))
          (should (string-match-p "\\`Find which kind of the tides\\? |\n?\\? help\\'" (string-trim-right (nth 3 asked))))
          (dolist (choice choices) (should (string-search (cadr choice) (car (nth 2 helped))))))))))

;; Red when a dialog starts past its question's first line, or hides an answer or the rest.
(ert-deftest rmc-dialog-says-its-question-from-the-start ()
  (let* ((help-char ?\C-h) (noninteractive nil) (rmc-tests--rows 60)
         (files (mapconcat (lambda (n) (format "  Delete `%02d.txt'" n)) (number-sequence 1 12) "\n"))
         (question (format "Server wants to:\n%s\nProceed? " files))
         (rmc-tests--asker (lambda (question &rest items) (x-popup-dialog t (cons question items))))
         (ask (lambda (keys lines &rest dialog)
                (let ((max-mini-window-height lines)) (apply #'rmc-tests--ask-wide keys dialog))))
         (shown (lambda (said) (string-trim-right (nth 3 (car (nth 2 said)))))))
    (let ((said (funcall ask [f8 ?n] 20 question '("Yes" . act) '("No" . skip))))
      (should (eq (car said) 'skip))
      (should (equal (funcall shown said) (concat question "|y Yes · n No"))))
    (let ((said (funcall ask [f8 ?\C-h f8 ?y] 4 question '("Yes" . act) '("No" . skip))))
      (should (eq (car said) 'act))
      (should (string-match-p "\\`Server wants to:\n  Delete `01.txt'\n… 11 more\nProceed\\? *|y Yes · n No · C-h\\(?: help\\)?\\'" (funcall shown said)))
      ;; What is left out there, and that alone.
      (should (equal (substring-no-properties (car (nth 2 (nth 1 (nth 2 said))))) (substring files (1+ (string-search "\n" files))))))
    ;; Answers whose names have no room are told by the help.
    (let ((said (funcall ask [f8 ?\C-h f8 ?d] 1 "Unsaved" '("Keep all of the changes" . keep) '("Discard all of the changes" . discard)
                         '("Look at the changes" . look))))
      (should (eq (car said) 'discard))
      (should (string-match-p "|k · d · l · C-h\\(?: help\\)?\\'" (funcall shown said)))
      (should (string-search "Discard all of the changes" (rmc-tests--plain (car (nth 2 (nth 1 (nth 2 said))))))))
    (should (eq (car (funcall ask [?\C-g] 4 question '("Yes" . act))) 'quit))))

;; Red when the wide blanks of a Chinese question are marked as if mistyped.
(ert-deftest rmc-question-draws-its-text-in-its-own-colour ()
  (let ((marks (lambda () (mapcar (lambda (buffer) (buffer-local-value 'nobreak-char-display buffer))
                                  `(,@(and (minibufferp) (list (current-buffer))) ,@(mapcar #'car romacs-layer--toasts)
                                    ,@(seq-filter (lambda (buffer) (buffer-local-value 'rmc--card buffer)) (buffer-list))))))
        (map (current-global-map)) (question "文件　已改动？") (noninteractive nil) (rmc-tests--rows 60) (help-form "帮助　文字") said)
    (define-key map [f9] (lambda () (interactive) (setq said (funcall marks))))
    (unwind-protect
        (let ((rmc-tests--asker #'y-or-n-p))
          (rmc-tests--ask-wide [?\C-h f9 ?n] question)
          (should (equal said '(nil nil))))
      (define-key map [f9] nil))
    (should-not (buffer-local-value 'nobreak-char-display (romacs-layer--toast-buffer)))
    ;; In a plain prompt they are still marked: what is typed there can be a mistake.
    (should (default-value 'nobreak-char-display))))

(provide 'rmc-yes-no-tests)
;;; rmc-yes-no-tests.el ends here
