;;; completion-question-tests.el --- The card by the text and a question by key  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; A question by key takes the next key, so no card may show then: one that
;; does takes Return for its own and covers what Return answers.

;;; Code:

(require 'ert)
(require 'rmc-test-ask)
(require 'completion-region-test-support)
(require 'romacs-agent-complete-ui)
(require 'romacs-agent-complete-skills)
(require 'romacs-agent-codex)
(require 'romacs-agent-log-source)

(defvar completion-question-tests--waiting #'ignore "Called when the question waits for its key.")

;; SMELL(phantom-stub): the window host defines `romacs--echo-sync', a batch one has none.
(defmacro completion-question-tests--with-source (&rest body)
  "Run BODY as `romacs-capf-tests--with-source', with toasts in real frames.
<f9> asks a question that Return answers, and ANSWER is what it got."
  (declare (indent 0))
  `(let ((noninteractive nil) (read-char-choice-use-read-key t) (read (symbol-function 'read-key)) answer)
     (romacs-capf-tests--with-source
       (use-local-map (make-sparse-keymap))
       (local-set-key [f9] (lambda () (interactive)
                             (setq answer (cadr (read-multiple-choice "Go on?" '((?\r "go") (?n "no")))))))
       (cl-letf (((symbol-function 'display-graphic-p) #'always)
                 ((symbol-function 'frame-creation-function) #'romacs--create-frame)
                 ((symbol-function 'romacs--echo-sync) (lambda () (romacs-layer-toast romacs-layer--question)))
                 ((symbol-function 'read-key)
                  (lambda (&rest args) (funcall completion-question-tests--waiting) (apply read args))))
         ,@body))))

;; Red when skills found late open a card over the question that Return answers.
(ert-deftest completion-question-late-discovery-opens-no-card ()
  (let* ((root (make-temp-file "completion-question-" t))
         (program (expand-file-name "codex" root))
         (romacs-agent-providers `(("codex" :program ,program)))
         (session (romacs-agent--make :harness 'codex :provider "codex" :config-dir root :cwd root))
         during)
    (unwind-protect
        (completion-question-tests--with-source
          ;; It answers once the question waits, which makes the file `asked'.
          (with-temp-file program
            (insert "#!/bin/sh\nread a; read b; read c\n"
                    "while [ ! -e \"$CODEX_HOME/asked\" ]; do sleep 0.02; done\n"
                    "echo '{\"id\":\"skills/list:2\",\"result\":{\"data\":[{\"cwd\":\"" root "\",\"skills\":["
                    "{\"name\":\"review\",\"enabled\":true},{\"name\":\"rewrite\",\"enabled\":true}]}]}}'\n"
                    "exec sleep 30\n"))
          (set-file-modes program #o755)
          (setq-local romacs-agent-log--session session romacs-agent-composer--chat (current-buffer))
          (romacs-agent-complete-ui-setup)
          (execute-kbd-macro "$")
          (should-not shown)
          (let ((completion-question-tests--waiting
                 (lambda ()
                   (write-region "" nil (expand-file-name "asked" root) nil 'silent)
                   (with-timeout (10 (error "No skills came"))
                     (while (not (romacs-agent-session-skills session)) (accept-process-output nil 0.05)))
                   (setq during (list shown)))))
            (execute-kbd-macro [f9 ?\r]))
          (should (equal during '(nil)))
          (should (equal answer "go"))
          (should (equal (buffer-string) "$"))
          (should-not shown)
          (execute-kbd-macro "r")
          (should shown)
          (should (equal (car (romacs-capf--candidate)) "$review"))
          ;; Closed by a question it is back with the row that was chosen.
          (execute-kbd-macro (kbd "<down>"))
          (should (equal (car (romacs-capf--candidate)) "$rewrite"))
          (execute-kbd-macro [f9 ?\r])
          (should shown)
          (should (equal (car (romacs-capf--candidate)) "$rewrite")))
      (delete-directory root t))))

;; Red when an open card stays under the question and has its answer, or does not come back after.
(ert-deftest completion-question-closes-an-open-card ()
  (completion-question-tests--with-source
    (insert "a")
    (completion-at-point)
    (should shown)
    ;; A message asks nothing: the card stays by one, and opens by one.
    (romacs-layer-toast "Saved")
    (should shown)
    (romacs-capf-cancel)
    (should romacs-layer--toasts)
    (completion-at-point)
    (should shown)
    ;; With a row chosen, Return would take it.
    (execute-kbd-macro (kbd "C-n"))
    (should (romacs-capf--chosen-p))
    (let* (during (completion-question-tests--waiting (lambda () (push (list shown romacs-capf--source) during))))
      (execute-kbd-macro [f9 ?\r])
      (should (equal during '((nil nil)))))
    (should (equal answer "go"))
    (should (equal (buffer-string) "a"))
    (should shown)))

(defun completion-question-tests--asks (keys &optional waiting)
  "Choose \"alpha\" and ask with KEYS after <f9>, calling WAITING.
Return what is chosen after.
Nil is for no card.  Fail if one shows while a question waits."
  (romacs-capf-cancel)
  (erase-buffer)
  (insert "a")
  (completion-at-point)
  (execute-kbd-macro (kbd "C-n C-n"))
  (should (equal (romacs-capf--candidate) "alpha"))
  (let* ((source (current-buffer))
         (completion-question-tests--waiting
          (lambda () (should-not romacs-capf--source) (when waiting (funcall waiting)))))
    (condition-case nil (execute-kbd-macro (vconcat [f9] keys)) (quit nil))
    (and (buffer-live-p source) romacs-capf--source (romacs-capf--chosen-p) (romacs-capf--candidate))))

;; Red when the list and its row are gone after a question, so that Return breaks the line,
;; or when they come back though the user has something else before them.
(ert-deftest completion-question-gives-the-card-back ()
  (completion-question-tests--with-source
    (local-set-key [f8] (lambda () (interactive)))
    (should (equal (completion-question-tests--asks [?\r]) "alpha"))
    (execute-kbd-macro (kbd "RET"))
    (should (equal (buffer-string) "alpha"))
    (should-not romacs-capf--source)
    (should (equal (completion-question-tests--asks [?\C-g]) "alpha"))
    ;; Another asked over it: none between the two.
    (let ((asked 0))
      (should (equal (completion-question-tests--asks
                      [?n ?\r]
                      (lambda ()
                        (when (= (setq asked (1+ asked)) 1)
                          (read-multiple-choice "Sure?" '((?n "no") (?y "yes")))
                          (should-not romacs-capf--source))))
                     "alpha"))
      (should (= asked 2)))
    ;; One in the minibuffer.
    (let ((read-char-choice-use-read-key nil))
      (should (equal (completion-question-tests--asks [?n]) "alpha")))
    (dolist (change (list (lambda () (save-excursion (goto-char (point-max)) (insert "\nmore")))
                          (lambda () (goto-char (point-min)))))
      (should-not (completion-question-tests--asks [?\r] change)))
    ;; Whose completion it was is gone.
    (let ((completion-at-point-functions completion-at-point-functions))
      (should-not (completion-question-tests--asks [?\r] (lambda () (setq completion-at-point-functions nil)))))
    (let ((completion-at-point-functions (copy-sequence completion-at-point-functions)))
      (setq-local completion-at-point-functions (list t))
      (should-not (completion-question-tests--asks
                   [?\r] (lambda () (setcar (default-value 'completion-at-point-functions) #'ignore))))
      (kill-local-variable 'completion-at-point-functions))
    (let ((map (current-local-map)))
      (should-not (completion-question-tests--asks [?\r] #'fundamental-mode))
      (use-local-map map))
    ;; Dismissed before, it stays so.
    (completion-question-tests--asks [?\r])
    (romacs-capf-cancel)
    (execute-kbd-macro [f9 ?\r])
    (should-not romacs-capf--source)
    ;; Asked by a timer, and the buffer is gone.
    (should (equal (completion-question-tests--asks [?\r]) "alpha"))
    (let ((unread-command-events (list ?\r)))
      (with-temp-buffer (read-multiple-choice "Go on?" '((?\r "go") (?n "no")))))
    (should (equal (romacs-capf--candidate) "alpha"))
    (should-not (completion-question-tests--asks [?\r] (lambda () (kill-buffer (window-buffer)))))))

;; Red when the list after a question is that of another provider, or is searched for anew.
(ert-deftest completion-question-gives-back-the-very-list ()
  (completion-question-tests--with-source
    (let* ((rows (list (list "one" nil) (list "two" nil))) (searched 0) (took nil)
           (offer (lambda (name) (let ((choose (lambda (row) (push (cons name (car row)) took))))
                                   (lambda () (completion-region-offer 1 rows choose nil)))))
           (completion-question-tests--waiting (funcall offer 'other)))
      (insert "a")
      (funcall (funcall offer 'mine))
      (execute-kbd-macro (kbd "C-n"))
      (execute-kbd-macro [f9 ?\r])
      (execute-kbd-macro (kbd "RET"))
      (should (equal took '((mine . "two"))))
      (setq completion-question-tests--waiting #'ignore)
      (let ((completion-at-point-functions
             (list (lambda () (list 1 (point) (completion-table-dynamic (lambda (_) (setq searched (1+ searched)) '("alpha" "atom"))))))))
        (completion-at-point)
        (setq searched 0)
        (execute-kbd-macro [f9 ?\r])
        (should shown)
        (should (= searched 0))))))

;; Red when a draft's list that comes back lacks the rows that came while the question waited, so
;; that Return is held by "Indexing" for good, or when with them another row is chosen.
(ert-deftest completion-question-gives-a-draft-its-late-rows ()
  (completion-question-tests--with-source
    (let* (rows (romacs-agent-complete-sources (list (cons ?@ (lambda (_session _query) rows))))
           (late '(("@bet-a" "file") ("@bet-b" "file") ("@bet-c" "file"))))
      (setq-local romacs-agent-log--session (romacs-agent--make :id "sample" :harness 'codex :state 'idle)
                  romacs-agent-composer--chat (current-buffer))
      (romacs-agent-complete-ui-setup)
      (pcase-dolist (`(,early ,choose ,row) '(((("@bet" "Indexing files…" ignore)) [] "@bet-a")
                                             ((("@bet-b" "file") ("@bet-c" "file")) [down] "@bet-c")))
        (dolist (key '(?\r ?\C-g))
          (romacs-capf-cancel)
          (erase-buffer)
          (setq rows early)
          (execute-kbd-macro (vconcat "@bet" choose))
          (should shown)
          (let ((completion-question-tests--waiting
                 (lambda () (setq rows late) (romacs-agent-complete-refresh) (should-not shown))))
            (condition-case nil (execute-kbd-macro (vector 'f9 key)) (quit nil)))
          (should shown)
          (should (= (buffer-local-value 'romacs-complete--total romacs-capf--card) 3))
          (should (equal (car (romacs-capf--candidate)) row))
          (execute-kbd-macro (kbd "RET"))
          (should (equal (buffer-string) (concat row " ")))))
      ;; One that cannot be had leaves no list that holds Return, and another's list stays.
      (dolist (other '(nil t))
        (romacs-capf-cancel)
        (erase-buffer)
        (local-set-key "\r" #'newline)
        (setq rows '(("@bet" "Indexing files…" ignore)))
        (execute-kbd-macro "@bet")
        (should shown)
        (let* ((romacs-agent-complete-sources romacs-agent-complete-sources)
               (completion-in-region-mode-hook
                (lambda () (when (and other completion-in-region-mode)
                             (setq other nil)
                             (completion-region-offer 1 '(("other" "")) #'ignore nil))))
               (replaced other)
               (completion-question-tests--waiting
                (lambda () (if other (setq rows late)
                             (setq romacs-agent-complete-sources (list (cons ?@ (lambda (&rest _) (error "No source")))))))))
          (execute-kbd-macro [f9 ?\r])
          (should (equal (and romacs-capf--source (car (romacs-capf--candidate))) (and replaced "other")))
          (unless replaced
            (execute-kbd-macro (kbd "RET"))
            (should (equal (buffer-string) "@bet\n"))))))))

;; Red when a list that has no room after the question still has the user's Return.
(ert-deftest completion-question-gives-no-list-back-without-room ()
  (completion-question-tests--with-source
    (local-set-key "\r" #'newline)
    (dolist (open (list #'completion-at-point (lambda () (completion-region-offer 1 '(("one") ("two")) #'ignore nil))))
      (erase-buffer)
      (insert "a")
      (funcall open)
      (execute-kbd-macro (kbd "C-n"))
      (should (romacs-capf--chosen-p))
      (let* (asked (completion-question-tests--waiting (lambda () (setq asked t))))
        ;; SMELL(test-stub): a batch frame has no text on it to have room by.
        (cl-letf (((symbol-function 'romacs-capf--room) (lambda () (unless asked '(0 0 40 4 1 0)))))
          (execute-kbd-macro [f9 ?\r ?\r])))
      (should-not romacs-capf--source)
      (should (equal (buffer-string) "a\n")))))

;; Red when a list that no question closed comes after one, and has the user's Return.
(ert-deftest completion-question-gives-back-no-other-list ()
  (completion-question-tests--with-source
    (let ((search-slow-speed -1))
      (insert "a")
      ;; Kept from opening by a search.
      (isearch-forward nil t)
      (romacs-layer-toast romacs-layer--question)
      (completion-at-point)
      (should-not romacs-capf--source)
      (condition-case nil (execute-kbd-macro (kbd "C-g")) (quit nil))
      (should-not isearch-mode)
      (execute-kbd-macro [f9 ?\r])
      (should-not romacs-capf--source)
      ;; Closed by a prompt in an edit under the question.
      (local-set-key [f7] (lambda () (interactive) (completion-at-point) (should romacs-capf--source) (read-from-minibuffer "Name? ")))
      (let ((completion-question-tests--waiting #'recursive-edit))
        (execute-kbd-macro [f9 f7 ?\r ?\C-\M-c ?\r]))
      (should (equal answer "go"))
      (should-not romacs-capf--source)
      (should-not rmc--after))))

;; Red when a search puts back the keys of a card that closed meanwhile: they do nothing.
;; Or when a card that is back takes the keys of the search.
(ert-deftest completion-question-in-a-search-leaves-no-keys ()
  (completion-question-tests--with-source
    ;; A batch host counts as a slow terminal, for which a search splits the window.
    (let ((overriding-terminal-local-map nil) (search-slow-speed -1) (indented 0))
      (local-set-key "\r" #'newline)
      (local-set-key "\C-n" #'next-line)
      (local-set-key "\t" (lambda () (interactive) (setq indented (1+ indented))))
      (dolist (more '("" "c"))
        (erase-buffer)
        (insert "a\nb")
        (goto-char 2)
        (completion-at-point)
        (execute-kbd-macro (kbd "C-n"))
        (should (romacs-capf--chosen-p))
        (isearch-forward nil t)
        ;; As a timer asks.
        (let ((unread-command-events (list ?\r))
              (completion-question-tests--waiting (lambda () (save-excursion (goto-char (point-max)) (insert more)))))
          (should (equal (cadr (read-multiple-choice "Go on?" '((?\r "go") (?n "no")))) "go")))
        (should (eq (and romacs-capf--source t) (equal more "")))
        (should isearch-mode)
        (should (eq (key-binding "\r") #'isearch-exit))
        (condition-case nil (execute-kbd-macro (kbd "C-g")) (quit nil))
        (should-not isearch-mode)
        ;; The search left the card its keys; without one they are the text's.
        (execute-kbd-macro (kbd "RET"))
        (should (equal (buffer-string) (if (equal more "") "atom\nb" "a\n\nbc")))
        (should-not romacs-capf--source))
      (execute-kbd-macro (kbd "C-n TAB"))
      (should (eq (char-after) ?b))
      (should (= indented 1))
      ;; The next card has its keys, and takes them along.
      (goto-char 2)
      (completion-at-point)
      (execute-kbd-macro (kbd "C-n RET"))
      (should-not romacs-capf--source)
      (should (string-prefix-p "a" (buffer-string)))
      (should-not (string-prefix-p "a\n" (buffer-string)))
      (should-not overriding-terminal-local-map))))

;; Red when a list that comes back takes Return from the image that the user selected over it.
(ert-deftest completion-question-gives-no-list-back-over-newer-keys ()
  (require 'romacs-attach)
  (completion-question-tests--with-source
    (let ((overriding-terminal-local-map nil))
      (romacs-attach-tray-setup :redisplay #'ignore)
      (setq-local romacs-attach-items (list (list :id 1 :path "sample.png")))
      (local-set-key [f7] #'romacs-attach-edit)
      (insert "a")
      (completion-at-point)
      (execute-kbd-macro (kbd "C-n <f7>"))
      (should (romacs-capf--chosen-p))
      (should (eq (key-binding "\r") #'romacs-attach-edit-view))
      ;; As a timer asks.
      (let ((unread-command-events (list ?\r)))
        (should (equal (cadr (read-multiple-choice "Go on?" '((?\r "go") (?n "no")))) "go")))
      (should (romacs-attach-editing-p))
      (should (eq (key-binding "\r") #'romacs-attach-edit-view))
      (should-not romacs-capf--source)
      (execute-kbd-macro "q")
      (should-not (romacs-attach-editing-p))
      (should-not overriding-terminal-local-map))))

;; Red when a prompt over a question that waits has no completion of its own, or that takes the
;; place of the list which the question closed.
(ert-deftest completion-question-gives-a-later-prompt-its-card ()
  (completion-question-tests--with-source
    (let* ((width (frame-width)) during name
           (completion-question-tests--waiting
            (lambda ()
              (unless during
                (let ((map (make-sparse-keymap)))
                  (set-keymap-parent map minibuffer-local-map)
                  (define-key map "\t" #'completion-at-point)
                  (define-key map [f8] (lambda () (interactive)
                                         ;; The question is laid out for less room, and still does not read.
                                         (set-frame-width nil 35)
                                         (run-hooks 'text-scale-mode-hook)
                                         (push (and romacs-capf--source t) during)
                                         (push (and (rmc--asking-toast (romacs-chrome-root-frame)) t) during)))
                  (minibuffer-with-setup-hook
                      (lambda () (setq-local completion-at-point-functions
                                             (list (lambda () (list (minibuffer-prompt-end) (point) '("alpha" "atom"))))))
                    (setq name (read-from-minibuffer "Name? " nil map))))))))
      (insert "a")
      (completion-at-point)
      (execute-kbd-macro (kbd "C-n C-n"))
      (unwind-protect (execute-kbd-macro [f9 ?a ?\t f8 ?\C-g ?\r ?\r])
        (set-frame-width nil width))
      (should (equal during '(t t)))
      (should (equal name "a"))
      (should (equal (romacs-capf--candidate) "alpha"))
      (should (equal answer "go")))))

;; Red when the card's keys count as a rebinding: every pane then makes its key hints anew at each letter.
(ert-deftest completion-question-card-keys-are-no-rebinding ()
  (completion-question-tests--with-source
    (cl-flet ((rebound (keys) (let ((was (romacs--keymap-generation)))
                                (execute-kbd-macro keys)
                                (should shown)
                                (- (romacs--keymap-generation) was))))
      (insert "a")
      (completion-at-point)
      ;; The keys do change, and are found: Return takes a row once one is chosen.
      (should-not (eq (key-binding "\r") #'romacs-capf-accept))
      (should (= (rebound (kbd "C-n")) 0))
      (should (eq (key-binding "\r") #'romacs-capf-accept))
      (should (= (rebound "l") 0))
      (should-not (eq (key-binding "\r") #'romacs-capf-accept))
      ;; A map started after the card has its keys first, whatever the card's become.
      (let* ((later (define-keymap "RET" #'ignore))
             (end (set-transient-map later #'always)))
        (dolist (keys (list (kbd "C-n") "p" (kbd "C-n")))
          (execute-kbd-macro keys)
          (should shown)
          (should (eq (key-binding "\r") #'ignore)))
        (funcall end)
        (should (eq (key-binding "\r") #'romacs-capf-accept)))
      (romacs-capf-cancel)
      (erase-buffer)
      (setq-local romacs-agent-log--session (romacs-agent--make :harness 'codex :provider "codex" :cwd "/first/")
                  romacs-agent-composer--chat (current-buffer))
      (romacs-agent-complete-ui-setup)
      (should (equal (mapcar #'rebound '("/" "c" "o")) '(0 0 0)))
      (should (eq (key-binding "\r") #'romacs-capf-accept)))))

;; Red when a draft names a key while the question has it.
(ert-deftest completion-question-has-the-key-of-the-draft ()
  (require 'romacs-agent-composer)
  (require 'romacs-attach)
  (completion-question-tests--with-source
    (setq-local romacs-agent-composer--chat (current-buffer) romacs-agent-log--composer (current-buffer)
                romacs-agent-composer--focused t
                romacs-agent-log--session (romacs-agent--make :id "sample" :harness 'codex :state 'idle))
    (insert "Hello")
    (local-set-key [f8] #'romacs-agent-composer-send)
    (let ((sends (lambda () (and (string-search " send" (romacs-agent-composer--chat-foot (current-buffer) 60)) t))) drawn during)
      (cl-letf (((symbol-function 'romacs-agent-composer-refresh-foot) (lambda (_) (push (funcall sends) drawn))))
        (should (funcall sends))
        (let ((completion-question-tests--waiting (lambda () (setq during drawn))))
          (execute-kbd-macro [f9 ?\r]))
        (should during)
        (should-not (memq t during))
        (should (eq (car drawn) t))
        ;; Nor the keys of the image that is selected in it.
        (setq sends (lambda () (and (string-search "caption" (romacs-agent-composer--chat-foot (current-buffer) 90)) t)) drawn nil during nil)
        (setq-local romacs-attach--selected 1)
        (should (funcall sends))
        (let ((completion-question-tests--waiting (lambda () (setq during drawn))))
          (execute-kbd-macro [f9 ?\r]))
        (should during)
        (should-not (memq t during))
        (should (eq (car drawn) t))))))

;; Red when a list that waits under a question has a caret, or grows as its rows arrive.
(ert-deftest completion-question-keeps-the-list-under-it-still ()
  (completion-question-tests--with-source
    (let* ((on romacs-complete-mode) (rows '("one")) during mini
           (state (lambda () (with-current-buffer mini (push (list (and cursor-type t) romacs-complete--total) during))))
           (map (define-keymap "<f9>" (local-key-binding [f9]) "<f8>" (lambda () (interactive) (funcall state))))
           (completion-question-tests--waiting
            (lambda ()
              (setq rows '("one" "two" "three"))
              (romacs-complete-refresh mini)
              (funcall state))))
      (local-set-key [f7] (lambda () (interactive)
                            (minibuffer-with-setup-hook
                                (:append (lambda ()
                                           (setq mini (current-buffer))
                                           (use-local-map (make-composed-keymap map (current-local-map)))))
                              (completing-read "Pick: " (completion-table-dynamic (lambda (_) rows))))))
      (unwind-protect
          (progn
            (romacs-complete-mode 1)
            (condition-case nil (execute-kbd-macro [f7 f8 f9 ?\r f8 ?\C-g]) (quit nil)))
        (unless on (romacs-complete-mode -1)))
      (should (equal answer "go"))
      (should (equal (nreverse during) '((t 1) (nil 1) (t 3))))
      ;; The caret is the reader's though the mode ends meanwhile, and what else is told fails.
      (setq during nil)
      (let ((romacs-layer-question-hook (cons (lambda () (error "No")) romacs-layer-question-hook))
            (completion-question-tests--waiting (lambda () (romacs-complete-mode -1) (funcall state))))
        (unwind-protect
            (progn
              (romacs-complete-mode 1)
              (condition-case nil (execute-kbd-macro [f7 f9 ?\r f8 ?\C-g]) (quit nil)))
          (romacs-complete-mode (if on 1 -1))))
      (should (equal (mapcar #'car during) '(t nil))))))

;; Red when a list that waits under a question still names a key: the one for typed text without
;; a match or, in a field, the one that takes the row; or when that row looks different meanwhile.
(ert-deftest completion-question-hides-the-keys-of-the-list-under-it ()
  (completion-question-tests--with-source
    (let* ((on romacs-complete-mode) mini names looks
           (look (lambda () (interactive)
                   (let ((text (with-current-buffer mini (apply #'concat romacs-complete--lines))))
                     (push (and (string-match-p "use typed text\\|TAB" text) t) names)
                     (push (get-text-property 0 'romacs-block text) looks))))
           (map (define-keymap "<f9>" (local-key-binding [f9]) "<f8>" look))
           (completion-question-tests--waiting look))
      (pcase-dolist (`(,typed . ,place) (list '(?z . bottom) (cons ?o (lambda () '(1 1 40 1)))))
        (setq names nil looks nil answer nil)
        (local-set-key [f7] (lambda () (interactive)
                              (minibuffer-with-setup-hook
                                  (:append (lambda ()
                                             (setq mini (current-buffer))
                                             (setq-local romacs-complete-position place romacs-complete-preselect (if (eq typed ?o) 'prompt 'first))
                                             (use-local-map (make-composed-keymap map (current-local-map)))))
                                (completing-read "Pick: " '("one")))))
        (unwind-protect
            ;; A batch frame has no font, which the ground of a box asks for.
            (cl-letf (((symbol-function 'window-font-width) (lambda (&rest _) 1)))
              (romacs-complete-mode 1)
              (condition-case nil (execute-kbd-macro (vector 'f7 typed 'f8 'f9 ?\r 'f8 ?\C-g)) (quit nil)))
          (unless on (romacs-complete-mode -1)))
        (should (equal answer "go"))
        (should (equal (nreverse names) '(t nil t)))
        (should (eq (and (car looks) t) (eq typed ?o)))
        (should (length= (seq-uniq looks) 1))))))

(provide 'completion-question-tests)
;;; completion-question-tests.el ends here
