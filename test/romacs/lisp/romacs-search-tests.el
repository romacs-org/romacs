;;; romacs-search-tests.el --- Isearch with its matches at hand  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
(require 'ert)
(require 'cl-lib)
(require 'romacs-search)
(require 'romacs-search-floater)
(require 'romacs-agent-log)

(defmacro romacs-search-tests--with (text &rest body)
  "BODY in a shown buffer of TEXT, point at its start, the mode on."
  (declare (indent 1))
  `(let ((buffer (generate-new-buffer "search")) (was romacs-search-mode)
         (search-ring nil) (regexp-search-ring nil) (inhibit-message t) (search-slow-speed -1))
     (unwind-protect
         (save-window-excursion
           (switch-to-buffer buffer)
           (insert ,text)
           (goto-char (point-min))
           (romacs-search-mode 1)
           ,@body)
       (when (buffer-live-p buffer)
         (with-current-buffer buffer (when isearch-mode (isearch-done)))
         (kill-buffer buffer))
       (unless was (romacs-search-mode -1)))))

(defmacro romacs-search-tests--quits-p (&rest body)
  "Whether BODY quits."
  `(condition-case nil (progn ,@body nil) (quit t)))

(defun romacs-search-tests--keys (keys)
  "Type KEYS in a macro, where a search waits for all it asks.
Return whether they quit."
  (romacs-search-tests--quits-p (execute-kbd-macro (kbd keys))))

(defun romacs-search-tests--set (string &optional anchor)
  "The set of the regexp STRING's matches in the buffer, read from ANCHOR."
  (let* ((isearch-string string) (isearch-regexp t) (isearch-case-fold-search t)
         (set (romacs-search-set-make (romacs-search-query nil) (or anchor (point-min)))))
    (romacs-search-set-scan set)
    set))

(defun romacs-search-tests--list (set)
  "SET's matches in order of position."
  (cl-loop for i from (romacs-search-set-first set) to (romacs-search-set-last set)
           collect (romacs-search-set-ref set i)))

(defun romacs-search-tests--starts (set)
  "Where SET's matches start."
  (mapcar #'car (romacs-search-tests--list set)))

(defmacro romacs-search-tests--session (string &rest body)
  "BODY with `session' a search for STRING, all its matches found."
  (declare (indent 1))
  `(progn (isearch-forward nil t)
          (isearch-yank-string ,string)
          (let ((session romacs-search--session))
            (romacs-search-set-scan (romacs-search--shown session))
            (unwind-protect (progn ,@body) (isearch-done)))))

;;; A search whose slices run only when a test says so

(defmacro romacs-search-tests--live (text &rest body)
  "BODY in a shown buffer of TEXT, a search's slices run only when asked."
  (declare (indent 1))
  `(romacs-search-tests--with ,text
     (let ((noninteractive nil) (isearch-lazy-highlight nil) (romacs-search-floater 'key))
       (cl-letf (((symbol-function 'romacs-search-floater-show) #'ignore))
         ,@body))))

(defmacro romacs-search-tests--busy (&rest body)
  "BODY with keys waiting, so that no slice finds anything."
  `(let ((unread-command-events (list ?x))) ,@body))

(defun romacs-search-tests--command (command)
  "Run COMMAND as the command loop does, `pre-command-hook' first with quits held."
  (let ((this-command command))
    (let ((inhibit-quit t)) (romacs-search--before-command))
    (when (commandp this-command) (call-interactively this-command))))

(defun romacs-search-tests--key (key)
  "Run the command the event KEY has in the search."
  (let ((command (lookup-key isearch-mode-map (vector key))) (last-command-event key))
    (romacs-search-tests--command (or (command-remapping command nil isearch-mode-map) command))))

(defun romacs-search-tests--fire (timer)
  "Do what TIMER does, on a clock that goes on a millisecond at each look.
What a slice reads is then the same on a slow machine."
  (let ((now 0.0))
    (cl-letf (((symbol-function 'float-time) (lambda (&optional _) (cl-incf now 0.001))))
      (apply (timer--function timer) (timer--args timer)))))

(defun romacs-search-tests--slice ()
  "Run the search's next slice as its timer does."
  (romacs-search-tests--fire (romacs-search-session-timer romacs-search--session)))

(defun romacs-search-tests--read ()
  "How far the search has read its text, and its matches for its terms."
  (let ((set (romacs-search--shown romacs-search--session)))
    (when set
      (list (romacs-search-set-cursor (romacs-search-set--root set))
            (romacs-search-set-read-after set) (romacs-search-set-read-before set)))))

(defun romacs-search-tests--slices ()
  "Run the search's slices until none is due.
However many it takes, but three on end that read nothing are a failure."
  (let ((idle 0))
    (while (timerp (romacs-search-session-timer romacs-search--session))
      (let ((read (romacs-search-tests--read)))
        (romacs-search-tests--slice)
        (setq idle (if (equal read (romacs-search-tests--read)) (1+ idle) 0))
        (when (= idle 3) (ert-fail (list "Slices read nothing" read)))))))

(defun romacs-search-tests--write (at delete insert)
  "At AT, or the end, DELETE characters and INSERT, running no change hook."
  (romacs-agent-log--writing
    (save-excursion (goto-char (or at (point-max))) (delete-char delete) (insert insert))))

(defun romacs-search-tests--play (&rest steps)
  "Do STEPS in a live search.
A string is keys typed with more waiting, a number where point must be."
  (dolist (step steps)
    (pcase-exhaustive step
      ((pred stringp) (romacs-search-tests--busy (seq-doseq (key (kbd step)) (romacs-search-tests--key key))))
      ((pred integerp) (should (= step (point))))
      ('slice (romacs-search-tests--slice))
      ('slices (romacs-search-tests--slices))
      ('redisplay (romacs-search--before-redisplay (selected-window)))
      (`(write . ,change) (apply #'romacs-search-tests--write change))
      (`(suspended . ,steps) (with-isearch-suspended (apply #'romacs-search-tests--play steps)))
      (`(command ,command) (romacs-search-tests--command command))
      (`(call ,function) (funcall function)))))

;;; The set

(ert-deftest romacs-search-set-holds-every-match-from-any-anchor ()
  "In order, each found by where it starts and numbered from the first.
Only a match over the anchor may overlap the one before it."
  (pcase-dolist (`(,text ,regexp ,begv ,matches ,over)
                 '(("abéAB\nxyz ab\t日本ab\200b  c" "ab" 1 ((1 . 3) (4 . 6) (11 . 13) (16 . 18)))
                   ("abéAB\nxyz ab" "ab" 2 ((4 . 6) (11 . 13)))
                   ("a\n\nb" "^" 1 ((1 . 1) (3 . 3) (4 . 4)))
                   ("aaa" "aa" 1 ((1 . 3)) (2 (1 . 3) (2 . 4)))
                   ("xyz" "ab" 1 nil)))
    (with-temp-buffer
      (insert text)
      (narrow-to-region begv (point-max))
      (cl-loop
       for anchor from begv to (point-max)
       for want = (if (eql anchor (car over)) (cdr over) matches)
       for set = (romacs-search-tests--set regexp anchor)
       do (ert-info ((format "%S in %S from %d" regexp text anchor))
            (should (equal want (romacs-search-tests--list set)))
            (should (romacs-search-set-done-p set))
            ;; An index for where a match starts, and for no other place.
            (should (equal (cl-loop for match in want for place from 1 collect (cons match place))
                           (cl-loop for start from begv to (point-max)
                                    for index = (romacs-search-set-index set start)
                                    when index collect (cons (romacs-search-set-ref set index)
                                                             (romacs-search-set-place set index))))))))))

(ert-deftest romacs-search-set-grows-past-its-first-chunks ()
  "Room for 16 chunks of 1024 to begin with, doubled at 16, 32 and 64.
A count of the side after the anchor passes 16 bits."
  (with-temp-buffer
    (insert (make-string 100000 ?m))
    (let ((set (romacs-search-tests--set "m" 33501)))
      (should (equal '(100000 -33500 66499 1 100000 66499)
                     (list (romacs-search-set-count set) (romacs-search-set-first set) (romacs-search-set-last set)
                           (romacs-search-set-place set -33500) (romacs-search-set-place set 66499)
                           (romacs-search-set-index set 100000))))
      (should (equal (cl-loop for at from 1 to 100000 collect (cons at (1+ at)))
                     (romacs-search-tests--list set))))))

(ert-deftest romacs-search-set-narrows-past-its-first-chunk ()
  "On each side of the anchor, what is read and what is kept."
  (with-temp-buffer
    (dotimes (_ 2) (dotimes (_ 2500) (insert "foo\n")) (insert "foo last\n"))
    (let ((set (romacs-search-tests--set "foo" 10010)) (last '(10001 20010)))
      (pcase-dolist (`(,terms . ,starts)
                     `(("last" . ,last)
                       ("!last" . ,(append (number-sequence 1 9997 4) (number-sequence 10010 20006 4)))))
        (let ((narrowed (romacs-search-set-narrow set terms)))
          (romacs-search-set-scan narrowed)
          (should (equal (cons terms starts) (cons terms (romacs-search-tests--starts narrowed)))))))))

(ert-deftest romacs-search-set-is-found-in-slices-that-input-ends ()
  (with-temp-buffer
    (dotimes (_ 5000) (insert "ab\n"))
    (let* ((isearch-string "ab") (set (romacs-search-set-make (romacs-search-query nil) (point-min))))
      (romacs-search-tests--busy (should-not (romacs-search-set-scan set 10)))
      (should (= 0 (romacs-search-set-count set)))
      (should-not (romacs-search-set-scan set 10 (lambda () (>= (romacs-search-set-count set) 100))))
      (should (<= 100 (romacs-search-set-count set) 200))
      (should (romacs-search-set-scan set))
      (should (equal (number-sequence 1 14998 3) (romacs-search-tests--starts set))))))

(ert-deftest romacs-search-set-takes-isearch-s-filter ()
  "Text hidden for good is not matched, text that opens is; `inhibit-isearch' hides."
  (with-temp-buffer
    (insert "ab\nab\nab\nab\n")
    (put-text-property 1 3 'invisible t)
    (put-text-property 4 6 'inhibit-isearch t)
    (let ((fold (make-overlay 7 9)))
      (overlay-put fold 'invisible t)
      (pcase-dolist (`(,invisible ,opens ,predicate ,starts)
                     `((open nil ,isearch-filter-predicate (10))
                       (open t ,isearch-filter-predicate (7 10))
                       (t nil ,isearch-filter-predicate (1 7 10))
                       (t nil ,(lambda (start _) (> start 7)) (10))))
        (overlay-put fold 'isearch-open-invisible (and opens #'delete-overlay))
        (let ((isearch-invisible invisible) (isearch-filter-predicate predicate))
          (should (equal (list invisible opens starts)
                         (list invisible opens (romacs-search-tests--starts (romacs-search-tests--set "ab"))))))))))

(ert-deftest romacs-search-set-narrows-by-terms-on-the-line ()
  (with-temp-buffer
    (insert "foo one\nfoo two\nbar two\nfoo Two three\n")
    (let ((set (romacs-search-tests--set "foo" 9)))
      (pcase-dolist (`(,terms . ,starts) '(("two" 9 25) ("Two" 25) ("two thr" 25) ("!two" 1) ("" 1 9 25)))
        (let ((narrowed (romacs-search-set-narrow set terms)))
          (romacs-search-set-scan narrowed)
          (should (equal (cons terms starts) (cons terms (romacs-search-tests--starts narrowed)))))))))

(ert-deftest romacs-search-set-knows-a-changed-text ()
  (with-temp-buffer
    (insert "ab ab")
    (let ((set (romacs-search-tests--set "ab")))
      (should (romacs-search-set-current-p set))
      (save-restriction (narrow-to-region 2 (point-max)) (should-not (romacs-search-set-current-p set)))
      (save-restriction (narrow-to-region 1 4) (should-not (romacs-search-set-current-p set)))
      (insert "ab")
      (should-not (romacs-search-set-current-p set)))))

;;; Keys, in a macro

(defconst romacs-search-tests--text
  (mapconcat (lambda (i) (format "line %d foo%s\n" i (if (= 0 (% i 10)) " ten" ""))) (number-sequence 1 30) ""))

(ert-deftest romacs-search-plain-keys-are-isearch-s ()
  "Where typing, repeating and leaving end is the same with the mode off."
  (dolist (keys '("C-s f o o RET" "C-s f o o C-s C-s RET" "C-s f o o C-s C-r RET" "C-r f o o RET"
                  "C-s f o o C-s C-a" "C-s f o o DEL DEL l RET" "C-s o o C-w RET" "C-M-s f . o C-s RET"
                  "C-s f o o RET C-s C-s RET" "C-s f o o C-n" "C-s f o o M-c C-s RET"
                  "M-s w f o o RET C-s C-s C-s RET"))
    (cl-flet ((run (mode)
                (romacs-search-tests--with romacs-search-tests--text
                  (romacs-search-mode mode)
                  (list keys (cl-letf (((symbol-function 'sit-for) #'ignore)) (romacs-search-tests--keys keys)) (point) (mark t) search-ring regexp-search-ring
                        isearch-string isearch-success isearch-other-end isearch-forward))))
      (should (equal (run -1) (run 1))))))

(ert-deftest romacs-search-keys-of-the-floater ()
  "On thirty lines with foo, each tenth with ten: KEYS end the search on LINE."
  (pcase-dolist (`(,keys ,line)
                 '(("C-s f o o <down> RET" 1)
                   ("C-s f o o <down> <down> C-n <down> C-p RET" 3)
                   ("C-s f o o <down> <up> RET" 30)
                   ;; No floater: the keys are what they were.
                   ("C-s f o o C-n" 2)
                   ("C-s n o p e <down>" 2)
                   ("C-s f o o TAB t e n RET" 10)
                   ("C-s f o o TAB t e n C-n C-s RET" 30)
                   ("C-s f o o TAB t e n C-n C-n C-n RET" 10)
                   ("C-s f o o TAB ! t e n C-r RET" 29)
                   ;; Past its first character DEL leaves the terms, and typing is the pattern's again.
                   ("C-s f o o TAB t DEL DEL SPC t e n RET" 10)))
    (romacs-search-tests--with romacs-search-tests--text
      (let ((isearch-allow-scroll t))
        (romacs-search-tests--keys keys)
        (should (equal (list keys line nil 1) (list keys (line-number-at-pos) isearch-mode (mark t))))))))

(ert-deftest romacs-search-keys-over-other-matches ()
  (pcase-dolist (`(,text ,keys ,point)
                 '(("a\nb\nc" "C-M-s ^ <down> C-n C-n RET" 5)
                   ("a\tb\n" "C-s a C-q TAB RET" 3)
                   ("foobar\nfoobaz\nfoo\n" "M-s w f o o <down> C-n RET" 11)
                   ;; The edited string is a whole word.
                   ("foo\nfoobar\nfoo\n" "M-s w f o o M-e RET <down> C-n RET" 15)
                   ("foo\nfoobar\nfoo\n" "M-s _ f o o M-e RET <down> C-n RET" 15)))
    (romacs-search-tests--with text
      (romacs-search-tests--keys keys)
      (should (equal (list keys point nil) (list keys (point) isearch-mode))))))

(ert-deftest romacs-search-a-pick-is-a-step-of-isearch ()
  "After moving by match Isearch's state is as after repeating, and DEL goes back."
  (cl-flet ((state (keys)
              (romacs-search-tests--with romacs-search-tests--text
                (let (seen)
                  (when (string-prefix-p "C-r" keys) (goto-char (point-max)))
                  (add-hook 'isearch-mode-end-hook
                            (lambda ()
                              (setq seen (list (point) isearch-other-end (and isearch-success t) isearch-forward
                                               (mapcar #'+ (seq-filter #'number-or-marker-p isearch-match-data)))))
                            nil t)
                  (execute-kbd-macro (kbd keys))
                  (should (car seen))
                  seen))))
    (pcase-dolist (`(,picked ,repeated) '(("C-s f o o <down> C-n C-n" "C-s f o o C-s C-s")
                                          ("C-s f o o <down> C-n C-n DEL" "C-s f o o C-s")
                                          ("C-s f o o <down> C-n C-n C-s" "C-s f o o C-s C-s C-s")
                                          ("C-r f o o <down> C-p" "C-r f o o C-r")
                                          ("C-r f o o <down> C-p C-r" "C-r f o o C-r C-r")))
      (should (equal (cons picked (state repeated)) (cons picked (state picked)))))))

(ert-deftest romacs-search-a-macro-replays ()
  "A macro made with the floater's keys does the same without it."
  (romacs-search-tests--with romacs-search-tests--text
    (execute-kbd-macro (kbd "C-s f o o <down> C-n TAB t e n RET C-a X") 3)
    (goto-char (point-min))
    (should (equal '(10 20 30)
                   (cl-loop while (re-search-forward "^X" nil t) collect (line-number-at-pos))))))

;;; Giving up

(defun romacs-search-tests--place ()
  "All that giving a search up puts back, and what is left of the search."
  (list (point) (window-start) (window-hscroll) (mark t) mark-active (mapcar #'marker-position mark-ring)
        isearch-mode romacs-search--session romacs-search--suspended))

(ert-deftest romacs-search-quit-goes-all-the-way-back ()
  (dolist (keys '("C-s f o o C-g" "C-s f o o C-s C-s C-g" "C-s f o o <down> C-n C-n C-g" "C-s f o o n o p e C-g"
                  "C-s f o o TAB t e n C-g" "C-M-s f \\ ( C-g" "C-s 2 9 ESC ESC ESC" "C-s f o M-e o RET C-s C-g"
                  "C-s f o o M-e C-g" "C-s f o o z M-e C-g" "C-M-s f o \\ ( M-e C-g"))
    (dolist (active '(t nil))
      (romacs-search-tests--with romacs-search-tests--text
        (setq mark-ring (list (copy-marker 7)))
        (set-window-start nil 24)
        (goto-char 48)
        (set-window-hscroll nil 3)
        (push-mark 30 t active)
        (let ((place (romacs-search-tests--place)))
          (should (equal (cons keys place)
                         (cons keys (progn (should (romacs-search-tests--keys keys)) (romacs-search-tests--place))))))))))

(ert-deftest romacs-search-quit-follows-the-text ()
  "A text that changed meanwhile: the place is the same text's, and no mark is pushed for it."
  (romacs-search-tests--with "one two three"
    (goto-char 5)
    (setq mark-ring nil)
    (isearch-forward nil t)
    (isearch-yank-string "th")
    (save-excursion (goto-char 1) (insert "zero "))
    (set-window-start nil 6 t)
    (set-window-hscroll nil 2)
    (should (romacs-search-tests--quits-p (romacs-search-abort)))
    (should (equal '(10 1 0 nil nil nil nil nil nil) (romacs-search-tests--place)))))

(ert-deftest romacs-search-quit-closes-what-opened ()
  "In a recursive search too, which `isearch-done' leaves by a throw."
  (dolist (recursive '(nil t))
    (romacs-search-tests--with "a\nbody foo\n"
      (let ((fold (make-overlay 3 11)))
        (overlay-put fold 'invisible t)
        (overlay-put fold 'isearch-open-invisible #'ignore)
        (overlay-put fold 'isearch-open-invisible-temporary (lambda (_ hide) (overlay-put fold 'invisible hide)))
        (isearch-forward nil t)
        (isearch-yank-string "foo")
        (should-not (invisible-p 8))
        (cl-letf* ((done (symbol-function 'isearch-done))
                   ((symbol-function 'isearch-done)
                    (lambda (&rest args) (apply done args) (when recursive (throw 'exit nil)))))
          (catch 'exit (romacs-search-tests--quits-p (romacs-search-abort))))
        (should (equal (list recursive t) (list recursive (invisible-p 8))))))))

(ert-deftest romacs-search-c-g-while-it-waits-gives-the-search-up ()
  "Whatever waited: C-g ends the wait and the command that waited does not run."
  (cl-flet ((c-g (&rest _) (if inhibit-quit (error "Quit held") (signal 'quit nil))))
    (pcase-dolist (`(,typed ,waiting ,function) '(("foo TAB z" "RET" romacs-search-row-p)
                                                  ("foo <down> <up>" "RET" romacs-search-set--read)
                                                  ("foo <down> <up>" "C-s" romacs-search-set--read)
                                                  ;; Found, and it lands.
                                                  ("foo <down> <up>" "C-s" isearch-push-state)))
      (romacs-search-tests--live "a foo\nfoo\nfoo\n"
        (goto-char 2)
        (push-mark 4 t t)
        (setq mark-ring nil)
        (isearch-forward nil t)
        (romacs-search-tests--play typed)
        (ert-info ((format "%s then %s in %s" typed waiting function))
          (should (cl-letf (((symbol-function function) #'c-g))
                    (romacs-search-tests--quits-p (romacs-search-tests--play waiting))))
          (should (equal '(2 1 0 4 t nil nil nil nil) (romacs-search-tests--place))))))))

;;; What is pending

(ert-deftest romacs-search-lands-on-what-is-pending ()
  "Keys typed before their match is found, in a text that changes, end on the match meant.
The point expected is in a list where the search has ended."
  (pcase-dolist
      (`(,name ,text ,steps ,expected)
       (let ((three "foo\nfoo\nfoo\n") (many (concat (apply #'concat (make-list 5000 "foo\n")) "foo last\n"))
             (good "foo good 1\nfoo good 2\nfoo good 3\nfoo good 4\n"))
         `(("a move lands in a slice" ,three ("foo <down> <up>" 4 slices) 12)
           ("RET waits for a move round the end" ,three ("foo <down> <up> RET") (12))
           ("RET waits for a move on" ,three ("foo <down> <down> RET") (8))
           ("RET waits for terms and a move" "foo\nfoo b 1\nfoo b 2\n" ("foo TAB b C-n RET") (16))
           ("RET waits for terms past the first chunk" ,many ("foo TAB last" 4 "RET") (20004))
           ("and slices land on them" ,many ("foo TAB last" 4 slices) 20004)
           ("a move outlives a suspension" ,three ("foo <down> <up>" (suspended) slices) 12)
           ("and a write in it" ,three ("foo <down> <up>" (suspended (write nil 0 "foo\n")) slices) 16)
           ("a move in a text that keeps changing" ,three ("foo <down> <down>" 4 (write nil 0 "x\n") slice) 8)
           ("DEL out of empty terms keeps a move" ,three ("foo TAB C-r DEL RET") (12))
           ("DEL out of blank terms keeps a move" ,three ("foo TAB SPC C-r DEL DEL RET") (12))
           ("terms in a text that grew before" "foo a\nfoo b\nfoo c\n"
            ("foo TAB b" (write 1 0 "a longer prefix\n") "RET") (26))
           ("terms in a text trimmed before" "old one\nold two\nfoo a\nfoo green\nfoo b\n"
            ("foo TAB" (write 1 16 "") "g r RET") (10))
           ("a move onto a line just written" "foo\nfoo\n"
            ("foo" slices "<down> <up>" 8 (write nil 0 "foo three\n") "C-n RET") (12))
           ("RET on a row that lost its terms" "foo good\nfoo good\n"
            ("foo TAB good" slices 4 (write 5 4 "gone") redisplay "RET") (13))
           ("and with the rows found again" "foo good\nfoo good\n"
            ("foo TAB good" slices 4 (write 5 4 "gone") redisplay slices "RET") (13))
           ("a narrowed row stays as text arrives" ,good
            ("foo TAB good" slices "C-n" 15 (write nil 0 "foo good 5\n") redisplay slices) 15)
           ("a redrawn search stays on the match a write moved" ,good
            ("foo TAB good" slices "C-n C-n" 26 (write 1 0 "much more text\n") (call isearch-update) "RET") (41))
           ("on from a row that went away" ,good
            ("foo TAB good" slices "C-n" 15 (write 12 3 "bar") "C-n" slices) 26)
           ("on from a match that went away" ,good
            ("foo" slices "<down> C-n" 15 (write 12 3 "bar") "C-n" slices) 26)
           ("back from a match that went away" ,good
            ("foo" slices "<down> C-n C-n" 26 (write 23 3 "bar") "C-p" slices) 15))))
    (ert-info (name)
      (romacs-search-tests--live text
        (isearch-forward nil t)
        (apply #'romacs-search-tests--play steps)
        (should (equal expected (if isearch-mode (point) (list (point)))))))))

(ert-deftest romacs-search-moves-the-same-before-and-after-it-fills ()
  "Where moves end is the same whether the set is found or not, and any
command after them sets out from there."
  (dolist (start '(1 14))
    (dolist (moves '("<up>" "<down>" "<down> <down> <down>" "<up> <up>" "<down> <up>" "<up> <down>"))
      (dolist (last '("RET" "C-s" "C-r" "TAB" "M-c" "DEL"))
        (cl-flet ((ends (filled)
                    (romacs-search-tests--live "foo\nfoo a\nfoo\n"
                      (goto-char start)
                      (isearch-mode (= start 1))
                      (romacs-search-tests--busy (isearch-yank-string "foo") (romacs-search-open))
                      (apply #'romacs-search-tests--play `(,@filled ,moves ,@filled ,last))
                      (list (point) isearch-mode isearch-success isearch-forward isearch-string
                            isearch-other-end))))
          (should (equal (list start moves last (ends '(slices))) (list start moves last (ends nil)))))))))

(ert-deftest romacs-search-counts-from-a-lost-first-or-last-match ()
  (pcase-dolist (`(,line ,move ,expected) '((1 1 2) (1 -1 3) (3 1 1) (3 -1 2) (1 4 3) (3 -4 1)))
    (romacs-search-tests--live "猫 α\n猫 β\n猫 γ\n"
      (forward-line (1- line))
      (isearch-forward nil t)
      (romacs-search-tests--play "猫 <down>" 'slices)
      (romacs-search-tests--write (1- (point)) 1 "犬")
      (romacs-search-tests--busy (romacs-search-next move))
      (romacs-search-tests--slices)
      (should (equal (list line move (1+ (* 4 (1- expected))))
                     (list line move (1- (point))))))))

(ert-deftest romacs-search-ret-ends-on-a-row-that-grew ()
  (romacs-search-tests--live "foo good\nfoo good\n"
    (isearch-forward-regexp nil t)
    (romacs-search-tests--play "foo.* TAB good" 'slices '(write 9 0 " extra") "RET")
    (should (equal '(15 nil) (list (point) isearch-mode)))))

(ert-deftest romacs-search-a-queued-move-goes-on-from-a-row-that-went-away ()
  (romacs-search-tests--live "foo good 1\nfoo good 2\nfoo good 3\nfoo good 4\n"
    (isearch-forward nil t)
    (romacs-search-tests--play "foo TAB good")
    (let ((session romacs-search--session))
      ;; Landed on the first; the second is not found yet.
      (romacs-search-set-scan (romacs-search-session-set session))
      (cl-letf (((symbol-function 'romacs-search-set--read) #'ignore))
        (let ((romacs-search-set--batch 1)) (romacs-search-set--filter (romacs-search-session-narrowed session)))
        (romacs-search--settle session))
      (romacs-search-tests--play "C-n")
      (should (equal '(1) (romacs-search-session-moves session)))
      (romacs-search-tests--play '(write 1 3 "bar") 'slices 15))))

(ert-deftest romacs-search-a-move-back-lands-in-a-log-that-keeps-growing ()
  "Each write starts the set again; what it takes is one slice's."
  (romacs-search-tests--live (apply #'concat (make-list 3000 "a warning\n"))
    (goto-char (point-max))
    (isearch-backward nil t)
    (romacs-search-tests--play "warning <down> <up>")
    (let ((session romacs-search--session) (romacs-search--slice 0.0005) (writes 0))
      (while (and (romacs-search--pending-p session) (< (cl-incf writes) 14))
        (romacs-search-tests--play '(write nil 0 "more\n") 'slice))
      (should (= 2999 (line-number-at-pos)))
      (romacs-search-tests--play '(write nil 0 "more\n") 'redisplay 'slice)
      (should-not (romacs-search-session-slice session))
      ;; Input ends a slice, and two seconds do.
      (romacs-search-tests--play "<up>")
      (should (equal '(1.024 2.0 2.0)
                     (last (let ((romacs-search--slice 0.004))
                             (cl-loop repeat 10 collect (romacs-search--slice session t)))
                           3))))))

(ert-deftest romacs-search-help-and-scrolling-wait-for-nothing ()
  "Any other command lands on the pending match first, a prefix that ends the search too."
  (pcase-dolist (`(,command ,prefix ,point)
                 '((isearch-describe-bindings t 4) (help-quit t 4) (isearch-toggle-input-method t 4)
                   (menu-bar-open t 4) (scroll-up-command t 4) (universal-argument t 4)
                   (universal-argument nil 12) (forward-char t 12)))
    (romacs-search-tests--live "foo\nfoo\nfoo\n"
      (isearch-forward nil t)
      (romacs-search-tests--play "foo <down> <up>")
      (let ((isearch-allow-scroll prefix) (isearch-allow-prefix prefix) (this-command command))
        (romacs-search--before-command)
        (should (equal (list command prefix point) (list command prefix (point))))
        (should (eq command this-command)))
      (romacs-search-tests--play 'slices 12))))

(ert-deftest romacs-search-ret-on-no-row-stays ()
  (dolist (steps '(("foo TAB z") ("foo TAB z" slices)))
    (romacs-search-tests--live "one foo\ntwo foo\n"
      (isearch-forward nil t)
      (apply #'romacs-search-tests--play steps)
      (should-error (romacs-search-tests--play "RET") :type 'user-error)
      (should isearch-mode)
      (should (equal "0/0" (romacs-search-floater--count romacs-search--session)))
      (romacs-search-tests--play "DEL two RET" 16)
      (should-not isearch-mode))))

(ert-deftest romacs-search-del-leaves-empty-terms-as-it-fills ()
  (romacs-search-tests--live "foo\nfoo\n"
    (isearch-forward nil t)
    (romacs-search-tests--play "foo TAB")
    (let* ((session romacs-search--session) (set (romacs-search-session-set session)))
      (romacs-search-tests--play "DEL")
      (should (eq set (romacs-search-session-set session)))
      (should-not (romacs-search-session-terms session))
      (should (romacs-search-session-active session)))))

;;; What a slice reads

(ert-deftest romacs-search-sees-a-silent-write ()
  "Whatever notices the changed text, the matches are found again."
  (pcase-dolist (`(,notice ,active)
                 '((romacs-search-open nil) (romacs-search-previous t) (romacs-search--faces nil)
                   (romacs-search--pause nil) (romacs-search--refresh nil) (romacs-search--before-redisplay t)))
    (ert-info ((symbol-name notice))
      (romacs-search-tests--live "foo\nfoo\n"
        (isearch-forward nil t)
        (isearch-yank-string "foo")
        (romacs-search-tests--slices)
        (let ((session romacs-search--session))
          (setf (romacs-search-session-active session) active)
          (romacs-search-tests--write 1 0 "new\n")
          (romacs-search-tests--write nil 0 "foo three\n")
          (if (commandp notice) (romacs-search-tests--command notice) (funcall notice session))
          (romacs-search-tests--slices)
          (should (equal '(5 9 13) (romacs-search-tests--starts (romacs-search--shown session)))))))))

(ert-deftest romacs-search-moves-in-a-text-its-base-buffer-changed ()
  (romacs-search-tests--with "foo a\nfoo b\nfoo c\n"
    (let ((indirect (make-indirect-buffer buffer "indirect")))
      (unwind-protect
          (progn
            (switch-to-buffer indirect)
            (goto-char 1)
            (isearch-forward nil t)
            (isearch-yank-string "foo")
            (romacs-search-set-scan (romacs-search-session-set romacs-search--session))
            (with-current-buffer buffer (save-excursion (goto-char 1) (insert "a long prefix\n")))
            (romacs-search-open)
            (romacs-search-next)
            (should (looking-at " b"))
            (isearch-done))
        (kill-buffer indirect)))))

(ert-deftest romacs-search-a-strict-repeat-has-a-strict-set ()
  (dolist (start '(isearch-forward-word isearch-forward-symbol))
    (romacs-search-tests--live "foobar\nfoobaz\nfoo\nfoo\n"
      (call-interactively start)
      (let ((this-command 'isearch-printing-char)) (isearch-process-search-string "foo" "foo"))
      (cl-flet ((starts ()
                  (romacs-search-tests--slices)
                  (romacs-search-tests--starts (romacs-search--shown romacs-search--session))))
        (should (equal '(1 8 15 19) (starts)))
        ;; What searches nothing keeps what the last search found.
        (let ((this-command 'recenter)) (isearch-update))
        (should (equal '(1 8 15 19) (starts)))
        (romacs-search-tests--play "C-s")
        (should (equal '(15 19) (starts)))
        (romacs-search-tests--play "<down> <down>" 'slices 22)
        (should (equal '(15 19) (starts)))
        ;; Back to what the lax search found.
        (romacs-search-tests--play "DEL DEL" 4)
        (should (equal '(1 8 15 19) (starts)))))))

(ert-deftest romacs-search-a-letter-reads-no-property-run ()
  "A letter asks of no text but the match's whether it is hidden."
  (romacs-search-tests--live "foo one\nfoo two\n"
    (put-text-property 10 12 'invisible t)
    (isearch-forward nil t)
    (cl-letf* ((plain (symbol-function 'next-single-char-property-change)) (far 0)
               ((symbol-function 'next-single-char-property-change)
                (lambda (from property &optional object limit)
                  (unless limit (setq far (1+ far)))
                  (funcall plain from property object limit))))
      (romacs-search-tests--busy (isearch-yank-string "f"))
      (should (= 0 far)))))

(ert-deftest romacs-search-a-slice-leaves-isearch-s-own-state ()
  "What is hidden in a slice says nothing of what Isearch found."
  (romacs-search-tests--live "foo\nfoo\n"
    (put-text-property 5 8 'invisible t)
    (isearch-forward nil t)
    (romacs-search-tests--busy (isearch-yank-string "foo"))
    (setq isearch-hidden nil)
    (romacs-search-tests--slices)
    (should (= 1 (romacs-search-set-count (romacs-search-session-set romacs-search--session))))
    (should-not isearch-hidden)))

(ert-deftest romacs-search-an-error-in-the-filter-retires-the-set ()
  "Isearch goes on without the matches, what is typed is its own, and C-g goes back."
  (dolist (steps '((slice) ("<down>" slice) ("<down>" (command romacs-search-next)) ("<down> <up>" "C-s")
                   ("TAB" idle "a") ("TAB a" "RET")))
    (romacs-search-tests--live "foo a\nfoo a\n"
      (let ((broken nil) (hidden 0) (last (car (last steps))))
        (setq-local isearch-filter-predicate (lambda (start _) (if (and broken (> start 1)) (error "Broken") t)))
        (isearch-forward nil t)
        (romacs-search-tests--play "foo")
        (apply #'romacs-search-tests--play (remq 'idle (butlast steps)))
        (setq broken t)
        (cl-letf (((symbol-function 'romacs-search--hide) (lambda (_) (setq hidden (1+ hidden)))))
          (pcase last
            ("a" (romacs-search-tests--key ?a))
            ("RET" (should-error (romacs-search-tests--key ?\r) :type 'user-error))
            ("C-s" (let ((this-command 'isearch-repeat-forward)) (romacs-search--before-command)))
            (_ (romacs-search-tests--play last))))
        (let ((session romacs-search--session))
          (should (equal (list steps t 4 nil nil nil nil)
                         (list steps (and isearch-mode t) (point) (romacs-search-session-set session)
                               (romacs-search-session-active session) (romacs-search-session-timer session)
                               (romacs-search--narrowing-p))))
          (should (> hidden 0)))
        (should (romacs-search-tests--quits-p (romacs-search-abort)))
        (should (= 1 (point)))))))

(ert-deftest romacs-search-a-regexp-that-gives-up-retires-the-set ()
  "Its first match is found; at the next `x' its back reference takes too
many tries, which the matcher answers with an error."
  (romacs-search-tests--live (concat "xac\nx" (make-string 60 ?a) "\n")
    (let ((regexp "x\\(?:ac\\|\\(a*\\)*\\1b\\)"))
      (should-error (string-match-p regexp (concat "x" (make-string 60 ?a))))
      (call-interactively #'isearch-forward-regexp)
      (romacs-search-tests--busy (isearch-process-search-string regexp regexp))
      (romacs-search-tests--slice)
      (should (equal '(t t 4 nil) (list (and isearch-mode t) (and isearch-success t) (point)
                                        (romacs-search-session-set romacs-search--session)))))))

(ert-deftest romacs-search-an-unfinished-regexp-has-no-matches ()
  (romacs-search-tests--live "foo\n"
    (isearch-forward-regexp nil t)
    (isearch-yank-string "foo")
    (should (romacs-search-session-set romacs-search--session))
    (isearch-process-search-string "\\(" "\\(")
    (should isearch-error)
    (should-not (romacs-search-session-set romacs-search--session))
    (should-not isearch-lazy-count-total)
    (isearch-process-search-string "o\\)" "o\\)")))

(ert-deftest romacs-search-an-update-hook-s-error-is-its-own ()
  "Only reading the matches may fail quietly."
  (romacs-search-tests--live "foo\nfoo\nfoo\n"
    (isearch-forward nil t)
    (romacs-search-tests--play "foo <down> <up>")
    (let ((isearch-update-post-hook (cons (lambda () (error "Mine")) isearch-update-post-hook)))
      (should-error (romacs-search-tests--slice)))))

(ert-deftest romacs-search-timers-leave-match-data ()
  "Those of a slice that lands, of the rows' faces and of the pause."
  (pcase-dolist (`(,keys ,accessor ,called ,point)
                 '(("foo TAB b" romacs-search-session-timer isearch-update 8)
                   ("foo <down>" romacs-search-session-faces romacs-search-floater-fontify 4)
                   ("foo" romacs-search-session-pause romacs-search--beyond-p 4)))
    (romacs-search-tests--live "foo\nfoo b\n"
      (let ((romacs-search-floater 'pause) (matched nil))
        (isearch-forward nil t)
        (romacs-search-tests--play keys)
        (string-match "\\(y\\)" "xy")
        (let ((data (match-data)) (plain (symbol-function called)))
          (cl-letf (((symbol-function called)
                     (lambda (&rest args)
                       (prog1 (apply plain args) (setq matched (string-match "b" "ab"))))))
            (romacs-search-tests--fire (funcall accessor romacs-search--session)))
          (should (equal (list accessor 1 point data)
                         (list accessor matched (point) (match-data)))))))))

;;; Where a search begins and ends

(ert-deftest romacs-search-abort-releases-a-resumed-narrowing ()
  (romacs-search-tests--live "猫 α\n猫 β\n猫 α\n"
    (push-mark (point-max) t t)
    (isearch-forward nil t)
    (romacs-search-tests--play "猫 TAB α C-r")
    (let* ((session romacs-search--session)
           (origin (romacs-search-session-origin session))
           (markers (list (plist-get origin :point) (plist-get origin :start) (plist-get origin :mark)
                          (romacs-search-session-here session) (romacs-search-session-base session))))
      (with-isearch-suspended
       (should (eq session romacs-search--suspended))
       (should (cl-every #'marker-buffer markers)))
      (should (eq session romacs-search--session))
      (should (romacs-search--pending-p session))
      (should (romacs-search-tests--quits-p (romacs-search-abort)))
      (should-not (cl-some #'marker-buffer markers))
      (should-not (romacs-search-session-timer session))
      ;; A slice of the search given up moves nothing in the next.
      (isearch-forward nil t)
      (romacs-search-tests--play "β")
      (romacs-search--work session)
      (should (equal '(8 "β") (list (point) isearch-string))))))

(ert-deftest romacs-search-a-search-inside-a-suspended-one-is-its-own ()
  (romacs-search-tests--with "a foo foo"
    (goto-char 2)
    (isearch-forward nil t)
    (isearch-yank-string "foo")
    (with-isearch-suspended
     (with-temp-buffer
       (insert "bar bar")
       (save-window-excursion
         (switch-to-buffer (current-buffer))
         (goto-char 1)
         (isearch-forward nil t)
         (isearch-yank-string "bar")
         (should romacs-search--session)
         (isearch-done)
         (setq isearch-new-string "foo" isearch-new-message "foo"))))
    (should isearch-mode)
    (should (romacs-search-tests--quits-p (romacs-search-abort)))
    (should (= 2 (point)))
    (should-not romacs-search--suspended)))

(ert-deftest romacs-search-resumes-in-the-window-it-is-in ()
  (romacs-search-tests--live "foo\nfoo\nfoo\n"
    (let ((first (selected-window)) (second (split-window)))
      (isearch-forward nil t)
      (isearch-yank-string "foo")
      (with-isearch-suspended (select-window second))
      (romacs-search-open)
      (romacs-search-next)
      (should (equal (list second 8 4) (list (selected-window) (window-point second) (window-point first))))
      (should (romacs-search-tests--quits-p (romacs-search-abort)))
      (should (= 1 (window-point first))))))

(ert-deftest romacs-search-ends-with-its-buffer-and-with-the-mode ()
  "No timer, hook or marker is left, and what a late timer calls does nothing."
  (cl-flet ((left (session)
              (list romacs-search--session romacs-search--suspended
                    (cl-remove-if-not (lambda (timer) (memq session (timer--args timer)))
                                      (append timer-list timer-idle-list))
                    (marker-buffer (romacs-search-session-here session))
                    (memq #'romacs-search--before-redisplay pre-redisplay-functions)
                    (memq #'romacs-search--before-command pre-command-hook)
                    (memq #'romacs-search--close kill-buffer-hook))))
    (dolist (end (list #'isearch-done
                       (lambda () (romacs-search-mode -1))
                       (lambda () (kill-buffer (current-buffer)))
                       (lambda () (with-isearch-suspended (romacs-search-mode -1)))))
      (romacs-search-tests--live "foo foo"
        (let ((romacs-search-floater 'pause))
          (isearch-forward nil t)
          (isearch-yank-string "foo"))
        (let ((session romacs-search--session))
          (should (timerp (romacs-search-session-timer session)))
          (should (timerp (romacs-search-session-pause session)))
          (funcall end)
          (should (equal (make-list 7 nil) (left session)))
          (romacs-search--work session)
          (romacs-search--faces session)
          (romacs-search--pause session))))))

(ert-deftest romacs-search-leaves-a-window-that-went-away-alone ()
  (romacs-search-tests--live "foo a\nfoo b\n"
    (let ((window (split-window)))
      (select-window window)
      (goto-char 1)
      (isearch-forward nil t)
      (romacs-search-tests--play "foo TAB b")
      (delete-window window)
      (let ((point (point)))
        (romacs-search--work romacs-search--session)
        (should (= point (point)))))))

(ert-deftest romacs-search-leaves-other-searches-to-isearch ()
  (require 'misearch)
  (pcase-dolist (`(,name ,followed ,prepare)
                 `(("plain" t ignore)
                   ("a search function" nil
                    ,(lambda () (setq-local isearch-search-fun-function (lambda () #'search-forward))))
                   ("a list" nil romacs-list-mode)
                   ("its own states" nil
                    ,(lambda () (add-hook 'isearch-mode-hook
                                          (lambda () (setq-local isearch-push-state-function #'ignore)) nil t)))
                   ("translated input" nil
                    ,(lambda () (with-no-warnings
                                  (setq-local translation-table-for-input (make-char-table 'translation-table)))))
                   ("many buffers" nil
                    ,(lambda () (setq-local multi-isearch-next-buffer-function (lambda (_ _) (current-buffer)))))
                   ("plain again" t ignore)))
    (romacs-search-tests--with "foo"
      (funcall prepare)
      (isearch-forward nil t)
      (should (equal (list name followed) (list name (and romacs-search--session t)))))))

(defvar romacs-search-tests--history nil)

(ert-deftest romacs-search-minibuffer-history-is-isearch-s ()
  (romacs-search-tests--with "text"
    (let* ((sessions nil) (read nil) (romacs-search-tests--history (list "alpha" "beta gamma"))
           (isearch-update-post-hook (cons (lambda () (push romacs-search--session sessions)) isearch-update-post-hook)))
      (local-set-key [f9] (lambda () (interactive)
                            (setq read (read-from-minibuffer "x: " nil nil nil 'romacs-search-tests--history))))
      (execute-kbd-macro (kbd "<f9> C-r g a m RET RET"))
      (should (equal "beta gamma" read))
      (should (equal '(nil) (delete-dups sessions))))))

(ert-deftest romacs-search-mode-off-is-as-before ()
  "The mode's keys are gone when it is off, and a key bound meanwhile stays."
  (let ((was romacs-search-mode))
    (cl-flet ((bound () (mapcar (lambda (key) (lookup-key isearch-mode-map key))
                                (list "\C-g" "\t" "\C-n" "\C-p" [down] [up] "a" [remap isearch-cancel]
                                      [remap isearch-printing-char]))))
      (unwind-protect
          (progn
            (romacs-search-mode -1)
            (let ((before (bound)))
              (romacs-search-mode 1)
              (romacs-search-mode -1)
              (should (equal before (bound))))
            (romacs-search-mode 1)
            (define-key isearch-mode-map "\C-n" #'ignore)
            (romacs-search-mode -1)
            (should (eq #'ignore (lookup-key isearch-mode-map "\C-n"))))
        (define-key isearch-mode-map "\C-n" nil t)
        (when was (romacs-search-mode 1))))))

;;; When the floater shows

(ert-deftest romacs-search-always-shows-as-matches-come-but-not-in-a-macro ()
  (pcase-dolist (`(,defining ,shows) '((t nil) (nil t)))
    (romacs-search-tests--live "foo\nfoo\n"
      (let ((romacs-search-floater 'always) (defining-kbd-macro defining))
        (isearch-forward nil t)
        (isearch-yank-string "foo")
        (romacs-search-tests--slices)
        (should (equal (list defining shows)
                       (list defining (romacs-search-session-active romacs-search--session))))))))

(ert-deftest romacs-search-pause-shows-only-what-is-out-of-sight ()
  "A pause in a text that just changed asks again."
  (pcase-dolist (`(,text ,shows) `((,(concat "foo\nfoo\n" (make-string 200 ?\n)) nil)
                                   (,(concat "foo\n" (make-string 200 ?\n) "foo\n") t)))
    (romacs-search-tests--live text
      (let ((romacs-search-floater 'pause))
        (cl-letf (((symbol-function 'window-end) (lambda (&rest _) 100)))
          (isearch-forward nil t)
          (isearch-yank-string "foo")
          (romacs-search-tests--slices)
          (romacs-search-tests--write nil 0 "x")
          (let* ((session romacs-search--session) (first (romacs-search-session-pause session)))
            (romacs-search-tests--busy (romacs-search-tests--fire first))
            (should-not (romacs-search-session-active session))
            (romacs-search-tests--slices)
            (should-not (eq first (romacs-search-session-pause session)))
            (romacs-search-tests--fire (romacs-search-session-pause session))
            (should (eq shows (romacs-search-session-active session)))))))))

(ert-deftest romacs-search-says-the-count ()
  (romacs-search-tests--live romacs-search-tests--text
    (let* ((isearch-lazy-count nil) (said nil)
           (lazy-count-update-hook (list (lambda () (push (list isearch-lazy-count-current isearch-lazy-count-total)
                                                          said)))))
      (isearch-forward nil t)
      (isearch-yank-string "foo")
      (romacs-search-tests--slices)
      ;; The text changes under it: the set starts over.
      (romacs-search-tests--write nil 0 "foo")
      (romacs-search-tests--play 'redisplay 'slices)
      (should (equal '((1 31) (1 30)) said)))))

;;; Rows

(ert-deftest romacs-search-rows-show-the-current-match-among-its-neighbours ()
  (romacs-search-tests--with romacs-search-tests--text
    (romacs-search-tests--session "foo"
      (pcase-dolist (`(,moves ,height ,first ,count ,current ,said)
                     ;; Moves from the last case on; the window's lines; the rows.
                     '((0 40 1 11 1 "1/30") (14 40 nil 11 15 "15/30") (0 8 nil 4 15 "15/30")))
        (dotimes (_ moves) (isearch-repeat-forward))
        (cl-letf (((symbol-function 'window-body-height) (lambda (&rest _) height)))
          (romacs-search-floater--scroll session)
          (let* ((rows (romacs-search-floater-rows session 40))
                 (at (cl-position-if #'romacs-search-floater-row-current rows))
                 (numbers (mapcar #'romacs-search-floater-row-number rows)))
            (should (equal (list current said) (list (nth at numbers) (romacs-search-floater--count session))))
            (should (equal (number-sequence (or first (car numbers)) (+ (or first (car numbers)) count -1)) numbers))
            (should (equal (format "line %d foo" current)
                           (substring-no-properties (romacs-search-floater-row-text (nth at rows)))))
            (when (= moves 14) (should (<= 2 at (- count 3))))))))))

(ert-deftest romacs-search-rows-keep-only-faces-and-mark-repeated-lines ()
  (romacs-search-tests--with "猫\t猫\n猫\n"
    (add-text-properties 1 4 '(face bold help-echo "unrelated"))
    (romacs-search-tests--session "猫"
      (let* ((rows (romacs-search-floater-rows session 40))
             (text (romacs-search-floater-row-text (car rows))))
        (should (equal '(nil t nil) (mapcar #'romacs-search-floater-row-repeat rows)))
        (should (equal "猫 猫" text))
        (should (equal 'bold (get-text-property 1 'face text)))
        (should-not (get-text-property 1 'help-echo text)))
      (romacs-search-next)
      (let ((row (cadr (romacs-search-floater-rows session 40))))
        (should (romacs-search-floater-row-current row))
        (should-not (romacs-search-floater-row-repeat row))
        (should (= 2 (romacs-search-floater-row-from row)))))))

(ert-deftest romacs-search-rows-cut-a-line-around-its-match ()
  "Long, wide and hidden lines alike."
  (pcase-dolist (`(,before ,after ,width ,hidden) `((,(make-string 500 ?x) ,(make-string 500 ?y) 60 nil)
                                                    (,(make-string 30 ?猫) ,(make-string 30 ?猫) 60 nil)
                                                    ("abcdefghijklmnopqrstuvwxyz " "" 24 t)))
    (romacs-search-tests--with (concat before "needle" after "\n")
      (let ((fold (make-overlay 1 (point-max))))
        (overlay-put fold 'isearch-open-invisible #'delete-overlay)
        (overlay-put fold 'isearch-open-invisible-temporary #'ignore)
        (overlay-put fold 'invisible hidden)
        (romacs-search-tests--session "needle"
          (overlay-put fold 'invisible hidden)
          (let* ((row (car (romacs-search-floater-rows session width)))
                 (text (substring-no-properties (romacs-search-floater-row-text row)))
                 (line (romacs-search-floater--line row 1 width)))
            (should (equal (list before "needle")
                           (list before (substring text (romacs-search-floater-row-from row)
                                                   (romacs-search-floater-row-to row)))))
            (should (string-search "needle" line))
            (should (<= (length text) (+ width 4)))
            (should (<= (string-width line) (1+ width)))))))))

(ert-deftest romacs-search-rows-say-what-a-match-is-in ()
  (romacs-search-tests--with "foo\n(defun alpha ()\n  (foo))\n\n(cl-defun beta ()\n  (foo))\n"
    (emacs-lisp-mode)
    (romacs-search-tests--session "foo"
      (pcase-dolist (`(,width . ,contexts) '((80 nil "alpha" "beta") (40 nil nil nil)))
        (should (equal contexts (mapcar #'romacs-search-floater-row-context
                                        (romacs-search-floater-rows session width)))))))
  ;; Its heading is looked for 20000 characters up; a long line leaves it 12 columns.
  (pcase-dolist (`(,above ,after ,context ,columns)
                 '((19000 0 "a-name-of-thirty-columns-in-all" 26) (19000 100 "a-name-of-thirty-columns-in-all" 14)
                   (21000 0 nil 0)))
    (romacs-search-tests--with (concat "(defun a-name-of-thirty-columns-in-all ()\n" (make-string above ?\n)
                                       "  foo" (make-string after ?x) ")\n")
      (emacs-lisp-mode)
      (romacs-search-tests--session "foo"
        (let ((row (car (romacs-search-floater-rows session 80))))
          (should (equal (list above after context columns)
                         (list above after (romacs-search-floater-row-context row)
                               (romacs-search-floater-row-columns row)))))))))

(ert-deftest romacs-search-head-is-as-wide-as-asked ()
  (should (equal '("999999" "1.0M" "12.5M") (mapcar #'romacs-search-floater--number '(999999 1000000 12500000))))
  (romacs-search-tests--with romacs-search-tests--text
    (romacs-search-tests--session "foo"
      (should (equal (concat "foo" (make-string 23 ?\s) "1/30")
                     (substring-no-properties (romacs-search-floater--head session 30))))
      (should (= 8 (string-width (romacs-search-floater--head session 8)))))))

(provide 'romacs-search-tests)
;;; romacs-search-tests.el ends here
