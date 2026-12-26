;;; change-native-tests.el --- The native change bracket keeps GNU's answers -*- lexical-binding: t; -*-

;; Insertions and deletions run their before- and after-change hooks from
;; native code, and `syntax-ppss-flush-cache' as a before-change member runs
;; as its native twin while syntax.el's definitions are the world's own.
;; These cases hold the pinned GNU oracle's results, on the twin and with
;; the Lisp definition advised.

(require 'ert)
(require 'syntax)
(require 'cl-lib)

(defun change-native-tests--ppss-run ()
  "Edits around a populated `syntax-ppss' cache; the cache after each."
  (with-temp-buffer
    (emacs-lisp-mode)
    (insert "(a (b) \"s\" c)\n(d (e\n  f))\n;; x\n(g \"h\")\n(i)\n")
    (let ((states nil) (syntax-ppss-max-span 6))
      (dolist (edit '((insert 30) (insert 3) (delete 2 4) (insert 1) (delete 20 22) (insert 36)))
        (syntax-ppss 34)
        (syntax-ppss 25)
        (syntax-ppss 12)
        (push (list 'before (copy-tree syntax-ppss-wide) syntax-propertize--done) states)
        (if (eq (car edit) 'insert)
            (progn (goto-char (cadr edit)) (insert "x"))
          (delete-region (cadr edit) (nth 2 edit)))
        (push (list (car edit) (copy-tree syntax-ppss-wide) syntax-propertize--done
                    (local-variable-p 'syntax-propertize--done))
              states))
      (nreverse states))))

(defconst change-native-tests--ppss-gnu
  '((before ((12 1 1 8 nil nil nil 0 nil nil (1) nil) (34 1 32 33 nil nil nil 0 nil nil (32) nil) (25 1 15 18 nil nil nil 1 nil nil (15) nil) (12 1 1 8 nil nil nil 0 nil nil (1) nil)) 44) (insert ((12 1 1 8 nil nil nil 0 nil nil (1) nil) (25 1 15 18 nil nil nil 1 nil nil (15) nil) (12 1 1 8 nil nil nil 0 nil nil (1) nil)) 30 t) (before ((12 1 1 8 nil nil nil 0 nil nil (1) nil) (25 1 15 18 nil nil nil 1 nil nil (15) nil) (12 1 1 8 nil nil nil 0 nil nil (1) nil)) 45) (insert ((nil 1 1 8 nil nil nil 0 nil nil (1) nil)) 3 t) (before ((12 1 1 9 nil nil nil 0 nil nil (1) nil) (34 0 nil 16 nil nil nil 0 nil nil nil nil) (25 2 19 24 nil nil nil 1 nil nil (16 19) nil) (12 1 1 9 nil nil nil 0 nil nil (1) nil)) 46) (delete ((nil 1 1 9 nil nil nil 0 nil nil (1) nil)) 2 t) (before ((12 1 1 11 nil nil nil 0 nil nil (1) nil) (34 1 32 33 nil nil nil 0 nil nil (32) nil) (25 0 nil 14 nil nil nil 0 nil nil nil nil) (12 1 1 11 nil nil nil 0 nil nil (1) nil)) 44) (insert (nil) 1 t) (before ((12 1 2 8 nil nil nil 0 nil nil (2) nil) (34 1 33 nil nil nil nil 0 nil nil (33) nil) (25 1 15 18 nil nil nil 1 nil nil (15) nil) (12 1 2 8 nil nil nil 0 nil nil (2) nil)) 45) (delete ((12 1 2 8 nil nil nil 0 nil nil (2) nil) (12 1 2 8 nil nil nil 0 nil nil (2) nil)) 20 t) (before ((12 1 2 8 nil nil nil 0 nil nil (2) nil) (12 1 2 8 nil nil nil 0 nil nil (2) nil)) 43) (insert ((12 1 2 8 nil nil nil 0 nil nil (2) nil) (12 1 2 8 nil nil nil 0 nil nil (2) nil)) 36 t))
  "GNU's `syntax-ppss' cache around each edit.")

(ert-deftest change-native-ppss-flush-as-gnu ()
  (should (equal (change-native-tests--ppss-run) change-native-tests--ppss-gnu)))

(ert-deftest change-native-ppss-flush-advised-as-gnu ()
  (let ((calls 0))
    (let ((count (lambda (&rest _) (setq calls (1+ calls)))))
      (advice-add 'syntax-ppss-flush-cache :before count)
      (unwind-protect
          (should (equal (change-native-tests--ppss-run) change-native-tests--ppss-gnu))
        (advice-remove 'syntax-ppss-flush-cache count)))
    (should (= calls 12))))

(ert-deftest change-native-ppss-flush-inside-propertize ()
  "Inside `syntax-propertize' the flush leaves `syntax-propertize--done'."
  (with-temp-buffer
    (insert "abc")
    (setq syntax-propertize--done most-positive-fixnum)
    (add-hook 'before-change-functions #'syntax-ppss-flush-cache nil t)
    (goto-char 2)
    (insert "x")
    (should (eq syntax-propertize--done most-positive-fixnum))))

(ert-deftest change-native-hooks-run-with-undo ()
  "A hooked insertion with undo on records what GNU records."
  (with-temp-buffer
    (buffer-enable-undo)
    (insert "abcdef")
    (setq buffer-undo-list nil)
    (let ((log nil))
      (add-hook 'before-change-functions (lambda (b e) (push (list 'before b e) log)) nil t)
      (add-hook 'after-change-functions (lambda (b e l) (push (list 'after b e l) log)) nil t)
      (goto-char 3)
      (insert "x")
      (insert "y")
      (delete-char -1)
      (should (equal (nreverse log)
                     '((before 3 3) (after 3 4 0) (before 4 4) (after 4 5 0)
                       (before 4 5) (after 4 4 1))))
      (should (equal buffer-undo-list '(("y" . -4) (3 . 5)))))))

;; A watcher of `inhibit-modification-hooks' hears its binding around
;; every hook that runs, and an escape from a hook unbinds it.  GNU also
;; binds it in a protocol phase that runs no Lisp, which only a watcher
;; can hear; Romacs binds only around the Lisp it calls.
(ert-deftest change-native-watched-inhibition-binds-around-each-hook ()
  (with-temp-buffer
    (insert "abc")
    (let* ((log nil)
           (watch (lambda (_symbol value operation _where)
                    (push (list operation value) log))))
      (add-hook 'after-change-functions
                (lambda (b e l)
                  (push (list 'after b e l inhibit-modification-hooks) log)
                  (when (= l 1) (throw 'change-native-out 'out)))
                nil t)
      (add-variable-watcher 'inhibit-modification-hooks watch)
      (unwind-protect
          (progn
            (goto-char 2)
            (insert "x")
            (should (eq (catch 'change-native-out (delete-region 1 2)) 'out))
            (should (null inhibit-modification-hooks))
            ;; Each hook call comes between the binding's `let' and its
            ;; end (GNU reports a forwarded variable's unbinding as `set').
            (let ((log (nreverse log)) (calls 0))
              (while log
                (when (eq (car (car log)) 'after)
                  (setq calls (1+ calls))
                  (should (equal (car (cdr log)) '(set nil))))
                (when (eq (car (car (cdr log))) 'after)
                  (should (equal (car log) '(let t))))
                (setq log (cdr log)))
              (should (= calls 2))))
        (remove-variable-watcher 'inhibit-modification-hooks watch)))))

;; An empty insertion changes nothing, and runs no hook and no twin
;; (insert_from_string's early return); a long insertion at the end
;; flushes once, as GNU does.
(ert-deftest change-native-empty-and-long-insertions-flush-as-gnu ()
  (with-temp-buffer
    (emacs-lisp-mode)
    (insert "(a (b) \"s\" c)\n(d (e\n  f))\n;; x\n(g \"h\")\n(i)\n")
    (let ((syntax-ppss-max-span 6) (out nil))
      (syntax-ppss 34) (syntax-ppss 25) (syntax-ppss 12)
      (goto-char 20)
      (funcall (byte-compile (lambda () (insert ""))))
      (push (list (copy-tree syntax-ppss-wide) syntax-propertize--done) out)
      (goto-char (point-max))
      (funcall (byte-compile (lambda () (insert (make-string 200 ?y)))))
      (push (list (copy-tree syntax-ppss-wide) syntax-propertize--done (buffer-size)) out)
      (should (equal (nreverse out)
                     '((((12 1 1 8 nil nil nil 0 nil nil (1) nil)
                         (34 1 32 33 nil nil nil 0 nil nil (32) nil)
                         (25 1 15 18 nil nil nil 1 nil nil (15) nil)
                         (12 1 1 8 nil nil nil 0 nil nil (1) nil))
                        44)
                       (((12 1 1 8 nil nil nil 0 nil nil (1) nil)
                         (34 1 32 33 nil nil nil 0 nil nil (32) nil)
                         (25 1 15 18 nil nil nil 1 nil nil (15) nil)
                         (12 1 1 8 nil nil nil 0 nil nil (1) nil))
                        44 243)))))))

;; Romacs's warm-restart retry: a modified visited buffer whose base has a
;; local `warm-restart-lock-pending' locks its file on its next edit, even
;; with no hook to run, and only that once.
(ert-deftest change-native-warm-restart-edit-locks-its-file ()
  (skip-unless (fboundp 'romacs--insert-printed))
  (with-temp-buffer
    (let ((locked nil))
      (setq buffer-file-name "/tmp/change-native-lock.el"
            buffer-file-truename "/tmp/change-native-lock.el")
      (insert "abc")
      (set-buffer-modified-p t)
      (setq-local warm-restart-lock-pending t)
      (cl-letf (((symbol-function 'lock-file) (lambda (file) (push file locked))))
        (funcall (byte-compile (lambda () (insert "x") (insert "y")))))
      (should (equal locked '("/tmp/change-native-lock.el")))
      (should-not (local-variable-p 'warm-restart-lock-pending))
      (setq buffer-file-name nil))))

;; Under `combine-after-change-calls' a change in another buffer first runs
;; the hooks of those deferred.
(ert-deftest change-native-combined-changes-run-before-the-next-buffers ()
  (let ((log nil) (a (get-buffer-create " *change-native-combine*")))
    (with-current-buffer a
      (erase-buffer)
      (insert "abc")
      (setq-local after-change-functions
                  (list (lambda (b e l) (push (list 'a b e l) log)))))
    (unwind-protect
        (let ((combine-after-change-calls t))
          (with-current-buffer a (goto-char 2) (insert "X"))
          (with-temp-buffer
            (insert "abc")
            (goto-char 2)
            (funcall (byte-compile (lambda () (insert "q"))))
            (push 'in-b log))
          (push 'body-end log))
      (combine-after-change-execute))
    (kill-buffer a)
    (should (equal (nreverse log) '((a 2 3 0) in-b body-end)))))

;; A change is made in the buffer it was prepared for, or not at all.
(ert-deftest change-native-hooks-cannot-move-a-change-to-another-buffer ()
  (dolist (change (list (lambda () (insert "x")) (lambda () (delete-region 1 3))
                        (lambda () (upcase-region 1 3)) (lambda () (put-text-property 1 3 'face 'bold))))
    (dolist (kill '(nil t))
      (with-temp-buffer
        (insert "other")
        (let ((other (current-buffer)) (text (generate-new-buffer " *change-native-moved*" t)))
          (unwind-protect
              (with-current-buffer text
                (insert "abc")
                (goto-char 1)
                (add-hook 'before-change-functions
                          (lambda (_b _e) (set-buffer other) (if kill (kill-buffer text))) nil t)
                (if kill
                    (should-error (funcall change))
                  (funcall change)
                  (should (eq (current-buffer) text))
                  (should-not (equal-including-properties (buffer-string) "abc"))))
            (if (buffer-live-p text) (kill-buffer text)))
          (should (equal-including-properties (with-current-buffer other (buffer-string)) "other")))))))

;; Under `combine-after-change-calls' a deferred change in another buffer
;; first runs the hooks of those waiting.  One that signals, or kills the
;; buffer of the change just made, takes no notice from it or to another:
;; here deferred, or made known at once with an overlay in its buffer.
(ert-deftest change-native-combined-changes-survive-another-buffers-hook ()
  (dolist (case '((nil signal ((a 2 3 0) (b 3 5 0))) (t signal ((a 2 3 0) (b 3 5 0)))
                  (nil kill ((a 2 3 0))) (t kill ((a 2 3 0) (b 3 5 0)))))
    (pcase-let* ((`(,overlay ,action ,expected) case)
                 (heard nil)
                 (a (generate-new-buffer " *change-native-a*" t))
                 (b (generate-new-buffer " *change-native-b*" t)))
      (unwind-protect
          (progn
            (with-current-buffer a
              (insert "abcdef")
              (add-hook 'after-change-functions
                        (lambda (beg end length)
                          (push (list 'a beg end length) heard)
                          (if (eq action 'kill) (kill-buffer b) (error "A's hook")))
                        nil t))
            (with-current-buffer b
              (insert "abcdef")
              (if overlay (make-overlay 1 1))
              (add-hook 'after-change-functions
                        (lambda (beg end length) (push (list 'b beg end length) heard)) nil t))
            (condition-case nil
                (combine-after-change-calls
                  (with-current-buffer a (goto-char 2) (insert "X"))
                  (with-current-buffer b (goto-char 3) (insert "YZ")))
              (error (should (eq action 'signal))))
            (should (equal (sort heard (lambda (x _) (eq (car x) 'a))) expected)))
        (kill-buffer a)
        (if (buffer-live-p b) (kill-buffer b))))))

;; Every hook of a change runs in its buffer, whichever the one before left
;; current: the first-change and before hooks, the overlays', and after.
(ert-deftest change-native-each-hook-runs-in-the-changes-buffer ()
  (let ((text (generate-new-buffer " *change-native-hooks*")) (other (generate-new-buffer " *change-native-other*"))
        (log nil))
    (unwind-protect
        (progn
          (dolist (buffer (list text other))
            (with-current-buffer buffer
              (insert "abcdef")
              (set-buffer-modified-p nil)
              (let ((overlay (make-overlay 1 6)))
                (dolist (hook '(modification-hooks insert-in-front-hooks insert-behind-hooks))
                  (overlay-put overlay hook
                               (list (lambda (overlay after &rest _)
                                       (push (list 'overlay after (overlay-buffer overlay) (current-buffer)) log)
                                       (set-buffer other))))))
              (dolist (hook '(first-change-hook before-change-functions after-change-functions))
                (dolist (n '(2 1))
                  (add-hook hook (lambda (&rest _) (push (list hook n buffer (current-buffer)) log) (set-buffer other))
                            nil t)))))
          (with-current-buffer text (delete-region 2 4))
          (should (equal (nreverse log)
                         (mapcar (lambda (call) (append call (list text text)))
                                 '((first-change-hook 1) (first-change-hook 2)
                                   (before-change-functions 1) (before-change-functions 2) (overlay nil)
                                   (after-change-functions 1) (after-change-functions 2) (overlay t)))))
          (should (equal (with-current-buffer other (buffer-string)) "abcdef")))
      (kill-buffer text)
      (kill-buffer other))))

;; The one change reported for the deferred ones covers them, with the
;; length of the text it replaced.
(ert-deftest change-native-combined-changes-report-their-region ()
  (dolist (case '(((lambda () (upcase-region 8 20)) (8 20 12))
                  ((lambda () (delete-region 5 8)) (5 5 3))
                  ((lambda () (goto-char 5) (insert "xy")) (5 7 0))
                  ((lambda () (upcase-region 8 10) (delete-region 15 18)) (8 15 10))
                  ((lambda () (delete-region 15 18) (goto-char 4) (insert "xyz")) (4 18 14))))
    (let ((heard nil))
      (with-temp-buffer
        (insert "abcdefghijklmnopqrstuvwxyz")
        (add-hook 'after-change-functions (lambda (b e l) (push (list b e l) heard)) nil t)
        (combine-after-change-calls (funcall (car case)))
        (should (equal heard (cdr case)))))))

;; The parts left of an insertion or a translation are for its own buffer:
;; they go there when an after-change hook leaves another current, and
;; nowhere when it kills theirs.
(ert-deftest change-native-later-parts-stay-in-their-buffer ()
  (dolist (change (list (lambda () (insert "x" "y" ?z))
                        (lambda () (translate-region 1 4 (concat (number-sequence 0 96) "ABC")))))
    (dolist (kill '(nil t))
      (with-temp-buffer
        (insert "aaaaaa")
        (let ((other (current-buffer)) (text (generate-new-buffer " *change-native-parts*" t)) (calls 0))
          (unwind-protect
              (with-current-buffer text
                (insert "abc")
                (goto-char 1)
                (add-hook 'after-change-functions
                          (lambda (&rest _)
                            (setq calls (1+ calls))
                            (set-buffer other)
                            (if kill (kill-buffer text)))
                          nil t)
                (if kill
                    (progn
                      (should (equal (should-error (funcall change)) '(error "Marker does not point anywhere")))
                      (should (= calls 1)))
                  (funcall change)
                  (should (= calls 3))
                  (should (member (buffer-string) '("xyzabc" "ABC")))))
            (if (buffer-live-p text) (kill-buffer text)))
          (should (equal (with-current-buffer other (buffer-string)) "aaaaaa")))))))

;; The body of `combine-change-calls' too is for the buffer it began in.
(ert-deftest change-native-combine-change-calls-stays-in-its-buffer ()
  (dolist (kill '(nil t))
    (with-temp-buffer
      (insert "other")
      (let ((other (current-buffer)) (text (generate-new-buffer " *change-native-combine-calls*" t)) (after nil))
        (unwind-protect
            (with-current-buffer text
              (insert "abcdef")
              (add-hook 'before-change-functions
                        (lambda (&rest _) (set-buffer other) (if kill (kill-buffer text))) nil t)
              (add-hook 'after-change-functions
                        (lambda (&rest args) (push args after) (set-buffer other)) nil t)
              (let ((change (lambda () (combine-change-calls 2 5 (delete-region 2 4)))))
                (if kill
                    (should-error (funcall change))
                  (funcall change)
                  (should (eq (current-buffer) text))
                  (should (equal (buffer-string) "adef"))
                  (should (equal after '((2 3 3)))))))
          (if (buffer-live-p text) (kill-buffer text)))
        (should (equal (with-current-buffer other (buffer-string)) "other"))))))

;;; change-native-tests.el ends here
