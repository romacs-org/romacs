;;; command-loop-tests.el --- GNU command loop parity -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Code:

(require 'ert)
(require 'cl-lib)

(defvar command-loop-tests--log nil)

(defmacro command-loop-tests--with-input (events &rest body)
  "Run BODY in an isolated buffer with EVENTS queued."
  (declare (indent 1) (debug (form body)))
  `(save-window-excursion
     (with-temp-buffer
       (set-window-buffer (selected-window) (current-buffer))
       (let ((unread-command-events ,events)
             (unread-input-method-events nil) (unread-post-input-method-events nil)
             (input-method-function nil) (keyboard-translate-table nil)
             (input-decode-map (make-sparse-keymap))
             (local-function-key-map (make-sparse-keymap))
             (key-translation-map (make-sparse-keymap))
             (overriding-local-map nil) (overriding-terminal-local-map nil)
             (pre-command-hook nil) (post-command-hook nil) (command-error-function nil)
             (this-command nil) (real-this-command nil) (this-original-command nil)
             (last-command nil) (real-last-command nil) (last-repeatable-command nil)
             (last-command-event nil) (deactivate-mark nil)
             (prefix-arg nil) (current-prefix-arg nil) (last-prefix-arg nil)
             (command-loop-tests--log nil))
         (use-local-map (make-sparse-keymap))
         (local-set-key [f12] #'exit-recursive-edit)
         (clear-this-command-keys t)
         (unwind-protect (progn ,@body)
           (clear-this-command-keys t))))))

;;;; Helpers

(defun command-loop-tests--note (entry)
  "Log ENTRY."
  (push entry command-loop-tests--log))

(defun command-loop-tests--session (&optional left)
  "Run the queued keys in a recursive edit, which leaves the events LEFT.
Return the log, oldest first."
  (recursive-edit)
  (should (equal unread-command-events left))
  (reverse command-loop-tests--log))

(defun command-loop-tests--install-reader ()
  "Install the reader's Lisp half now, as a VM's first read does, so an
override of one of its functions made after it is not undone by that read."
  (unless (fboundp 'romacs--clear-echo)
    (let ((unread-command-events (list ?z)))
      (read-event))
    (clear-this-command-keys)))

(defun command-loop-tests--queues ()
  "Return the remaining events in read priority order."
  (list unread-post-input-method-events unread-command-events
        unread-input-method-events))

(defun command-loop-tests--read (reader)
  "Call READER and capture keys, queues and the latest lossage event."
  (let* ((value (funcall reader))
         (lossage (recent-keys)))
    (list value (this-command-keys-vector) (command-loop-tests--queues)
          (and (> (length lossage) 0) (aref lossage (1- (length lossage))))
          last-input-event)))

(defun command-loop-tests--key ()
  "Read a key sequence as a vector."
  (read-key-sequence-vector nil))

(defun command-loop-tests--assert-key (keys residue)
  "Assert translated KEYS and the remaining unread RESIDUE."
  (should (equal (command-loop-tests--key) keys))
  (should (equal (this-command-keys-vector) keys))
  (should (equal (command-loop-tests--queues) (list nil residue nil))))

(defun command-loop-tests--fallback ()
  (interactive)
  (command-loop-tests--note 'fallback))

(defun command-loop-tests--replacement ()
  (interactive)
  (command-loop-tests--note 'replacement))

(defun command-loop-tests--note-keys ()
  "Log command keys and raw keys at dispatch."
  (interactive)
  (command-loop-tests--note (list (this-command-keys-vector) (this-single-command-raw-keys))))

(defmacro command-loop-tests--watching (variable watcher &rest body)
  "Run BODY with the function WATCHER watching VARIABLE."
  (declare (indent 2) (debug (form form body)))
  `(let ((watcher ,watcher))
     (add-variable-watcher ,variable watcher)
     (unwind-protect (progn ,@body)
       (remove-variable-watcher ,variable watcher))))

;;;; Single events

(ert-deftest command-loop-tests-unread-wrappers ()
  "What a queued event is wrapped in says whether it is a command key and
recorded; none is translated by `keyboard-translate-table'."
  (command-loop-tests--with-input (list ?a (cons t ?b) (cons 'no-record ?c) (cons ?d 'disabled))
    (setq keyboard-translate-table (make-char-table 'keyboard-translate-table))
    (dolist (char '(?a ?b ?c ?d)) (aset keyboard-translate-table char ?z))
    (dolist (expected '((97 [97] (nil ((t . 98) (no-record . 99) (100 . disabled)) nil) 97 97)
                        (98 [97 98] (nil ((no-record . 99) (100 . disabled)) nil) 98 98)
                        (99 [97 98] (nil ((100 . disabled)) nil) 98 99)
                        (100 [97 98] (nil nil nil) 100 100)))
      (should (equal (command-loop-tests--read #'read-event) expected)))))

(ert-deftest command-loop-tests-source-priority ()
  (command-loop-tests--with-input (list ?b)
    (let ((unread-post-input-method-events (list (list ?a)))
          (unread-input-method-events (list (list ?c)))
          (input-method-function
           (lambda (event)
             (command-loop-tests--note event)
             (list (+ event 32)))))
      (should (equal (mapcar (lambda (_) (read-event nil t)) '(1 2 3))
                     '(97 130 131)))
      (should (equal (reverse command-loop-tests--log) '(98 99)))
      (should (equal (this-command-keys-vector) [97]))
      (should (equal (command-loop-tests--queues) '(nil nil nil))))))

(ert-deftest command-loop-tests-read-char ()
  "Each call reads one event of its queue, through the input method when
asked to inherit it.  A timed read is no command key."
  (pcase-dolist
      (`(,call ,events ,value ,keys ,left ,method)
       `(((read-char) (?a ?b) ?a [?a] (?b) nil)
         ((read-char nil nil 1) (?a ?b) ?a [] (?b) nil)
         ((read-char nil t) (?a ?b) ?A [?A] (?b) (?a))
         ((read-char) (f5 ?a) error [f5] (f5) nil)
         ((read-char nil nil 0.001) () nil [] () nil)
         ((read-char-exclusive) (?a ?b) ?a [?a] (?b) nil)
         ((read-char-exclusive) (f5 ?a ?b) ?a [f5] (?b) nil)
         ((read-char-exclusive nil t) (?a ?b) ?A [?A] (?b) (?a))
         ((read-char-exclusive nil nil 0.001) () nil [] () nil)
         ((read-event nil nil ,most-positive-fixnum) (?a ?b) ?a [] (?b) nil)
         ((read-event nil nil 1.0e+INF) (?a ?b) ?a [] (?b) nil)))
    (command-loop-tests--with-input (copy-sequence events)
      (setq input-method-function
            (lambda (event) (command-loop-tests--note event) (list (upcase event))))
      (should (equal (list call value keys (list nil left nil) method)
                     (list call (condition-case nil (eval call t) (error 'error))
                           (this-command-keys-vector) (command-loop-tests--queues)
                           command-loop-tests--log))))))

(ert-deftest command-loop-tests-input-method-retry ()
  (command-loop-tests--with-input (list ?a ?b)
    (let ((input-method-function
           (lambda (event)
             (command-loop-tests--note event)
             (and (= event ?b) (list ?z ?c)))))
      (should (equal (command-loop-tests--read (lambda () (read-event nil t 0.2)))
                     '(122 [] ((99) nil nil) 122 122)))
      (should (equal (command-loop-tests--read (lambda () (read-event nil t)))
                     '(99 [99] (nil nil nil) 122 99)))
      (should (equal (reverse command-loop-tests--log) '(97 98))))))

(ert-deftest command-loop-tests-input-method-tail ()
  "The events an input method returns after its first are queued as its
own list's tail, which `nconc' extends, or refuses."
  (command-loop-tests--with-input (list ?a)
    (let* ((reply (list 120 121))
           (input-method-function
            (lambda (_c) (setq unread-post-input-method-events (list 122)) reply)))
      (should (equal (list (read-event nil t) reply unread-post-input-method-events)
                     '(120 (120 121 122) (121 122))))))
  (let ((circular (list 121)))
    (setcdr circular circular)
    (pcase-dolist (`(,tail ,condition) `((bad wrong-type-argument) (,circular circular-list)))
      (command-loop-tests--with-input (list ?a)
        (let ((input-method-function (lambda (_c) (cons 120 tail))))
          (should (eq (car (should-error (read-event nil t))) condition)))))))

(ert-deftest command-loop-tests-quail-input-method ()
  (command-loop-tests--with-input (list ?' ?e 'f12)
    (activate-input-method "latin-1-prefix")
    (unwind-protect
        (progn
          (should (= (read-char nil t) ?é))
          (should (equal (this-command-keys-vector) [?é]))
          (should (equal unread-command-events '(f12))))
      (deactivate-input-method))))

(ert-deftest command-loop-tests-user-signal-during-timed-batch-read ()
  "A timed batch read dispatches a signal arriving after its first check."
  (command-loop-tests--with-input nil
    (let* ((seen nil)
           (special-event-map (make-sparse-keymap))
           (timer (run-at-time 0.01 nil #'signal-process (emacs-pid) 'sigusr1)))
      (unwind-protect
          (progn
            (define-key special-event-map [sigusr1]
                        (lambda () (interactive) (setq seen t)))
            (should-not (read-event nil nil 0.15))
            (should seen))
        (cancel-timer timer)))))

(ert-deftest command-loop-tests-timer-requeue-during-read ()
  "GNU translates a timed-wait requeue through keyboard-translate-table.
Romacs's read_char retries it through the unread branch."
  :expected-result (if (fboundp 'romacs--take-user-signal) :failed :passed)
  (command-loop-tests--with-input nil
    (let ((keyboard-translate-table (make-char-table 'keyboard-translate-table))
          (timer (run-at-time 0.01 nil
                              (lambda () (setq unread-command-events (list (cons t ?a)))))))
      (unwind-protect
          (progn
            (aset keyboard-translate-table ?a ?z)
            (should (equal (command-loop-tests--read (lambda () (read-event nil nil 0.2)))
                           '(122 [] (nil nil nil) 122 122))))
        (cancel-timer timer)))))

(ert-deftest command-loop-tests-command-keys-state ()
  (command-loop-tests--with-input (list ?a 'f6 'f12)
    (should (equal (read-key-sequence nil) "a"))
    (should (equal (this-command-keys) "a"))
    (should (equal (this-single-command-keys) [?a]))
    (should (equal (this-single-command-raw-keys) [?a]))
    (set--this-command-keys "b")
    (should (equal (this-command-keys-vector) [?b]))
    (should (equal (read-key-sequence-vector nil t) [f6]))
    (should (equal (this-command-keys-vector) [?b]))
    (clear-this-command-keys)
    (should (equal (this-command-keys-vector) []))
    (should (equal unread-command-events '(f12)))))

;;;; Keymaps

(defmacro command-loop-tests--twice (item &rest body)
  "Run BODY with ITEM bound to f5 in both parts of a composed map."
  (declare (indent 1))
  `(let* ((item ,item)
          (overriding-local-map (make-composed-keymap (list (list 'keymap (cons 'f5 item))
                                                            (list 'keymap (cons 'f5 item))))))
     ,@body))

(ert-deftest command-loop-tests-shared-menu-item ()
  "GNU calls the shared filter at both occurrences and uses the second result."
  (command-loop-tests--with-input (list 'f5)
    (let* ((hits 0) (filter (lambda (_) (and (= (cl-incf hits) 2) 'ignore))))
      (command-loop-tests--twice (list 'menu-item "x" 'ignore :filter filter)
        (should (equal (list (key-binding [f5]) hits) '(ignore 2)))
        (setq hits 0)
        (command-loop-tests--assert-key [f5] nil)
        (should (= hits 2))))))

(ert-deftest command-loop-tests-mutating-menu-item ()
  "GNU falls through once after a filter replaces its own binding, in the
reader and in `key-binding' alike."
  (dolist (reader '(t nil))
    (command-loop-tests--with-input (and reader (list 'f5 'f5 'f12))
      (let* ((binding (cons 'f5 nil))
             (high (list 'keymap binding (cons 'f12 'exit-recursive-edit)))
             (low (list 'keymap (cons 'f5 'command-loop-tests--fallback)))
             (overriding-local-map (make-composed-keymap (list high low))))
        (setcdr binding
                (list 'menu-item "x" 'ignore :filter
                      (lambda (_)
                        (command-loop-tests--note 'filter)
                        (setcdr binding 'command-loop-tests--replacement)
                        nil)))
        (if reader
            (should (equal (command-loop-tests--session) '(filter fallback replacement)))
          (should (eq (key-binding [f5]) 'command-loop-tests--fallback))
          (should (eq (key-binding [f5]) 'command-loop-tests--replacement))
          (should (equal command-loop-tests--log '(filter))))))))

(ert-deftest command-loop-tests-filter-changes-active-map ()
  (command-loop-tests--with-input (list 'f5 'f5 'f12)
    (let ((next (make-sparse-keymap)))
      (define-key next [f5] #'command-loop-tests--replacement)
      (define-key next [f12] #'exit-recursive-edit)
      (local-set-key [f5]
                     (list 'menu-item "x" 'ignore :filter
                           (lambda (_)
                             (command-loop-tests--note 'filter)
                             (setq overriding-local-map next)
                             'command-loop-tests--fallback)))
      (should (equal (command-loop-tests--session) '(filter fallback replacement))))))

(ert-deftest command-loop-tests-textual-key-description ()
  "GNU looks a one-string vector up as the key it describes.
Romacs walks the string as one event (ledger/divergences/VM2-KEYSEQ-TEXT1.md)."
  :expected-result (if (fboundp 'romacs--take-user-signal) :failed :passed)
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c x") 'command-loop-tests--normalized)
    (should (eq (lookup-key map ["C-c x"]) 'command-loop-tests--normalized))))

(ert-deftest command-loop-tests-translations ()
  "Rows: the events read, the bindings made, the keys returned, what is left
unread, whether shift was translated away, and the raw keys if others."
  (pcase-dolist
      (`(,name ,events ,bindings ,keys ,left ,shifted ,raw)
       `(("decoded escape" (27 ?O ?P f12) ((decode [27 ?O ?P] [f5]) (local [f5] ignore))
          [f5] (f12) nil [27 ?O ?P])
         ("a bound key is no function key" (f2 f12)
          ((local [f2] ignore) (function [f2] [f4]) (key [f4] [f5])) [f2] (f12) nil)
         ("an unbound one goes through both maps" (f93 f12)
          ((local [f5] ignore) (function [f93] [f4]) (key [f4] [f5])) [f5] (f12) nil [f93])
         ("a bound key is still translated" (f2 f12)
          ((local [f2] ignore) (function [f2] [f4]) (key [f2] [f5])) [f5] (f12) nil [f2])
         ("remapped to undefined is unbound" (f2 f12)
          ((local [f2] forward-char) (local [remap forward-char] undefined) (function [f2] [f5]))
          [f5] (f12) nil [f2])
         ("upcase" (3 ?A f12) ((local [3 ?a] ignore)) [3 ?a] (f12) t [3 ?A])
         ("shifted function key" (S-f5 f12) ((local [f5] ignore)) [f5] (f12) t [S-f5])
         ("shifted, then a function key" (S-backspace f12)
          ((local [127] ignore) (function [backspace] [127])) [127] (f12) t [S-backspace])
         ("after an unbound prefix" (f90 f91 f92 f12) ((key [f90 f93] [f5]) (key [f91 f92] [f6]))
          [f6] (f12) nil [f90 f91 f92])
         ("C-g" (7 f12) () [7] (f12) nil)
         ("a filter that signals" (f5 f12)
          ((local [f5] (menu-item "x" ignore :filter ,(lambda (_) (error "Filter"))))) [f5] (f12) nil)
         ("a function that changes the sequence" (f5 f12)
          ((key [f5] ,(lambda (_) (aset current-key-remap-sequence 0 'f7) [f6]))) [f6] (f12) nil [f5])))
    (ert-info (name)
      (command-loop-tests--with-input (copy-sequence events)
        (pcase-dolist (`(,map ,key ,binding) bindings)
          (define-key (pcase-exhaustive map
                        ('decode input-decode-map) ('function local-function-key-map)
                        ('key key-translation-map) ('local (current-local-map)))
                      key binding))
        (let (this-command-keys-shift-translated)
          (command-loop-tests--assert-key keys left)
          (should (equal (this-single-command-raw-keys) (or raw keys)))
          (should (eq this-command-keys-shift-translated shifted)))))))

(ert-deftest command-loop-tests-dont-downcase-last ()
  (command-loop-tests--with-input (list 3 ?A)
    (local-set-key [3 ?a] #'ignore)
    (let (this-command-keys-shift-translated)
      (should (equal (read-key-sequence-vector nil nil t) [3 ?A]))
      (should-not this-command-keys-shift-translated))))

(ert-deftest command-loop-tests-recent-keys-are-the-last-300 ()
  (command-loop-tests--with-input (number-sequence 1000 1309)
    (dotimes (_ 310) (read-event))
    (should (equal (append (recent-keys) nil) (number-sequence 1010 1309)))))

(ert-deftest command-loop-tests-input-method-takes-printing-bytes ()
  (command-loop-tests--with-input (list 31 32 126 127 128 255 256 65536)
    (let ((input-method-function (lambda (event) (command-loop-tests--note event) (list event))))
      (dotimes (_ 8) (read-event nil t))
      (should (equal (reverse command-loop-tests--log) '(32 126 128 255))))))

(ert-deftest command-loop-tests-translation-keys ()
  (command-loop-tests--with-input (list 'f5)
    (let (seen)
      (define-key key-translation-map [f5]
                  (lambda (_)
                    (setq seen (this-command-keys-vector))
                    [f6]))
      (should (equal (list (command-loop-tests--key) seen
                           (this-command-keys-vector))
                     '([f6] [f5] [f6])))
      (should (equal (command-loop-tests--queues) '(nil nil nil)))
      (should (eq (seq-elt (recent-keys) (1- (length (recent-keys)))) 'f5)))))

(ert-deftest command-loop-tests-translation-invalid ()
  (command-loop-tests--with-input (list 'f5 'f12)
    (define-key key-translation-map [f5] (lambda (_) 'invalid))
    (should-error (command-loop-tests--key))
    (should (equal (command-loop-tests--queues) '(nil (f12) nil)))
    (should (equal (this-command-keys-vector) [f5]))))

(ert-deftest command-loop-tests-composite-prefix-and-default ()
  (command-loop-tests--with-input (list 3 (cons t ?b) 3 (cons t ?a) 'f8 'f12)
    (let ((minor (make-sparse-keymap))
          (base (make-sparse-keymap)))
      (define-key minor [3 ?a] #'forward-char)
      (define-key base [3 ?a] #'backward-char)
      (define-key base [3 ?b] #'ignore)
      (define-key base [t] #'ignore)
      (let ((overriding-local-map (make-composed-keymap (list minor base))))
        (command-loop-tests--assert-key [3 ?b] '(3 (t . 97) f8 f12))
        (should (eq (key-binding [3 ?b]) 'ignore))
        (command-loop-tests--assert-key [3 ?a] '(f8 f12))
        (should (eq (key-binding [3 ?a]) 'forward-char))
        (command-loop-tests--assert-key [f8] '(f12))
        (should (eq (key-binding [f8] t) 'ignore))))))

(defun command-loop-tests--posn (position)
  "Return a synthetic position in the selected window at POSITION."
  (list (selected-window) position '(0 . 0) 0 nil position
        '(0 . 0) nil '(0 . 0) '(1 . 1)))

(ert-deftest command-loop-tests-mouse-fallbacks ()
  "GNU drops the unbound down event before reading the next key."
  (command-loop-tests--with-input nil
    (local-set-key [mode-line mouse-1] #'ignore)
    (local-set-key [mouse-9] #'ignore)
    (local-set-key [?a] #'ignore)
    (cl-letf (((get 'mouse-1 'event-kind) 'mouse-click)
              ((get 'drag-mouse-9 'event-kind) 'mouse-click)
              ((get 'down-mouse-9 'event-kind) 'mouse-click))
      (let* ((pos (command-loop-tests--posn 1))
             (click (list 'mouse-1 (command-loop-tests--posn 'mode-line)))
             (down (list 'down-mouse-9 pos))
             (drag (list 'drag-mouse-9 pos pos))
             (unread-command-events (list click down ?a drag 'f12)))
        (command-loop-tests--assert-key (vector 'mode-line click) (list down ?a drag 'f12))
        (command-loop-tests--assert-key [?a] (list drag 'f12))
        (should (equal (command-loop-tests--key) (vector (list 'mouse-9 pos))))
        (should (equal (this-command-keys-vector) (vector drag)))
        (should (equal unread-command-events '(f12)))))))

(ert-deftest command-loop-tests-delayed-switch-frame ()
  (command-loop-tests--with-input nil
    (local-set-key [3 ?a] #'ignore)
    (let* ((event (list 'switch-frame (selected-frame)))
           (unread-command-events (list 3 event (cons t ?a))))
      (command-loop-tests--assert-key [3 ?a] nil)
      (should (equal (command-loop-tests--read (lambda () (read-event nil nil 0.01)))
                     (list event [3 ?a] '(nil nil nil) 97 event))))))

;;;; Lisp inside a read

(defvar romacs--sequence-end-functions)
(defvar romacs--host-input)
(defvar romacs--prefix-help-functions)

(ert-deftest command-loop-tests-throw-from-reader ()
  "Lisp the reader calls can throw out of it; the next read starts anew."
  (let ((out (lambda (_) (throw 'escape 'out))))
    (pcase-dolist (`(,name ,map ,binding) `((translation ,(lambda () key-translation-map) ,out)
                                            (filter current-local-map (menu-item "x" ignore :filter ,out))))
      (ert-info ((symbol-name name))
        (command-loop-tests--with-input (list 'f5 'f6 'f12)
          (define-key (funcall map) [f5] binding)
          (should (eq (catch 'escape (command-loop-tests--key)) 'out))
          (command-loop-tests--assert-key [f6] '(f12)))))))

(ert-deftest command-loop-tests-reader-cleanup-after-throw ()
  (command-loop-tests--with-input (list 'f5 'f6 'f12)
    (define-key key-translation-map [f5] (lambda (_) (throw 'outer 'body)))
    (let* ((romacs (fboundp 'romacs--take-user-signal))
           (cleanup (lambda ()
                      (command-loop-tests--note 'cleanup)
                      (throw 'cleanup 'replacement)))
           (romacs--sequence-end-functions (and romacs (list cleanup))))
      (should (eq (catch 'outer
                    (catch 'cleanup
                      (unwind-protect (command-loop-tests--key)
                        (unless romacs (funcall cleanup)))))
                  'replacement)))
    (should (equal command-loop-tests--log '(cleanup)))
    (command-loop-tests--assert-key [f6] '(f12))))

(ert-deftest command-loop-tests-nested-read-in-translation ()
  "A read in a translation function sees the keys to translate, starts the
command keys anew unless told to go on, and leaves the outer read's alone."
  (dolist (continue '(nil t))
    (command-loop-tests--with-input (list 'f5 (cons t ?a) 'f12)
      (define-key key-translation-map [f5]
                  (lambda (_)
                    (garbage-collect)
                    (command-loop-tests--note (list (copy-sequence current-key-remap-sequence)
                                                    (read-key-sequence nil continue)
                                                    (this-command-keys-vector)))
                    [f6]))
      (command-loop-tests--assert-key [f6] '(f12))
      (should (equal command-loop-tests--log (list (list [f5] "a" (if continue [f5 ?a] [?a]))))))))

(ert-deftest command-loop-tests-nested-filter-and-gc ()
  (command-loop-tests--with-input (list 'f5 ?a 'f12)
    (local-set-key [f5]
                   (list 'menu-item "x" 'ignore :filter
                         (lambda (binding)
                           (garbage-collect)
                           (command-loop-tests--note (read-key-sequence nil))
                           binding)))
    (should (equal (command-loop-tests--key) [f5]))
    (should (equal (this-command-keys-vector) [?a]))
    (should (equal unread-command-events '(f12)))
    (should (equal command-loop-tests--log '("a")))))

(ert-deftest command-loop-tests-sequence-end-once ()
  "Each read whose sequence started runs `romacs--sequence-end-functions'
once, on every exit, nested reads included; a read that read nothing runs
none."
  (skip-unless (fboundp 'romacs--take-user-signal))
  (command-loop-tests--with-input (list 'f5 'f6 'f7 'f8 'f12)
    (let* ((count 0) (counts nil)
           (romacs--sequence-end-functions (list (lambda () (setq count (1+ count))))))
      (define-key key-translation-map [f6] (lambda (_) (throw 'escape 'translation)))
      (local-set-key [f5] #'ignore)
      (local-set-key [f7] (list 'menu-item "x" 'ignore :filter
                                (lambda (binding)
                                  (command-loop-tests--note (read-key-sequence-vector nil))
                                  binding)))
      (command-loop-tests--key)
      (push count counts)
      (should (eq (catch 'escape (command-loop-tests--key)) 'translation))
      (push count counts)
      (should (equal (command-loop-tests--key) [f7]))
      (push count counts)
      (let ((unread-command-events nil)
            (executing-kbd-macro "")
            (executing-kbd-macro-index 0))
        (should (equal (command-loop-tests--key) [])))
      (push count counts)
      (should (equal (reverse counts) '(1 2 4 4)))
      (should (equal command-loop-tests--log '([f8])))
      (should (equal unread-command-events '(f12))))))

(defvar command-loop-tests--minor-active nil)

(ert-deftest command-loop-tests-remap-after-translation-callout ()
  "The final remap reads the active maps as a translation function left them."
  (command-loop-tests--with-input (list 'f5 'f12)
    (let* ((map (make-sparse-keymap))
           (command-loop-tests--minor-active nil)
           (minor-mode-map-alist (list (cons 'command-loop-tests--minor-active map))))
      (define-key map [remap forward-char] #'command-loop-tests--replacement)
      (local-set-key [f5] #'forward-char)
      (define-key key-translation-map [f5]
                  (lambda (_) (setq command-loop-tests--minor-active t) nil))
      (should (equal (command-loop-tests--session) '(replacement))))))

(ert-deftest command-loop-tests-prefix-wait-keeps-follow-map ()
  "A prefix's maps are the ones taken when its first event came: a timer that
enables a minor mode during the wait for the next key changes nothing."
  (command-loop-tests--with-input (list 24)
    (local-set-key [24 ?a] #'command-loop-tests--fallback)
    (let* ((map (make-sparse-keymap))
           (command-loop-tests--minor-active nil)
           (minor-mode-map-alist
            (list (cons 'command-loop-tests--minor-active map))))
      (define-key map [24 ?a] #'command-loop-tests--replacement)
      (let ((timer (run-at-time 0.01 nil
                                (lambda ()
                                  (setq command-loop-tests--minor-active t
                                        unread-command-events (list (cons t ?a) 'f12))))))
        (unwind-protect
            (let ((post-command-hook
                   (list (lambda ()
                           (when this-command
                             (command-loop-tests--note (this-command-keys-vector)))))))
              (should (equal (command-loop-tests--session) '(fallback [24 97]))))
          (cancel-timer timer))))))

(ert-deftest command-loop-tests-prefix-wait-replays-after-buffer-switch ()
  "GNU handles the signal during the wait and discards the old prefix.
Romacs dispatches the signal, then replays the prefix in the new buffer."
  :expected-result (if (fboundp 'romacs--take-user-signal) :failed :passed)
  (command-loop-tests--with-input (list 24)
    (local-set-key [24 ?a] #'command-loop-tests--fallback)
    (let* ((other (generate-new-buffer " *command-loop-other*"))
           (special-event-map (make-sparse-keymap))
           (resume (lambda ()
                     (setq unread-command-events (list (cons t ?a) 'f12))))
           (signal-timer (run-at-time 0.01 nil #'signal-process (emacs-pid) 'sigusr1))
           (fallback-timer (run-at-time 0.2 nil resume)))
      (unwind-protect
          (progn
            (define-key special-event-map [sigusr1]
                        (lambda ()
                          (interactive)
                          (command-loop-tests--note 'signal)
                          (set-buffer other)
                          (funcall resume)))
            (with-current-buffer other
              (use-local-map (make-sparse-keymap))
              (local-set-key [24 ?a] #'command-loop-tests--replacement))
            (define-key key-translation-map [24 ?a]
                        (lambda (_)
                          (command-loop-tests--note (key-binding [24 ?a]))
                          [f6]))
            (should (equal (list (command-loop-tests--key) (this-command-keys-vector)
                                 unread-command-events (reverse command-loop-tests--log))
                           '([97] [97] (f12) (signal)))))
        (cancel-timer signal-timer)
        (cancel-timer fallback-timer)
        (kill-buffer other)))))

(ert-deftest command-loop-tests-prefix-help ()
  "GNU runs prefix-help-command with the prefix and raw help key.
Beta's romacs--read-key-sequence fails to dispatch the help command in this batch fixture."
  :expected-result (if (fboundp 'romacs--take-user-signal) :failed :passed)
  (command-loop-tests--with-input (list 'f5 8 'f12)
    (local-set-key [f5 ?a] #'ignore)
    (let ((prefix-help-command #'command-loop-tests--note-keys)
          (help-char 8))
      (should (equal (command-loop-tests--session) '(([f5] [f5 8])))))))

(ert-deftest command-loop-tests-click-remap-point-maps ()
  "A click's final remap reads point's maps, not the click's (keyboard.c:11866)."
  (pcase-dolist (`(,point ,expected) '((2 replacement) (3 fallback)))
    (command-loop-tests--with-input nil
      (insert "xyz")
      (goto-char point)
      (let ((map (make-sparse-keymap)) (event (list 'mouse-1 (command-loop-tests--posn 1))))
        (define-key map [mouse-1] #'forward-char)
        (define-key map [remap forward-char] #'command-loop-tests--replacement)
        (put-text-property 1 2 'keymap map)
        (local-set-key [remap forward-char] #'command-loop-tests--fallback)
        (cl-letf (((get 'mouse-1 'event-kind) 'mouse-click))
          (should (eq (key-binding (vector event) nil t) 'forward-char))
          (setq unread-command-events (list event 'f12))
          (should (equal (cons point (command-loop-tests--session)) (list point expected))))))))

(ert-deftest command-loop-tests-click-remap-other-buffer ()
  "GNU remaps a click by point's maps in the clicked window's buffer.
Beta's reader remaps it in the reading buffer; fixed in C5."
  :expected-result (if (fboundp 'romacs--take-user-signal) :failed :passed)
  (command-loop-tests--with-input nil
    (let ((other (generate-new-buffer " *command-loop-click*")))
      (unwind-protect
          (let ((window (split-window nil nil t))
                (map (make-sparse-keymap)))
            (define-key map [mouse-1] #'forward-char)
            (with-current-buffer other
              (use-local-map (make-sparse-keymap))
              (local-set-key [remap forward-char] #'command-loop-tests--replacement)
              (insert "xyz")
              (put-text-property 1 2 'keymap map)
              (goto-char 3))
            (local-set-key [remap forward-char] #'command-loop-tests--fallback)
            (set-window-buffer window other)
            (cl-letf (((get 'mouse-1 'event-kind) 'mouse-click))
              (let ((unread-command-events
                     (list (list 'mouse-1 (list window 1 '(0 . 0) 0 nil 1 '(0 . 0) nil '(0 . 0) '(1 . 1)))
                           'f12)))
                (recursive-edit)))
            (should (equal command-loop-tests--log '(replacement))))
        (kill-buffer other)))))

;;;; Commands

(ert-deftest command-loop-tests-recursive-exits ()
  (command-loop-tests--with-input (list 'f5 'f6 'f12)
    (cl-letf (((symbol-function 'my-outer)
               (lambda () (interactive)
                 (command-loop-tests--note (list 'outer-start (recursion-depth)))
                 (recursive-edit)
                 (command-loop-tests--note (list 'outer-end (recursion-depth)))))
              ((symbol-function 'my-inner)
               (lambda () (interactive)
                 (command-loop-tests--note (list 'inner (recursion-depth)))
                 (exit-recursive-edit))))
      (local-set-key [f5] 'my-outer)
      (local-set-key [f6] 'my-inner)
      (let ((post-command-hook
             (list (lambda ()
                     (command-loop-tests--note (list 'post this-command (recursion-depth)))))))
        (command-loop-tests--session))
      (should (equal (reverse command-loop-tests--log)
                     '((post nil 1) (outer-start 1) (post my-outer 2)
                       (inner 2) (outer-end 1) (post my-inner 1)))))))

(ert-deftest command-loop-tests-abort-quits-the-edit ()
  (command-loop-tests--with-input (list 'f5 'f12)
    (local-set-key [f5] #'abort-recursive-edit)
    (should (eq (condition-case nil (recursive-edit) (quit 'quit)) 'quit))
    (should (equal unread-command-events '(f12)))))

(ert-deftest command-loop-tests-errors-are-reported ()
  "An error, a quit and a throw to no tag each go to `command-error-function'
with the command's name, before `post-command-hook', and the loop goes on."
  (command-loop-tests--with-input (list 'f5 'f6 'f7 'f8 'f12)
    (local-set-key [f5] 'my-bad)
    (local-set-key [f6] #'keyboard-quit)
    (local-set-key [f7] 'my-throw)
    (local-set-key [f8] #'command-loop-tests--fallback)
    (cl-letf (((symbol-function 'my-bad) (lambda () (interactive) (car (identity 1))))
              ((symbol-function 'my-throw) (lambda () (interactive) (throw 'missing 'value)))
              (command-error-function
               (lambda (data _context signal)
                 (command-loop-tests--note (list 'report data signal this-command (this-command-keys-vector)))))
              (post-command-hook
               (list (lambda ()
                       (command-loop-tests--note (list 'post this-command last-command (recursion-depth)))))))
      (should (equal (command-loop-tests--session)
                     '((post nil nil 1)
                       (report (wrong-type-argument listp 1) my-bad my-bad [f5]) (post my-bad nil 1)
                       (report (quit) nil keyboard-quit [f6]) (post keyboard-quit my-bad 1)
                       (report (no-catch missing value) my-throw my-throw [f7]) (post my-throw keyboard-quit 1)
                       fallback (post command-loop-tests--fallback my-throw 1)))))))

(ert-deftest command-loop-tests-report-signal-escapes-edit ()
  "keyboard.c cmd_error is command_loop_2's handler: a signal out of it leaves the edit."
  (command-loop-tests--with-input (list 'f5 'f12)
    (local-set-key [f5] (lambda () (interactive) (command-loop-tests--note 'boom) (error "boom")))
    (let ((post-command-hook (list (lambda () (command-loop-tests--note (list 'post this-command)))))
          ;; Signals only the first time: a handler that also covered the
          ;; report would report again and run on, not loop forever.
          (command-error-function (lambda (&rest _)
                                    (let ((first (not (memq 'report command-loop-tests--log))))
                                      (command-loop-tests--note 'report)
                                      (when first (error "in report"))))))
      (condition-case err (recursive-edit)
        (error (command-loop-tests--note (list 'outer err)))))
    (should (equal (reverse command-loop-tests--log) '((post nil) boom report (outer (error "in report")))))
    (should (equal unread-command-events '(f12)))))

(ert-deftest command-loop-tests-entry-resets ()
  (command-loop-tests--with-input (list ?a 'f12)
    (let* ((prefix-arg '(4))
           (last-prefix-arg '(16))
           (deactivate-mark t)
           (state (lambda ()
                    (list prefix-arg last-prefix-arg deactivate-mark
                          (this-command-keys-vector))))
           (post-command-hook (list (lambda () (command-loop-tests--note (funcall state))))))
      (should (eq (read-event) ?a))
      (should (equal (funcall state) '((4) (16) t [97])))
      (should (equal (command-loop-tests--session) '((nil nil nil [])))))))

(defun command-loop-tests--car-error ()
  (interactive)
  (car (identity 1)))

(ert-deftest command-loop-tests-debugger-command-frames ()
  (command-loop-tests--with-input (list 'f5 'f12)
    (local-set-key [f5] #'command-loop-tests--car-error)
    (let ((debug-on-error t)
          (debugger
           (lambda (&rest _)
             (let ((frames (mapcar #'cadr (backtrace-frames))))
               (throw 'debugged (memq 'car frames))))))
      (let ((frames (catch 'debugged (recursive-edit))))
        (should (equal (seq-take frames 2) '(car command-loop-tests--car-error)))
        (should (memq 'command-execute frames))))
    (should (equal unread-command-events '(f12)))))

(ert-deftest command-loop-tests-prefix-arguments ()
  (dolist (case (list (cons '(21) '(4)) (cons '(21 21) '(16))
                      (cons '(21 53) 5) (cons (list (aref (kbd "M-5") 0)) 5)
                      (cons '(21 45) '-) (cons (list (aref (kbd "M--") 0)) '-)
                      (cons '(21 45 21) '(-4))))
    (ert-info ((format "%S" (car case)))
      (command-loop-tests--with-input (append (car case) '(f5 f12))
        (let ((state (lambda () (list prefix-arg current-prefix-arg last-prefix-arg
                                      (this-command-keys-vector))))
              (arg (cdr case)))
          (local-set-key [f5] #'command-loop-tests--note-keys)
          (let ((pre-command-hook
                 (list (lambda ()
                         (when (eq this-command 'command-loop-tests--note-keys)
                           (command-loop-tests--note (cons 'pre (funcall state)))))))
                (post-command-hook
                 (list (lambda ()
                         (when (eq this-command 'command-loop-tests--note-keys)
                           (command-loop-tests--note (cons 'post (funcall state))))))))
            (recursive-edit))
          (should (equal (reverse command-loop-tests--log)
                         (list (list 'pre arg nil nil [f5])
                               '([f5] [f5]) (list 'post nil arg arg [f5]))))
          (should-not prefix-arg)
          (should-not unread-command-events))))))

(ert-deftest command-loop-tests-command-rotation ()
  (command-loop-tests--with-input (list 'f5 'f6 'f12)
    (local-set-key [f5] #'forward-char)
    (local-set-key [remap forward-char] #'command-loop-tests--note-keys)
    (local-set-key [f6] #'ignore)
    (let ((pre-command-hook
           (list (lambda ()
                   (command-loop-tests--note (list this-original-command this-command real-this-command
                                                   last-command real-last-command last-repeatable-command)))))
          (post-command-hook
           (list (lambda ()
                   (when (eq this-command 'command-loop-tests--note-keys)
                     (setq this-command 'changed))))))
      (should (equal (command-loop-tests--session)
                     '((forward-char command-loop-tests--note-keys command-loop-tests--note-keys nil nil nil)
                       ([f5] [f5])
                       (ignore ignore ignore changed command-loop-tests--note-keys command-loop-tests--note-keys)
                       (exit-recursive-edit exit-recursive-edit exit-recursive-edit ignore ignore ignore)))))))

(ert-deftest command-loop-tests-deactivate-mark-after-read ()
  (command-loop-tests--with-input (list 'f5 'f12)
    (define-key key-translation-map [f5] (lambda (_) (setq deactivate-mark t) [f6]))
    (local-set-key [f6] #'ignore)
    (let ((pre-command-hook
           (list (lambda () (command-loop-tests--note (list deactivate-mark (this-command-keys-vector)))))))
      (should (equal (command-loop-tests--session) '((nil [f6]) (nil [f12])))))))

(ert-deftest command-loop-tests-nil-this-command ()
  (command-loop-tests--with-input (list 'f5 'f12)
    (local-set-key [f5] #'command-loop-tests--note-keys)
    (let ((pre-command-hook
           (list (lambda ()
                   (when (eq last-command-event 'f5) (setq this-command nil)))))
          (post-command-hook
           (list (lambda ()
                   (when (eq last-command-event 'f5)
                     (command-loop-tests--note (list this-command real-this-command (this-command-keys-vector))))))))
      (should (equal (command-loop-tests--session) '((nil command-loop-tests--note-keys [f5])))))))

(ert-deftest command-loop-tests-kboard-let-recursive ()
  (command-loop-tests--with-input (list 'f5 'f12)
    (local-set-key [f5] #'ignore)
    (setq last-command 'outside)
    (let ((last-command 'inside)
          (post-command-hook
           (list (lambda () (command-loop-tests--note (list last-command this-command))))))
      (recursive-edit)
      (should (equal (reverse command-loop-tests--log) '((inside nil) (nil ignore))))
      (should (eq last-command 'ignore)))
    (should (eq last-command 'outside))
    (should-not unread-command-events)))

(ert-deftest command-loop-tests-cons-command-repeatability ()
  (command-loop-tests--with-input nil
    (cl-letf (((get 'mouse-1 'event-kind) 'mouse-click))
      (local-set-key [f5] #'ignore)
      (local-set-key [mouse-1] #'command-loop-tests--note-keys)
      (let* ((event (list 'mouse-1 (command-loop-tests--posn 1)))
             (unread-command-events (list 'f5 event 'f12))
             (pre-command-hook
              (list (lambda ()
                      (when (eq this-command 'exit-recursive-edit)
                        (command-loop-tests--note (list last-command last-repeatable-command)))))))
        (should (equal (command-loop-tests--session)
                       (list (list (vector event) (vector event))
                             '(command-loop-tests--note-keys ignore))))))))

;;;; Hooks

(ert-deftest command-loop-tests-hook-local-splice-and-failure ()
  (command-loop-tests--with-input (list 'f5 'f5 'f12)
    (local-set-key [f5] #'ignore)
    (let* ((failed (lambda ()
                     (command-loop-tests--note 'failed)
                     (error "hook failure")))
           (normal (lambda () (command-loop-tests--note 'default)))
           (pre-command-hook (list failed normal)))
      (setq-local pre-command-hook
                  (list (lambda () (command-loop-tests--note 'before))
                        t (lambda () (command-loop-tests--note 'after))))
      (recursive-edit)
      (should (equal (reverse command-loop-tests--log)
                     '(before failed default after before default after before default after)))
      (should (equal (default-value 'pre-command-hook) (list normal)))
      (should-not unread-command-events))))

(ert-deftest command-loop-tests-quit-from-hook ()
  (command-loop-tests--with-input (list 'f5 'f12)
    (local-set-key [f5] #'ignore)
    (let ((pre-command-hook (list (lambda () (command-loop-tests--note 'pre) (signal 'quit nil))))
          (command-error-function
           (lambda (data _context signal)
             (command-loop-tests--note (list data signal (this-command-keys-vector))))))
      (should (equal (command-loop-tests--session) '(pre))))))

(ert-deftest command-loop-tests-throw-from-hook ()
  (command-loop-tests--with-input (list 'f5 'f12)
    (local-set-key [f5] #'ignore)
    (let ((pre-command-hook (list (lambda () (throw 'escape (this-command-keys-vector))))))
      (should (equal (catch 'escape (recursive-edit)) [f5])))
    (should (equal unread-command-events '(f12)))
    (should (zerop (recursion-depth)))))

;;;; Keyboard macros

(ert-deftest command-loop-tests-macro-string-and-vector ()
  (command-loop-tests--with-input nil
    (local-set-key (kbd "M-a") #'command-loop-tests--note-keys)
    (local-set-key [f5] #'command-loop-tests--note-keys)
    (execute-kbd-macro (unibyte-string #xe1))
    (execute-kbd-macro [f5] 2)
    (should (equal (reverse command-loop-tests--log)
                   (list (list (vector (aref (kbd "M-a") 0))
                               (vector (aref (kbd "M-a") 0)))
                         '([f5] [f5]) '([f5] [f5]))))
    (should (equal (command-loop-tests--queues) '(nil nil nil)))))

(ert-deftest command-loop-tests-macro-loopfunc-and-termination ()
  (command-loop-tests--with-input nil
    (local-set-key [f5] #'command-loop-tests--note-keys)
    (let ((attempts 0)
          (kbd-macro-termination-hook
           (list (lambda () (command-loop-tests--note 'termination)))))
      (execute-kbd-macro [f5] 0 (lambda () (< (cl-incf attempts) 3)))
      (should (= attempts 3))
      (should (equal (reverse command-loop-tests--log)
                     '(([f5] [f5]) ([f5] [f5]) termination)))
      (should-not executing-kbd-macro))))

(ert-deftest command-loop-tests-macro-reader-exhaustion ()
  (command-loop-tests--with-input nil
    (local-set-key [f5]
                   (lambda ()
                     (interactive)
                     (let ((unread-command-events (list ?a)))
                       (command-loop-tests--note (list (read-key-sequence nil)
                                                       (read-key-sequence nil)
                                                       (read-key-sequence-vector nil)
                                                       (command-loop-tests--queues))))))
    (execute-kbd-macro [f5])
    (should (equal command-loop-tests--log '(("a" "" [] (nil nil nil)))))))

(ert-deftest command-loop-tests-macro-error ()
  (command-loop-tests--with-input nil
    (local-set-key [f5] (lambda () (interactive)
                          (command-loop-tests--note 'command)
                          (error "audit")))
    (let ((command-error-function (lambda (&rest _) (command-loop-tests--note 'report)))
          (post-command-hook
           (list (lambda () (command-loop-tests--note (list 'post this-command))))))
      (condition-case err (execute-kbd-macro [f5])
        (error (command-loop-tests--note (list 'caller (car err))))))
    (should (equal (reverse command-loop-tests--log) '((post nil) command (caller error))))
    (should-not unread-command-events)))

(ert-deftest command-loop-tests-macro-minibuffer-quit ()
  (command-loop-tests--with-input nil
    (local-set-key [f5] (lambda () (interactive) (signal 'minibuffer-quit nil)))
    (local-set-key [f6] #'command-loop-tests--note-keys)
    (let ((command-error-function
           (lambda (data _context _signal) (command-loop-tests--note data))))
      (execute-kbd-macro [f5 f6]))
    (should (equal (reverse command-loop-tests--log)
                   '((minibuffer-quit) ([f6] [f6]))))
    (should-not executing-kbd-macro)))

(ert-deftest command-loop-tests-macro-definition ()
  "A macro being defined takes the prefix keys and the key that plays
another, and neither the key that ends it nor what the other plays."
  (command-loop-tests--with-input (list 'f5 21 53 'f6 'f7 'f8 'f12)
    (local-set-key [f5] #'start-kbd-macro)
    (local-set-key [f6] #'command-loop-tests--note-keys)
    (local-set-key [f7] (lambda ()
                          (interactive)
                          (let (unread-command-events) (execute-kbd-macro [f9]))))
    (local-set-key [f8] #'end-kbd-macro)
    (local-set-key [f9] #'command-loop-tests--note-keys)
    (let (last-kbd-macro)
      (should (equal (command-loop-tests--session) '(([f6] [f6]) ([f9] [f9]))))
      (should (equal (vconcat last-kbd-macro) [21 53 f6 f7]))
      (should-not defining-kbd-macro))))

;;;; Minibuffer

(ert-deftest command-loop-tests-minibuffer-command-keys ()
  (command-loop-tests--with-input nil
    (local-set-key
     [f5] (lambda ()
            (interactive)
            (let ((before (this-command-keys-vector))
                  (answer (read-from-minibuffer "Audit: ")))
              (command-loop-tests--note (list before answer (this-command-keys-vector))))))
    (execute-kbd-macro [f5 ?a 13])
    (should (equal command-loop-tests--log '(([f5] "a" [f5]))))
    (should-not unread-command-events)))

(ert-deftest command-loop-tests-recursive-minibuffer ()
  "An inner read restores the outer prompt before its command loop starts."
  (command-loop-tests--with-input (list ?\r ?b ?\r)
    (let* ((executing-kbd-macro t)
           (enable-recursive-minibuffers t)
           (minibuffer-completing-file-name t)
           (this-command 'outer)
           (minibuffer-history nil)
           (read-expression-history nil)
           (caller (selected-window))
           (minibuffer-setup-hook
            (list (lambda ()
                    (when (= (minibuffer-depth) 1)
                      (setq minibuffer-history-position 3)
                      (let ((this-command 'inner))
                        (command-loop-tests--note (read-string "Inner: " nil 'read-expression-history '("i"))))))))
           (minibuffer-exit-hook
            (list (lambda ()
                    (command-loop-tests--note (list (minibuffer-depth) (minibuffer-prompt)
                                                    (minibuffer-contents-no-properties) minibuffer-default
                                                    current-minibuffer-command minibuffer-completing-file-name
                                                    minibuffer-history-variable minibuffer-history-position
                                                    (eq caller (minibuffer-selected-window))))))))
      (setq-local minibuffer-history nil)
      (should (equal (read-from-minibuffer "Outer: " '("ac" . 2) nil nil nil "o") "abc"))
      (should (equal (reverse command-loop-tests--log)
                     '((2 "Inner: " "" ("i") inner nil read-expression-history 0 t)
                       "i" (1 "Outer: " "abc" "o" outer lambda minibuffer-history 3 t))))
      (should (equal read-expression-history '("i")))
      (should (equal minibuffer-history '("abc")))
      (should (eq minibuffer-completing-file-name t))
      (should-not unread-command-events))))

(ert-deftest command-loop-tests-minibuffer-quit-unwinds ()
  "C-g runs the exit hook before erasure and leaves the caller ready to read."
  (command-loop-tests--with-input (list ?x ?\C-g ?\r)
    (let* ((executing-kbd-macro t)
           (minibuffer-history nil)
           (minibuffer-default "caller")
           (current-prefix-arg '(4))
           (caller (current-buffer))
           (window (selected-window))
           prompt-buffer
           (minibuffer-exit-hook
            (list (lambda ()
                    (command-loop-tests--note (list (minibuffer-depth) (minibuffer-contents-no-properties)))
                    (setq prompt-buffer (current-buffer) deactivate-mark 'dont-save)))))
      (should (eq (condition-case err (read-string "Cancel: " nil nil "unused")
                    (quit (car err)))
                  'minibuffer-quit))
      (should (equal command-loop-tests--log '((1 "x"))))
      (should (zerop (buffer-size prompt-buffer)))
      (should (eq (buffer-local-value 'deactivate-mark prompt-buffer) 'dont-save))
      (should-not deactivate-mark)
      (should-not minibuffer-history)
      (should (eq caller (current-buffer)))
      (should (eq window (selected-window)))
      (should (equal current-prefix-arg '(4)))
      (should (equal minibuffer-default "caller"))
      (should (zerop (minibuffer-depth)))
      (should (equal (read-string "Again: " nil nil "fresh") "fresh"))
      (should (equal minibuffer-history '("fresh")))
      (should-not unread-command-events))))

;;;; Throws to top level, in a batch session of their own

(defun command-loop-tests--log-until-killed (keys)
  "Queue KEYS, f5 throwing to `top-level', and print the log when killed."
  (defalias 'my-top (lambda () (interactive)
                      (command-loop-tests--note 'my-top)
                      (top-level)))
  (global-set-key [f5] 'my-top)
  (global-set-key [f12] #'exit-recursive-edit)
  (setq command-loop-tests--log nil
        unread-command-events keys
        post-command-hook
        (list (lambda () (command-loop-tests--note (list 'post this-command (recursion-depth)))))
        kill-emacs-hook
        (list (lambda () (princ (format "KILL %S\n" (reverse command-loop-tests--log)))))))

(defun command-loop-tests--batch-top-level ()
  "Drive a top-level throw from batch startup."
  (command-loop-tests--log-until-killed (list 'f5 'f12))
  (setq top-level '(command-loop-tests--note 'top-level))
  (recursive-edit)
  (princ "LOAD RESUMED\n"))

(defun command-loop-tests--batch-two-top-level ()
  "Throw to `top-level' from batch startup, then again from the depth-0 loop."
  (command-loop-tests--log-until-killed (list 'f5))
  (when (fboundp 'romacs--command-loop-prologue)
    (fset 'romacs-turn-end (lambda (kind outcome)
                             (when (eq (car-safe outcome) 'throw)
                               (princ (format "TURN %S\n" (list kind outcome)))))))
  (top-level)
  (princ "LOAD RESUMED\n"))

(defconst command-loop-tests--file (or load-file-name buffer-file-name))

(ert-deftest command-loop-tests-batch-top-level ()
  "GNU reenters depth zero after the startup throw.  Its loop there runs
under its own top-level catch, and a throw out of it ends a batch session
normally (keyboard.c command_loop)."
  (pcase-dolist
      (`(,function ,status . ,lines)
       `((command-loop-tests--batch-top-level 255 "No recursive edit is in progress"
                                              "KILL ((post nil 1) my-top (post my-top 0))")
         (command-loop-tests--batch-two-top-level
          0 ,@(and (fboundp 'romacs--command-loop-prologue) '("TURN (command (throw top-level nil))"))
          "KILL ((post nil 0) my-top)")))
    ;; A throw to top level ends its session, so each row needs a process.
    (with-temp-buffer
      (let ((ended (apply #'call-process (expand-file-name invocation-name invocation-directory)
                          nil '(t t) nil
                          `(,@(and (fboundp 'romacs--take-user-signal) '("--loadup"))
                            "-Q" "--batch" "-l" ,command-loop-tests--file "-f" ,(symbol-name function)))))
        (should (equal (list function ended (split-string (buffer-string) "\n" t))
                       (list function status lines)))))))

;;;; Variable watchers: what Lisp sees of the reader's and the loop's writes

(ert-deftest command-loop-tests-step-watchers ()
  "The loop's and the reader's own writes are C's: only the command's `setq' reports."
  (pcase-dolist
      (`(,variable ,key ,command . ,expected)
       `((this-command f5 (lambda () (interactive) (setq this-command 'changed)) (changed set))
         (deactivate-mark f5 ,(lambda () (interactive) (setq deactivate-mark t)) (t set))
         (deactivate-mark f5 ignore)
         (num-input-keys f5 ignore)
         (this-command-keys-shift-translated
          S-f5 ,(lambda () (interactive) (command-loop-tests--note this-command-keys-shift-translated)) t)))
    (command-loop-tests--with-input (list key 'f12)
      (local-set-key [f5] command)
      (command-loop-tests--watching variable
          (lambda (_ value operation _) (command-loop-tests--note (list value operation)))
        (should (equal (cons variable (command-loop-tests--session)) (cons variable expected)))))))

(ert-deftest command-loop-tests-nested-read-in-remap-sequence-watcher ()
  "A read nested in a watcher of `current-key-remap-sequence' leaves the
translation it is bound for intact."
  (command-loop-tests--with-input (list 'f5 'f12)
    (let ((watch (lambda (&rest _)
                   (let ((unread-command-events (list ?z)))
                     (read-event nil nil 0)))))
      (define-key key-translation-map [f5] (lambda (_) [f6]))
      (add-variable-watcher 'current-key-remap-sequence watch)
      (unwind-protect
          (should (equal (command-loop-tests--key) [f6]))
        (remove-variable-watcher 'current-key-remap-sequence watch))
      (should (equal unread-command-events '(f12))))))

(ert-deftest command-loop-tests-nested-read-in-remapped-watcher ()
  "A read nested in a watcher of the reader's own result variable leaves
the keys it returns intact."
  (skip-unless (fboundp 'romacs--take-user-signal))
  (command-loop-tests--with-input (list ?a)
    (let ((watch (lambda (&rest _)
                   (let ((unread-command-events (list ?z)))
                     (read-event nil nil 0)))))
      (add-variable-watcher 'romacs--key-sequence-remapped watch)
      (unwind-protect
          (should (equal (romacs--read-key-sequence nil t nil) [97]))
        (remove-variable-watcher 'romacs--key-sequence-remapped watch)))))

(ert-deftest command-loop-tests-reader-writes-at-their-boundary ()
  "The count of input events is written before the event becomes a command
key or `last-input-event', as the Lisp reader wrote them."
  (skip-unless (fboundp 'romacs--take-user-signal))
  (command-loop-tests--with-input (list ?a)
    (let* ((last-input-event nil)
           (seen nil)
           (watch (lambda (&rest _) (push (list (this-command-keys-vector) last-input-event) seen))))
      (add-variable-watcher 'num-nonmacro-input-events watch)
      (unwind-protect (read-event)
        (remove-variable-watcher 'num-nonmacro-input-events watch))
      (should (equal seen '(([] nil)))))))

(ert-deftest command-loop-tests-escaped-reader-write-is-dropped ()
  "A watcher that throws out of a read's first write leaves the writes
after it undone, then and in the next read."
  (skip-unless (fboundp 'romacs--take-user-signal))
  (command-loop-tests--with-input (list ?a)
    (let* ((last-input-event nil)
           (log nil)
           (count (lambda (&rest _) (throw 'abort :abort)))
           (last (lambda (_ value &rest _) (push value log))))
      (add-variable-watcher 'num-nonmacro-input-events count)
      (add-variable-watcher 'last-input-event last)
      (unwind-protect
          (let ((first (list (catch 'abort (read-event)) (this-command-keys-vector) last-input-event log)))
            (remove-variable-watcher 'num-nonmacro-input-events count)
            (should (equal (append first (list (read-event nil nil 0) last-input-event log))
                           '(:abort [] nil nil nil nil nil))))
        (remove-variable-watcher 'num-nonmacro-input-events count)
        (remove-variable-watcher 'last-input-event last)))))

(ert-deftest command-loop-tests-prefix-help-keeps-command-keys ()
  "A taken prefix help key restores the command keys as they were, a read
the help function made in between included."
  (skip-unless (fboundp 'romacs--take-user-signal))
  (command-loop-tests--install-reader)
  (command-loop-tests--with-input nil
    (local-set-key [24 97] #'ignore)
    (let* ((queue (list 24 8 97))
           (log nil)
           (romacs--host-input t)
           (romacs--prefix-help-functions
            (list (lambda (_prefix _event)
                    (let ((unread-command-events (list 'f6)))
                      (push (read-key-sequence-vector nil) log))
                    t))))
      (cl-letf (((symbol-function 'romacs--read-host-event) (lambda (&rest _) (pop queue))))
        (should (equal (list (romacs--read-key-sequence nil t nil) (this-command-keys-vector)
                             (this-single-command-raw-keys) log)
                       '([24 97] [24 97] [24 97] ([f6]))))))))

(ert-deftest command-loop-tests-direct-read-prompt-before-key-reset ()
  "A direct read shows its prompt while the caller's command keys stand,
then starts its own."
  (skip-unless (fboundp 'romacs--take-user-signal))
  (command-loop-tests--with-input (list ?a)
    (set--this-command-keys "x")
    (let ((noninteractive nil)
          (seen nil))
      (cl-letf (((symbol-function 'message)
                 (lambda (&rest _) (push (this-command-keys-vector) seen) nil)))
        (should (equal (list (read-key-sequence-vector "Key: ") seen)
                       '([97] ([120]))))))))

(ert-deftest command-loop-tests-input-method-keys-saved-before-echo ()
  "An input method's call saves and empties the command keys before the
echo area is cleared for it, and puts them back after.  The message shows
from the watcher of the queue's pop, the write just before the method."
  (skip-unless (fboundp 'romacs--take-user-signal))
  (command-loop-tests--install-reader)
  (command-loop-tests--with-input nil
    (set--this-command-keys "x")
    (setq unread-command-events (list (cons t ?a)))
    ;; Batch keeps no message in the echo area: an interactive one does.
    (let* ((noninteractive nil)
           (seen nil)
           (method-keys nil)
           (input-method-function
            (lambda (c) (setq method-keys (this-command-keys-vector)) (list c)))
           (watch (lambda (_ _ operation _)
                    (when (eq operation 'set) (message "shown")))))
      (cl-letf* ((clear (symbol-function 'romacs--clear-echo))
                 ((symbol-function 'romacs--clear-echo)
                  (lambda () (push (this-command-keys-vector) seen) (funcall clear))))
        (add-variable-watcher 'unread-command-events watch)
        (unwind-protect
            (should (equal (list (read-event nil t) seen method-keys (this-command-keys-vector))
                           '(97 ([]) [] [120 97])))
          (remove-variable-watcher 'unread-command-events watch))))))

(ert-deftest command-loop-tests-unread-wrapper-decoded-after-watcher ()
  "An `unread-command-events' entry is decoded after its pop's watcher ran,
which may change both its wrapper and its event, as the Lisp reader did.
GNU's C pop runs no watcher."
  (skip-unless (fboundp 'romacs--take-user-signal))
  (command-loop-tests--with-input nil
    (set--this-command-keys "x")
    (let* ((entry (cons t 97))
           (count num-nonmacro-input-events)
           (watch (lambda (_ _ operation _)
                    (when (eq operation 'set) (setcar entry 'no-record) (setcdr entry 98)))))
      (setq unread-command-events (list entry))
      (add-variable-watcher 'unread-command-events watch)
      (unwind-protect
          (should (equal (list (read-event) (this-command-keys-vector)
                               (- num-nonmacro-input-events count) last-input-event)
                         '(98 [120] 0 98)))
        (remove-variable-watcher 'unread-command-events watch)))))

(ert-deftest command-loop-tests-host-echo-cleared-after-watcher ()
  "A host event clears the echo area as it shows after the write of
`input-method-previous-message', whose watcher may show a message."
  (skip-unless (fboundp 'romacs--take-user-signal))
  (command-loop-tests--install-reader)
  (command-loop-tests--with-input nil
    (let* ((noninteractive nil)
           (seen nil)
           (queue (list 97))
           (romacs--host-input t)
           (input-method-function 'list)
           (watch (lambda (&rest _) (message "from watcher"))))
      (message nil)
      (add-variable-watcher 'input-method-previous-message watch)
      (unwind-protect
          (cl-letf* (((symbol-function 'romacs--read-host-event) (lambda (&rest _) (pop queue)))
                     (clear (symbol-function 'romacs--clear-echo))
                     ((symbol-function 'romacs--clear-echo)
                      (lambda () (push (this-command-keys-vector) seen) (funcall clear))))
            (should (equal (list (read-event nil nil 5) (current-message) seen)
                           '(97 nil ([])))))
        (remove-variable-watcher 'input-method-previous-message watch)))))

(ert-deftest command-loop-tests-switch-frame-classified-after-watcher ()
  "The event read is classified as a delayed `switch-frame' after the
write of `quit-flag', as its watcher left it."
  (skip-unless (fboundp 'romacs--take-user-signal))
  (command-loop-tests--with-input nil
    (local-set-key [f5] #'ignore)
    (let* ((event (list 'switch-frame (selected-frame)))
           (watch (lambda (&rest _)
                    (when (eq (car-safe last-input-event) 'switch-frame)
                      (setcar last-input-event 'f5)))))
      (setq unread-command-events (list event 'f6))
      (add-variable-watcher 'quit-flag watch)
      (unwind-protect
          (should (equal (list (read-key-sequence-vector nil) unread-command-events)
                         (list (vector event) '(f6))))
        (remove-variable-watcher 'quit-flag watch))
      (should (eq (car event) 'f5)))))

;;;; Set A's classes (command-loop DESIGN §2.1, slice C1b).

(defconst command-loop-tests--set-a
  '((last-command . kboard) (real-last-command . kboard) (last-repeatable-command . kboard)
    (prefix-arg . kboard) (last-prefix-arg . kboard)
    (this-command . global) (real-this-command . global) (this-original-command . global)
    (current-prefix-arg . global) (last-command-event . global)
    (undo-auto--this-command-amalgamating . lisp))
  "Set A's variables and their GNU class: DEFVAR_KBOARD, DEFVAR_LISP, or a Lisp `defvar'.")

(defconst command-loop-tests--class-operations
  '((kboard b (a set) (b set) (c let) (d set) (b set) (e let) (b set))
    (global b (a set) (b set) (b set) (c let) (d set) (b set) (b unlet) (e let) (b set) (b unlet))
    (lisp b (a set) (b set) (c let) (d set) (b unlet) (e let) (b unlet)))
  "What each class leaves as its value and reports for `command-loop-tests--operations' (pinned GNU).")

(defun command-loop-tests--operations (variable)
  "VARIABLE's last value, then its watcher operations, for a set, a
`set-default', a `let' with an inner set, and a `let' thrown out of; its
value is restored after."
  (let* ((log nil)
         (saved (symbol-value variable))
         (watch (lambda (_symbol value operation locus)
                  (push (if locus (list value operation locus) (list value operation)) log))))
    (add-variable-watcher variable watch)
    (unwind-protect
        (progn
          (set variable 'a)
          (set-default variable 'b)
          (eval `(let ((,variable 'c)) (setq ,variable 'd)) t)
          (eval `(catch 'command-loop-tests--out
                   (let ((,variable 'e)) (throw 'command-loop-tests--out nil)))
                t)
          (should (eq (symbol-value variable) (default-value variable)))
          (cons (symbol-value variable) (reverse log)))
      (remove-variable-watcher variable watch)
      (set variable saved))))

(ert-deftest command-loop-tests-set-a-watcher-classes ()
  "Each of set A's variables reports its GNU class's watcher operations."
  (dolist (entry command-loop-tests--set-a)
    (should (equal (cons (car entry) (command-loop-tests--operations (car entry)))
                   (cons (car entry) (alist-get (cdr entry) command-loop-tests--class-operations))))))

(provide 'command-loop-tests)
;;; command-loop-tests.el ends here
