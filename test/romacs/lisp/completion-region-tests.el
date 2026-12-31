;;; completion-region-tests.el --- Region transitions and placement  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Exercise the owner's transitions and key dispatch without a display.

;;; Code:

(require 'ert)
(require 'romacs-complete)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'completion-region-test-support))

(ert-deftest completion-region-file-question ()
  "The question closes the card.  Only a successful edit gets its callback."
  (dolist (answer '(?n ?r ?y stale))
    (romacs-capf-tests--with-source
      (let* ((file (make-temp-file "completion" nil ".txt" "a"))
             (source (find-file-noselect file))
             (read-char-choice-use-read-key nil) candidate asked exits)
        (unwind-protect
            (progn
              (switch-to-buffer source)
              (goto-char (point-max))
              (setq-local completion-at-point-functions
                          (list (lambda ()
                                  (list 1 (point) '("alpha" "atom") :exit-function
                                        (lambda (name status)
                                          (push (list name status) exits)
                                          (insert "()"))))))
              (execute-kbd-macro (kbd "C-M-i"))
              (should shown)
              (setq candidate (romacs-capf--candidate))
              (with-temp-file file (insert "new text"))
              (let ((noninteractive nil))
                (minibuffer-with-setup-hook
                    (lambda ()
                      (setq asked t)
                      (when (eq answer 'stale)
                        (with-current-buffer source (revert-buffer nil t))))
                  (condition-case nil
                      (execute-kbd-macro (vector ?\t (if (eq answer 'stale) ?y answer)))
                    (file-supersession nil))))
              (should asked)
              (should-not completion-in-region-mode)
              (should (equal (buffer-string) (pcase answer (?n "a") (?y (concat candidate "()")) (_ "new text"))))
              (should (equal exits (and (eq answer ?y) (list (list candidate 'finished))))))
          (with-current-buffer source (set-buffer-modified-p nil))
          (kill-buffer source)
          (delete-file file))))))

(defun completion-region-tests--edit-key (kind)
  "Prepare KIND for the prefix ‘a’ and return its acceptance key."
  (goto-char (point-max))
  (setq-local completion-at-point-functions
              (list (lambda () (list 1 (point) '("alpha-beta" "another-answer")))))
  (cond
   ((memq kind '(card return))
    (execute-kbd-macro (kbd "C-M-i"))
    (should completion-in-region-mode)
    (if (eq kind 'return) (kbd "C-n RET") (kbd "TAB")))
   (t
    (require 'completion-preview)
    (use-local-map (make-sparse-keymap))
    (local-set-key (kbd "M-f") #'completion-preview-insert-word)
    (local-set-key (kbd "C-M-f") #'completion-preview-insert-sexp)
    (completion-preview-mode 1)
    (completion-preview--update)
    (should completion-preview-active-mode)
    (completion-preview--inhibit-update)
    (pcase kind ('word (kbd "M-f")) ('sexp (kbd "C-M-f")) (_ (kbd "TAB"))))))

(defun completion-region-tests--check-refusal (lock link answer failure)
  (when (equal answer "rn") (should-not (equal (cadr failure) "File reverted")))
  (should (equal (buffer-string) "OUTa"))
  (if (eq lock 'foreign)
      (should (equal (file-symlink-p link) "other@host.invalid.123"))
    (should-not (file-symlink-p link))))

(defun completion-region-tests--check-undo (kind answer)
  (should (string-prefix-p "alpha" (buffer-string)))
  ;; Known fault F10: undo of a card replacement asks again after
  ;; editing a changed file or proceeding without taking its lock.
  ;; Remove the extra answer when undo stops asking.
  (let ((noninteractive nil)
        (again (and (memq kind '(card return)) (member answer '("y" "p")))))
    (execute-kbd-macro (vconcat (kbd "C-/") (when again answer))))
  (should (equal (buffer-string) "a"))
  (should-not (buffer-modified-p)))

(defun completion-region-tests--first-edit (kind lock answer output)
  "Complete in a file with LOCK or changed on disk, typing ANSWER after OUTPUT."
  (romacs-capf-tests--with-source
    (let* ((file (make-temp-file "first-edit" nil ".txt" "a"))
           (source (find-file-noselect file))
           (create-lockfiles (not (eq lock 'off)))
           (link (make-lock-file-name file))
           (read-char-choice-use-read-key nil) (use-short-answers t)
           (add-output (lambda ()
                         (with-current-buffer source
                           (let ((inhibit-modification-hooks t))
                             (save-excursion (goto-char 1) (insert "OUT"))))))
           (asked 0) failure)
      (unwind-protect
          (progn
            (switch-to-buffer source)
            (should-not (eq buffer-undo-list t))
            (let ((key (completion-region-tests--edit-key kind)))
              (if (eq lock 'foreign) (make-symbolic-link "other@host.invalid.123" link)
                (with-temp-file file (insert "changed on disk")))
              (let ((noninteractive nil)
                    (minibuffer-setup-hook
                     (cons (lambda ()
                             (cl-incf asked)
                             (when (and output (= asked 1)) (timer-event-handler (run-at-time 0 nil add-output))))
                           minibuffer-setup-hook)))
                (condition-case err
                    (execute-kbd-macro (vconcat key answer))
                  ((file-error quit) (setq failure err)))))
            (should (= asked (if (equal answer "rn") 2 1)))
            (if output
                (completion-region-tests--check-refusal lock link answer failure)
              (should-not failure)
              (completion-region-tests--check-undo kind answer)))
        (with-current-buffer source (set-buffer-modified-p nil))
        (kill-buffer source)
        (when (file-symlink-p link) (delete-file link))
        (delete-file file)))))

(ert-deftest completion-region-first-edit-output ()
  (dolist (kind '(card return word sexp whole))
    (dolist (lock '(off on foreign))
      (dolist (answer (if (eq lock 'foreign) '("s" "p" "q" "\C-g") '("y" "n" "rn" "\C-g")))
        (ert-info ((format "%s %s %S" kind lock answer))
          (completion-region-tests--first-edit kind lock answer t))))))

(ert-deftest completion-region-first-edit-accepted ()
  (dolist (kind '(card return word sexp whole))
    (dolist (lock '(off on foreign))
      (dolist (answer (if (eq lock 'foreign) '("s" "p") '("y")))
        (ert-info ((format "%s %s %s" kind lock answer))
          (completion-region-tests--first-edit kind lock answer nil))))))

(ert-deftest completion-region-first-edit-read-only ()
  "Read-only buffers fail before either asking about the file or locking it."
  (dolist (kind '(card word sexp whole))
    (romacs-capf-tests--with-source
      (let* ((file (make-temp-file "first-edit" nil ".txt" "a"))
             (source (find-file-noselect file))
             (link (make-lock-file-name file))
             (create-lockfiles t))
        (unwind-protect
            (progn
              (switch-to-buffer source)
              (let ((key (completion-region-tests--edit-key kind)))
                (setq buffer-read-only t)
                (should-error (execute-kbd-macro key) :type 'buffer-read-only)
                (should-not (file-symlink-p link))
                (with-temp-file file (insert "changed on disk"))
                (should-error (execute-kbd-macro (completion-region-tests--edit-key kind))
                              :type 'buffer-read-only)))
          (kill-buffer source)
          (when (file-symlink-p link) (delete-file link))
          (delete-file file))))))

(ert-deftest completion-region-first-edit-failed-motion ()
  (romacs-capf-tests--with-source
    (let* ((file (make-temp-file "first-edit" nil ".txt" "a"))
           (source (find-file-noselect file))
           (create-lockfiles t))
      (unwind-protect
          (progn
            (switch-to-buffer source)
            (completion-region-tests--edit-key 'word)
            (should-error (completion-preview-partial-insert #'forward-char 100) :type 'end-of-buffer)
            (should (equal (buffer-string) "a"))
            (should-not (file-symlink-p (make-lock-file-name file))))
        (kill-buffer source)
        (delete-file file)))))

(ert-deftest completion-region-first-edit-hook-error ()
  "Undo our own change on a hook error, never a preceding change."
  (dolist (kind '(card word whole))
    (dolist (hook '(before-change-functions after-change-functions))
      (romacs-capf-tests--with-source
        (buffer-enable-undo)
        (insert "a")
        (let ((key (completion-region-tests--edit-key kind)))
          (add-hook hook (lambda (&rest _)
                           (when (eq hook 'before-change-functions)
                             (save-excursion (goto-char 1) (insert "OUT")))
                           (error "Refused by change hook")) nil t)
          (should-error (execute-kbd-macro key))
          (should (equal (buffer-string) (if (eq hook 'before-change-functions) "OUTa" "a"))))))))

(defun completion-region-tests--eglot-wait (wait)
  (require 'eglot)
  (romacs-capf-tests--with-source
    (let ((calls 0) changed)
      (cl-letf (((symbol-function 'eglot-server-capable) #'always)
                ((symbol-function 'eglot--current-server-or-lose) #'always)
                ((symbol-function 'eglot--CompletionParams) #'ignore)
                ((symbol-function 'eglot--request)
                 (lambda (_ method params &rest _)
                   (when (and (eq method wait) (not changed))
                     (save-excursion (goto-char 6) (delete-char 1) (insert " "))
                     (setq changed t))
                   (if (eq method :completionItem/resolve) params
                     (let ((line (if (= (cl-incf calls) 1) 1 0)) (start (if (= calls 1) 2 8)))
                       `(:isIncomplete :json-false :items
                         [(:label "alpha" :data t :sortText "a"
                           :textEdit (:range (:start (:line ,line :character ,start)
                                              :end (:line ,line :character ,(1+ start)))
                                      :newText "alpha()"))
                          (:label "atom" :sortText "b")]))))))
        (setq completion-at-point-functions '(eglot-completion-at-point))
        (insert "first\n  a\nsecond\n")
        (goto-char 10)
        (add-hook 'before-change-functions #'eglot--before-change nil t)
        (cl-letf (((symbol-function 'eglot--signal-textDocument/didChange) #'ignore))
          (execute-kbd-macro (kbd "C-M-i"))
          (when completion-region--timer (timer-event-handler completion-region--timer))
          (execute-kbd-macro (kbd "TAB")))
        (should changed)
        (should (equal (buffer-string) (if (eq wait :completionItem/resolve)
                                           "first   alpha\nsecond\n" "first   alpha()\nsecond\n")))))))

(ert-deftest completion-region-preview-after-word-motion ()
  (require 'completion-preview)
  (dolist (words '(1 0 error))
    (romacs-capf-tests--with-source
      (setq completion-at-point-functions (list (lambda () (list 1 (point) '("alpha-beta")))))
      (insert "alph")
      (completion-preview-mode 1)
      (completion-preview--update)
      (if (eq words 'error)
          (should-error (completion-preview-partial-insert #'forward-char 100) :type 'end-of-buffer)
        (completion-preview-insert-word words))
      (should (equal (buffer-string) (if (eq words 1) "alpha" "alph")))
      (completion-preview-insert)
      (should (equal (buffer-string) "alpha-beta")))))

(ert-deftest completion-region-preview-during-output ()
  "A slow table must not put its suffix at the old end of the field."
  (require 'completion-preview)
  (romacs-capf-tests--with-source
    (insert "first\n  alph")
    (let* ((output (lambda () (save-excursion (goto-char 1) (insert "LINE0\n"))))
           (table (completion-table-dynamic
                   (lambda (_)
                     (when output
                       (timer-event-handler (run-at-time 0 nil output))
                       (setq output nil))
                     '("alpha_beta"))))
           (completion-at-point-functions (list (lambda () (list 9 (point) table)))))
      (completion-preview-mode 1)
      (completion-preview--update)
      (when completion-preview-active-mode (completion-preview-insert))
      (should (equal (buffer-string) "LINE0\nfirst\n  alph")))))

(defmacro completion-region-tests--with-eglot-preview (&rest body)
  "Show a preview whose edit targets the second line of the source."
  (declare (indent 0))
  `(progn
     (require 'eglot)
     (require 'completion-preview)
     (cl-letf (((symbol-function 'eglot-server-capable) #'always)
               ((symbol-function 'eglot--current-server-or-lose) #'always)
               ((symbol-function 'eglot--CompletionParams) #'ignore)
               ((symbol-function 'eglot--signal-textDocument/didChange) #'ignore)
               ((symbol-function 'eglot--request)
                (lambda (&rest _)
                  [(:label "alpha_beta" :sortText "a"
                    :textEdit (:range (:start (:line 1 :character 2) :end (:line 1 :character 6))
                               :newText "alpha_beta()"))])))
       (setq-local completion-at-point-functions '(eglot-completion-at-point))
       (completion-preview-mode 1)
       (completion-preview--update)
       (should completion-preview-active-mode)
       ,@body)))

(ert-deftest completion-region-eglot-preview-after-output ()
  (dolist (output '(nil "new line\n"))
    (romacs-capf-tests--with-source
      (insert "first\n  alph")
      (completion-region-tests--with-eglot-preview
        (when output (save-excursion (goto-char 1) (insert output)))
        (condition-case nil (completion-preview-insert) (user-error nil))
        (should (equal (buffer-string) (if output "new line\nfirst\n  alph" "first\n  alpha_beta()")))
        (should-not completion-preview-active-mode)))))

(ert-deftest completion-region-preview-refused-after-output ()
  (romacs-capf-tests--with-source
    (let* ((file (make-temp-file "preview" nil ".txt" "first\n  alph"))
           (source (find-file-noselect file))
           (read-char-choice-use-read-key nil)
           (output (lambda ()
                     (with-current-buffer source
                       (let ((buffer-undo-list t) (inhibit-modification-hooks t))
                         (save-excursion (goto-char 1) (insert "LINE0\n")))))))
      (unwind-protect
          (progn
            (switch-to-buffer source)
            (goto-char (point-max))
            (completion-region-tests--with-eglot-preview
              (use-local-map (make-sparse-keymap))
              (local-set-key (kbd "M-f") #'completion-preview-insert-word)
              (with-temp-file file (insert "disk version"))
              (completion-preview--inhibit-update)
              (let ((noninteractive nil))
                (minibuffer-with-setup-hook (lambda () (timer-event-handler (run-at-time 0 nil output)))
                  (should-error (execute-kbd-macro (kbd "M-f n")) :type 'file-supersession)))
              (completion-preview--inhibit-update)
              (should completion-preview-active-mode)
              (should-error (execute-kbd-macro (kbd "TAB")) :type 'user-error)
              (should (equal (buffer-string) "LINE0\nfirst\n  alph"))))
        (with-current-buffer source (set-buffer-modified-p nil))
        (kill-buffer source)
        (delete-file file)))))

(ert-deftest completion-region-eglot-wait-list ()
  (completion-region-tests--eglot-wait :textDocument/completion))

(ert-deftest completion-region-eglot-wait-resolve ()
  (let (notices)
    (cl-letf (((symbol-function 'message)
               (lambda (fmt &rest args) (when fmt (push (apply #'format fmt args) notices)))))
      (completion-region-tests--eglot-wait :completionItem/resolve))
    (should (seq-some (lambda (text) (string-match-p "Eglot" text)) notices))))

(ert-deftest completion-region-queued-movement ()
  (pcase-dolist (`(,keys ,name) '(("C-n" "alpha") ("C-n C-n" "alpine") ("C-p" "alpine")))
    (romacs-capf-tests--with-source
      (insert "a")
      (execute-kbd-macro (kbd (concat "C-M-i l " keys " RET")))
      (should (equal (buffer-string) name)))))

(ert-deftest completion-region-typed-away-choice ()
  (romacs-capf-tests--with-source
    (insert "$ a")
    (setq completion-at-point-functions
          (list (lambda () (list (+ (line-beginning-position) 2) (point) '("alpha" "alpine" "atom")))))
    (execute-kbd-macro (kbd "C-M-i C-n l"))
    (save-excursion (goto-char 1) (insert "output\n"))
    (call-interactively (key-binding (kbd "RET")))
    (should (equal (buffer-string) "output\n$ al\n"))))

(ert-deftest completion-region-failed-refresh ()
  (dolist (typed '(nil t))
    (romacs-capf-tests--with-source
      (let (fail)
        (setq completion-at-point-functions
              (list (lambda ()
                      (list (1- (point)) (point)
                            (completion-table-dynamic
                             (lambda (_) (if fail (error "Server gone") '("alpha" "atom"))))))))
        (insert "$ a")
        (execute-kbd-macro (kbd "C-M-i C-n"))
        (should (equal (romacs-capf--candidate) "atom"))
        (save-excursion (goto-char 1) (insert "output\n"))
        (setq fail t)
        (should-error (completion-region-step 'timer))
        (if typed
            (execute-kbd-macro (kbd "b c"))
          (execute-kbd-macro (kbd "RET"))
          (should (equal (buffer-string) "output\n$ a")))
        (execute-kbd-macro (kbd "RET"))
        (should (equal (buffer-string) (if typed "output\n$ abc\n" "output\n$ a\n")))))))

(ert-deftest completion-region-quit-during-refresh ()
  (romacs-capf-tests--with-source
    (let (refresh)
      (setq completion-at-point-functions
            (list (lambda ()
                    ;; C-g interrupts running Lisp before keyboard-quit can close the region.
                    (when refresh (signal 'quit nil))
                    (list (1- (point)) (point) '("alpha" "atom")))))
      (insert "$ a")
      (execute-kbd-macro (kbd "C-M-i C-n"))
      (should (equal (romacs-capf--candidate) "atom"))
      (save-excursion (goto-char 1) (insert "output\n"))
      (setq refresh t)
      (should (condition-case nil (progn (completion-region-step 'timer) nil) (quit t)))
      (execute-kbd-macro (kbd "RET"))
      (should (equal (buffer-string) "output\n$ a\n")))))

(ert-deftest completion-region-user-edit-elsewhere ()
  (romacs-capf-tests--with-source
    (use-local-map
     (define-keymap "<f6>" (lambda () (interactive) (save-excursion (goto-char 1) (insert "> ")))))
    (insert "$ a")
    (completion-in-region 3 4 '("alpha" "atom"))
    (execute-kbd-macro (kbd "C-n <f6> RET"))
    (should (equal (buffer-string) "> $ a\n"))))

(ert-deftest completion-region-window-buffer-changed ()
  (romacs-capf-tests--with-source
    (insert "a")
    (execute-kbd-macro (kbd "C-M-i"))
    (romacs--run-window-change-functions)
    (should shown)
    (with-temp-buffer
      (set-window-buffer nil (current-buffer))
      (romacs--run-window-change-functions)
      (should-not shown)
      (should-not (eq (key-binding (kbd "C-n")) #'romacs-capf-next)))))

(ert-deftest completion-region-unmatched-tab ()
  (dolist (key '("TAB" "<tab>"))
    (romacs-capf-tests--with-source
      (use-local-map (define-keymap "TAB" (lambda () (interactive) (insert " tab"))))
      (insert "a")
      (execute-kbd-macro (kbd (concat "C-M-i z " key)))
      (should (equal (buffer-string) "az tab")))))

(ert-deftest romacs-capf-elisp-function-note ()
  (romacs-capf-tests--with-source
    (emacs-lisp-mode)
    (setq completion-at-point-functions '(elisp-completion-at-point))
    (insert "(string-trim")
    (execute-kbd-macro (kbd "C-M-i"))
    (with-current-buffer (car shown)
      (should (string-match-p "string-trim +Trim STRING" (buffer-string))))))

(ert-deftest romacs-capf-count-shares-a-row ()
  (romacs-capf-tests--with-source
    (let ((completion-extra-properties (list :annotation-function (lambda (_) "Return a list of names in order"))))
      (completion-in-region 1 1 '("air" "bat" "cat" "dog" "eel" "fox")))
    (with-current-buffer (car shown)
      (should (= (count-lines 1 (point-max)) 4))
      (should (string-search "1–4/6" (buffer-string)))
      (should (string-search "air  Return a list of names in order" (buffer-string)))
      (forward-line 3)
      (let* ((gap (text-property-not-all (point) (pos-eol) 'display nil))
             (used (string-width (buffer-substring (point) gap))))
        (should (<= (+ used 1 (length "1–4/6")) (- (plist-get (cdr shown) :columns) 2)))))
    (execute-kbd-macro (kbd "C-p"))
    (with-current-buffer (car shown)
      (should (string-search "fox" (buffer-string)))
      (should (string-search "3–6/6" (buffer-string))))))

(ert-deftest romacs-capf-range-reserves-every-row ()
  (romacs-capf-tests--with-source
    (let ((names (mapcar (lambda (n) (format "%d-item-%s-end" n (make-string 45 ?x))) '(1 2 3 4 5 6))))
      (completion-in-region 1 1 names))
    (with-current-buffer (car shown)
      (let ((lines (split-string (buffer-string) "\n" t)))
        (should (string-search "1–4/6" (car (last lines))))
        (dolist (line (cdr lines))
          (should (= (string-search "…" line) (string-search "…" (car lines)))))))))

(ert-deftest romacs-capf-range-stable-through-scrolling ()
  "Neither extra digits nor a key replacing the range may resize the rows."
  (romacs-capf-tests--with-source
    (let ((completion-extra-properties
           (list :annotation-function
                 (lambda (s) (if (equal s "105") (propertize "  C-x" 'face 'romacs-popup-key) "note"))))
          (names (cl-loop for i from 1 to 120
                          collect (format "%03d%s" i (if (and (> i 4) (cl-evenp i)) (make-string 45 ?x) ""))))
          column cut key)
      (completion-in-region 1 1 names)
      (dotimes (_ 120)
        (execute-kbd-macro (kbd "C-n"))
        (with-current-buffer (car shown)
          (when (string-suffix-p "C-x\n" (buffer-string)) (setq key t))
          (dolist (line (split-string (buffer-string) "\n" t))
            (when-let* ((at (string-search "note" line)))
              (if column (should (= column at)) (setq column at)))
            (when (string-match "x+…x+" line)
              (let ((name (match-string-no-properties 0 line)))
                (if cut (should (equal cut name)) (setq cut name)))))))
      (should key)
      (should (string-search "117–120/120" (with-current-buffer (car shown) (buffer-string))))
      (should cut)
      (should column))))

(ert-deftest romacs-capf-range-yields-to-key ()
  (romacs-capf-tests--with-source
    (let ((completion-extra-properties
           (list :annotation-function (lambda (_) (propertize "  C-x" 'face 'romacs-popup-key)))))
      (completion-in-region 1 1 '("air" "bat" "cat" "dog" "eel" "fox")))
    (execute-kbd-macro (kbd "C-p"))
    (with-current-buffer (car shown)
      (should (string-suffix-p "C-x\n" (buffer-string))))))

(ert-deftest romacs-capf-name-width-stays-through-scrolling ()
  (romacs-capf-tests--with-source
    ;; The prefix also occupies space on the last page.  A note first seen
    ;; there must not cause another measurement and widen the card.
    (insert "$ ")
    (setq completion-at-point-functions
          (list (lambda ()
                  (list (+ (line-beginning-position) 2) (point) '("air" "ash" "cat" "dog" "eel" "flamingo-in-flight")
                        :affixation-function
                        (lambda (names)
                          (mapcar (lambda (s) (list s "* " (if (equal s "eel") "fish" ""))) names))))))
    (execute-kbd-macro (kbd "C-M-i"))
    (let ((width (plist-get (cdr shown) :columns)))
      (execute-kbd-macro (kbd "C-p"))
      (should (= width (plist-get (cdr shown) :columns)))
      (should (string-search "* flamingo-in-flight" (with-current-buffer (car shown) (buffer-string))))
      (save-excursion (goto-char 1) (insert "output\n"))
      (timer-event-handler completion-region--timer)
      (should (equal (romacs-capf--candidate) "flamingo-in-flight"))
      (should (= width (plist-get (cdr shown) :columns)))
      (execute-kbd-macro "a")
      (timer-event-handler completion-region--timer)
      (should (< (plist-get (cdr shown) :columns) width))
      (should (< (plist-get (cdr shown) :columns) 20)))))

(ert-deftest romacs-capf-late-row-text ()
  (romacs-capf-tests--with-source
    (let ((note "x") label)
      (insert "$ n")
      (setq completion-at-point-functions
            (list (lambda ()
                    (list (1- (point)) (point) '("n0" "n1")
                          :affixation-function
                          (lambda (names)
                            (mapcar (lambda (s)
                                      (list (if label (propertize s 'display label) s) "" note))
                                    names))))))
      (execute-kbd-macro (kbd "C-M-i"))
      (should (string-search "n0  x" (with-current-buffer (car shown) (buffer-string))))
      (setq note "a useful description")
      (save-excursion (goto-char 1) (insert "output\n"))
      (timer-event-handler completion-region--timer)
      (should (string-search "n0  a useful description" (with-current-buffer (car shown) (buffer-string))))
      (setq label "new label")
      (save-excursion (goto-char 1) (insert "more\n"))
      (timer-event-handler completion-region--timer)
      (should (string-search "new label  a useful description" (with-current-buffer (car shown) (buffer-string)))))))

(ert-deftest romacs-capf-short-notes-fit ()
  (romacs-capf-tests--with-source
    (insert "a")
    (let ((completion-extra-properties (list :annotation-function (lambda (_) " Function"))))
      (completion-in-region 1 2 '("alpha" "alpine" "atom")))
    (should (< (plist-get (cdr shown) :columns) 24))
    (should (string-search "alpine  Function" (with-current-buffer (car shown) (buffer-string))))))

(ert-deftest romacs-capf-no-empty-elisp-note ()
  (with-temp-buffer
    (emacs-lisp-mode)
    (insert "(test-no-doc")
    (cl-letf (((symbol-function 'test-no-doc) (lambda () 1)))
      (let ((annotation (plist-get (nthcdr 3 (elisp-completion-at-point)) :annotation-function)))
        (should-not (funcall annotation "test-no-doc"))))))

(ert-deftest romacs-capf-room-for-notes ()
  (let ((romacs-capf--window (selected-window)) romacs-capf--side (x 50))
    (cl-letf (((symbol-function 'romacs-capf--bounds) (lambda () (list x 50 75)))
              ((symbol-function 'frame-native-width) (lambda (&rest _) 1000))
              ((symbol-function 'romacs-chrome-window-edges) (lambda (&rest _) '(10 20 980 420)))
              ((symbol-function 'romacs-chrome-bottom) (lambda (&rest _) 440))
              ((symbol-function 'frame-char-width) (lambda (&rest _) 10))
              ((symbol-function 'romacs-popup-room) (lambda (_) '(94 . 12))))
      (should (> (nth 2 (romacs-capf--room)) 80))
      (setq x 970)
      (let ((room (romacs-capf--room)))
        (should (>= (nth 2 room) 24))
        (should (<= (+ (car room) (* 10 (nth 2 room)) (* 2 (romacs-popup-padding 'card)))
                    (- 980 romacs-floater-card-gap)))))))

(ert-deftest romacs-capf-refit-keeps-side-while-a-row-fits ()
  (let ((romacs-capf--window (selected-window)) romacs-capf--side
        (line (frame-char-height)) (border (romacs-popup-padding 'card)) bottom)
    (cl-letf (((symbol-function 'romacs-capf--bounds) (lambda () (list 20 500 bottom)))
              ((symbol-function 'romacs-chrome-top) (lambda (&rest _) 0))
              ((symbol-function 'romacs-chrome-window-edges) (lambda (&rest _) '(10 20 980 590)))
              ((symbol-function 'romacs-chrome-bottom) (lambda (&rest _) 600)))
      (setq bottom (- 590 romacs-floater-card-gap (* 2 border) line) romacs-capf--side 'below)
      (should (= (nth 3 (romacs-capf--room)) 1))
      (should (eq romacs-capf--side 'below))
      (setq bottom (1+ bottom))
      (should (romacs-capf--room))
      (should (eq romacs-capf--side 'above)))))

(defun completion-region-tests--opening ()
  (let ((completion-in-region--data (list 'new)) (completion-region--state '(shown)))
    (completion-region--finish (list 'old) 'invalid)
    (should (equal completion-region--state '(shown)))
    (should (eq (car (completion-region--next '(running) 'invalid)) 'close)))
  (dolist (trace '(((replace replace) (displayed keep))
                   ((open match) (late retry) (accept nil) (timer resume) (1 take))
                   ((open match) (late retry) (post narrow) (2 expand)
                    (edited retry) (post narrow) (1 draw) (accept take))
                   ((open match) (2 expand) (edited retry) (occupied nil)
                    (post narrow) (timer nil) (edited retry) (timer resume) (0 close))
                   ((open match) (2 expand) (edited retry) (post narrow)
                    (2 draw) (displayed keep) (timer refit) (displayed keep) (accept take))))
    (let ((state '(stale)) (opening t))
      (pcase-dolist (`(,event ,expected) trace)
        (let ((next (completion-region--next state event (and (numberp event) opening))))
          (should (eq expected (car next)))
          (when next (setq state (cdr next)))
          (when (eq event 'edited) (setq opening nil)))))))

(defun completion-region-tests--events ()
  "Read the owner's event patterns so a new event needs a trace."
  (with-temp-buffer
    (insert-file-contents (locate-library "completion-region.el"))
    (goto-char (point-min))
    (search-forward "(defun completion-region--next ")
    (search-forward "(pcase event")
    (backward-char (length "(pcase event"))
    (let (events)
      (dolist (clause (cddr (read (current-buffer))) events)
        (let ((pattern (car clause)))
          (dolist (case (if (eq (car-safe pattern) 'or) (cdr pattern) (list pattern)))
            (push (pcase case
                    ((pred numberp) case)
                    ('(pred numberp) 2)
                    (_ (should (eq (car case) 'quote)) (cadr case)))
                  events)))))))

(defun completion-region-tests--return (state chosen)
  "Check both the decision and the binding after each prefix."
  (let* ((step (completion-region--next state 'return))
         (map (completion-region--keymap state nil))
         (key (and map (lookup-key map (kbd "RET")))))
    (pcase (car step)
      ('pass (should-not chosen) (should-not key))
      ((or 'dismiss 'consume)
       (should chosen)
       (should (eq key (if (eq (car step) 'consume) #'ignore #'romacs-capf-cancel)))
       (when (eq (car state) 'shown) (should (eq chosen 'missed)))
       (should (eq (car (completion-region--next (cdr step) 'return)) 'pass)))
      ((or 'take 'refresh)
       (should (eq key #'romacs-capf-accept))
       (should-not (memq (car state) '(lost searching)))
       (should (stringp chosen))
       (should (equal chosen (cdr state)))
       (should (eq (eq (car step) 'take) (eq (car state) 'shown))))
      (_ (ert-fail step)))))

(defun completion-region-tests--inputs (phase)
  (if (eq phase 'running)
      '(done gone replaced invalid displaced pending leave failed late edited empty searching hidden)
    (append '(output move typed tab click wheel post reposition timer)
            (when (memq phase '(stale retrying queued waiting)) '(delayed)))))

(defun completion-region-tests--walk (seen state chosen trace &optional previous)
  "Track the last visible name or refused movement independently of STATE."
  (let* ((phase (car state)) (depth (length trace))
         (key (list state chosen (eq previous 'retrying))))
    (unless (eq phase 'running) (completion-region-tests--return state chosen))
    (when (and state (not (eq phase 'lost)) (< depth (gethash key seen 6)))
      (puthash key depth seen)
      (dolist (event (completion-region-tests--inputs phase))
        (let* ((other (if (equal chosen "atom") "alpha" "atom"))
               (step (pcase event
                       ('done (completion-region--next state 'displayed (and (stringp chosen) chosen)))
                       ('gone (completion-region--next state 'displayed))
                       ('replaced (completion-region--next state 'displayed other))
                       (_ (completion-region--next state event (and (eq event 'displaced) previous)))))
               (next (cdr step)) (action (car step)) (want chosen))
          (ert-info ((format "%S %S -> %S" (reverse (cons event trace)) state step))
            (pcase event
              ((or 'typed 'leave 'reposition) (setq want nil))
              ('hidden (setq want 'missed))
              ('move
               (if (eq action 'use)
                   (let ((moving (cdr (completion-region--next state 'select))))
                     (setq want other next (cdr (completion-region--next moving 'selected other))))
                 (unless (memq action '(pass search)) (setq want 'missed))))
              ((or 'gone 'replaced 'invalid 'empty 'failed) (when want (setq want 'missed)))
              ('post
               (when (stringp chosen) (should (eq action 'check)))
               (when (eq action 'narrow)
                 (let ((queue (completion-region--next next 'queued)))
                   (should (eq (car queue) 'schedule))
                   (setq next (cdr queue)))))
              ('displaced (when (eq previous 'retrying) (should-not (eq action 'retry)))))
            (when (and (memq event '(typed output delayed displaced late edited))
                       (not (eq phase 'waiting)) (not (memq action '(close dismiss))))
              (should (eq action 'retry)))
            (unless (eq action 'pass)
              (completion-region-tests--walk seen next want (cons event trace) phase))))))))

(ert-deftest completion-region-return-traces ()
  (let ((unseen (completion-region-tests--events))
        (next (symbol-function 'completion-region--next))
        (seen (make-hash-table :test #'equal)))
    (cl-letf (((symbol-function 'completion-region--next)
               (lambda (state event &optional value)
                 (setq unseen (delq event unseen))
                 (funcall next state event value))))
      (completion-region-tests--opening)
      (dolist (choice '("atom" nil))
        ;; Back after a question it is as it was.
        (let ((back (completion-region--next (cons 'shown choice) 'back)))
          (should (eq (car back) 'back))
          (should (equal (cdr (completion-region--next (cdr back) 'displayed choice)) (cons 'shown choice))))
        (completion-region-tests--walk seen (cons 'shown choice) choice nil)))
    (should-not unseen)))

(provide 'completion-region-tests)
;;; completion-region-tests.el ends here
