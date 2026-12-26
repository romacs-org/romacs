;;; romacs-desktop-view-tests.el --- Views restored from a recipe  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'warm-restart)
(require 'romacs-desktop-view)

(defvar romacs-desktop-view-tests--filled nil "The fills run so far: (BUFFER-NAME WHAT HOW), newest first.")
(defvar romacs-desktop-view-tests--failure nil "The error text the toy's fill signals, `quit', or nil.")
(defvar romacs-desktop-view-tests--late nil "Whether the toy's data comes only later, by `romacs-desktop-view-tests--answer'.")
(defvar-local romacs-desktop-view-tests--what nil)
(defvar-local romacs-desktop-view-tests--row nil)

(defun romacs-desktop-view-tests-refresh ()
  "Read the toy view again."
  (interactive nil romacs-desktop-view-tests-mode)
  (romacs-desktop-view-refill))

(defvar-keymap romacs-desktop-view-tests-mode-map "g" #'romacs-desktop-view-tests-refresh)

(define-derived-mode romacs-desktop-view-tests-mode special-mode "Toy"
  "A view of numbered rows."
  (setq-local desktop-save-buffer #'romacs-desktop-view-save))

(defun romacs-desktop-view-tests--fill (what how)
  "Show WHAT with point on row HOW."
  (push (list (buffer-name) what how) romacs-desktop-view-tests--filled)
  (when (eq romacs-desktop-view-tests--failure 'quit) (signal 'quit nil))
  (when romacs-desktop-view-tests--failure (error "%s" romacs-desktop-view-tests--failure))
  (setq romacs-desktop-view-tests--what what
        romacs-desktop-view-tests--row how)
  (unless romacs-desktop-view-tests--late (romacs-desktop-view-tests--answer)))

(defun romacs-desktop-view-tests--answer ()
  "The toy's data came."
  (romacs-desktop-view-settle)
  (let ((inhibit-read-only t))
    (erase-buffer)
    (insert (format "%s at %s" romacs-desktop-view-tests--what romacs-desktop-view-tests--row))))

(romacs-desktop-view-define 'romacs-desktop-view-tests-mode
  :save (lambda () (and romacs-desktop-view-tests--what
                        (cons romacs-desktop-view-tests--what romacs-desktop-view-tests--row)))
  :fill #'romacs-desktop-view-tests--fill
  :refresh #'romacs-desktop-view-tests-refresh)

(defmacro romacs-desktop-view-tests--with (&rest body)
  "BODY with `record', a toy view of \"fruit\" at row 7 saved and killed."
  (declare (indent 0) (debug t))
  `(let ((romacs-desktop-view-tests--filled nil) (romacs-desktop-view-tests--failure nil)
         (romacs-desktop-view-tests--late nil)
         (warm-restart-activate-functions nil) (before (buffer-list)))
     (unwind-protect
         (save-window-excursion
           (delete-other-windows)
           (let ((record (romacs-desktop-view-tests--saved "fruit" 7)))
             (ignore record)
             ,@body))
       (dolist (buffer (seq-difference (buffer-list) before)) (kill-buffer buffer)))))

(defun romacs-desktop-view-tests--make (what row)
  "A live toy view of WHAT at ROW."
  (let ((buffer (generate-new-buffer "*toy*")))
    (with-current-buffer buffer
      (romacs-desktop-view-tests-mode)
      (setq romacs-desktop-view-tests--what what romacs-desktop-view-tests--row row))
    buffer))

(defun romacs-desktop-view-tests--record (buffer)
  "BUFFER's session record, taken through its registered handler."
  (let ((entry (seq-find (lambda (item) (eq buffer (plist-get item :buffer)))
                         (plist-get (warm-restart-plan) :buffers))))
    (should (eq (plist-get entry :strategy) 'handler))
    (warm-restart--record entry (list 0))))

(defun romacs-desktop-view-tests--saved (what row)
  "The record of a toy view of WHAT at ROW, its buffer killed."
  (let ((buffer (romacs-desktop-view-tests--make what row)))
    (unwind-protect (romacs-desktop-view-tests--record buffer) (kill-buffer buffer))))

(defun romacs-desktop-view-tests--restore (record)
  "RECORD's buffer restored as a session image does, nil when it declined."
  (let ((buffers (make-hash-table :test #'equal)))
    (should-not (warm-restart--restore-one record nil buffers))
    (let ((buffer (gethash (plist-get record :id) buffers 'missing)))
      (should-not (eq buffer 'missing))
      buffer)))

(defun romacs-desktop-view-tests--show (buffer)
  "Show BUFFER in the selected window, as redisplay notices it."
  (set-window-buffer (selected-window) buffer)
  (romacs--run-window-change-functions))

(ert-deftest romacs-desktop-view-restored-buffer-waits-for-its-first-window ()
  (romacs-desktop-view-tests--with
    (let* ((windows (current-window-configuration))
           (buffer (romacs-desktop-view-tests--restore record)))
      (should (window-configuration-equal-p windows (current-window-configuration)))
      (should (eq (buffer-local-value 'major-mode buffer) 'romacs-desktop-view-tests-mode))
      (should (equal (buffer-name buffer) "*toy*"))
      (should-not (warm-restart--activate))
      (romacs--run-window-change-functions)
      (should-not romacs-desktop-view-tests--filled)
      (should (with-current-buffer buffer (romacs-desktop-view-unseen-p)))
      (romacs-desktop-view-tests--show buffer)
      (should (equal romacs-desktop-view-tests--filled '(("*toy*" "fruit" 7))))
      (should-not (with-current-buffer buffer (romacs-desktop-view-unseen-p)))
      ;; Once: neither another window nor a second showing reads it again.
      (set-window-buffer (split-window) buffer)
      (romacs--run-window-change-functions)
      (romacs-desktop-view-tests--show (get-buffer-create "*scratch*"))
      (romacs-desktop-view-tests--show buffer)
      (should (length= romacs-desktop-view-tests--filled 1)))))

(ert-deftest romacs-desktop-view-shown-buffer-fills-as-the-session-activates ()
  (romacs-desktop-view-tests--with
    (let ((buffer (romacs-desktop-view-tests--restore record)))
      (romacs-desktop-view-tests--show buffer)
      (should-not romacs-desktop-view-tests--filled)
      (should-not (warm-restart--activate))
      (romacs--run-window-change-functions)
      (should (length= romacs-desktop-view-tests--filled 1))
      (should (equal (with-current-buffer buffer (buffer-string)) "fruit at 7")))))

(ert-deftest romacs-desktop-view-unseen-buffer-saves-the-same-recipe ()
  (romacs-desktop-view-tests--with
    (let* ((buffer (romacs-desktop-view-tests--restore record))
           (again (romacs-desktop-view-tests--record buffer)))
      (should (equal (plist-get record :misc) '("fruit" . 7)))
      (should (equal (plist-get again :misc) (plist-get record :misc)))
      (kill-buffer buffer)
      (let ((buffer (romacs-desktop-view-tests--restore again)))
        (warm-restart--activate)
        (romacs-desktop-view-tests--show buffer)
        (should (equal romacs-desktop-view-tests--filled '(("*toy*" "fruit" 7))))))))

(ert-deftest romacs-desktop-view-failure-explains-keeps-its-recipe-and-retries ()
  (romacs-desktop-view-tests--with
    (let ((buffer (romacs-desktop-view-tests--restore record)))
      (warm-restart--activate)
      (setq romacs-desktop-view-tests--failure "The orchard is gone")
      (romacs-desktop-view-tests--show buffer)
      (with-current-buffer buffer
        (should (string-match-p "\\`The orchard is gone\\.\ng tries again\\." (buffer-string)))
        (should buffer-read-only)
        (should (equal (plist-get (romacs-desktop-view-tests--record buffer) :misc) '("fruit" . 7)))
        (setq romacs-desktop-view-tests--failure nil)
        (call-interactively (key-binding "g"))
        (should (equal (buffer-string) "fruit at 7"))
        ;; Settled: its live state is what is saved, and nothing refills it.
        (setq romacs-desktop-view-tests--row 9)
        (should (equal (plist-get (romacs-desktop-view-tests--record buffer) :misc) '("fruit" . 9)))
        (should-not (romacs-desktop-view-refill))
        (should (length= romacs-desktop-view-tests--filled 2))))))

(ert-deftest romacs-desktop-view-opening-an-unseen-buffer-fills-it-once ()
  (romacs-desktop-view-tests--with
    (let ((buffer (romacs-desktop-view-tests--restore record)))
      (warm-restart--activate)
      (should (with-current-buffer buffer (romacs-desktop-view-refill)))
      (should-not romacs-desktop-view-tests--filled)
      (romacs-desktop-view-tests--show buffer)
      (should (length= romacs-desktop-view-tests--filled 1)))))

(ert-deftest romacs-desktop-view-key-reads-it-anew-until-its-data-comes ()
  (romacs-desktop-view-tests--with
    (let ((buffer (romacs-desktop-view-tests--restore record)) (romacs-desktop-view-tests--late t))
      (warm-restart--activate)
      ;; Unseen, it still waits for its window.
      (with-current-buffer buffer (call-interactively (key-binding "g")))
      (should-not romacs-desktop-view-tests--filled)
      (romacs-desktop-view-tests--show buffer)
      (with-current-buffer buffer
        ;; Whatever became of the read under way, the key starts another.
        (call-interactively (key-binding "g"))
        (should (length= romacs-desktop-view-tests--filled 2))
        (should (equal (romacs-desktop-view-recipe) '("fruit" . 7)))
        (romacs-desktop-view-tests--answer)
        (should-not (romacs-desktop-view-refill))
        (should-not (romacs-desktop-view-recipe))))))

(ert-deftest romacs-desktop-view-quit-while-filling-is-read-by-its-key ()
  "One quit ends the fill, and nothing but its key starts another.
In a command that is one C-g.  Between commands the first C-g is a key and
the second quits (crates/romacs-vm-gui/tests/quit_in_host_lisp.rs)."
  (romacs-desktop-view-tests--with
    (let ((buffer (romacs-desktop-view-tests--restore record)) (romacs-desktop-view-tests--failure 'quit))
      (warm-restart--activate)
      ;; It ends the fill alone, as it does any window change function.
      (romacs-desktop-view-tests--show buffer)
      (dolist (next (list (get-scratch-buffer-create) buffer))
        (romacs-desktop-view-tests--show next))
      (should (length= romacs-desktop-view-tests--filled 1))
      (with-current-buffer buffer
        (should (equal (buffer-string) "Reading was stopped.\ng tries again."))
        (should (equal (romacs-desktop-view-recipe) '("fruit" . 7)))
        ;; Its key's own quit is the command's.
        (should (eq 'quit (condition-case nil (call-interactively (key-binding "g")) (quit 'quit))))
        (setq romacs-desktop-view-tests--failure nil)
        (call-interactively (key-binding "g"))
        (should (length= romacs-desktop-view-tests--filled 3))
        (should (equal (buffer-string) "fruit at 7"))
        (should-not (romacs-desktop-view-recipe))))))

(ert-deftest romacs-desktop-view-claimed-buffer-waits-no-more ()
  (romacs-desktop-view-tests--with
    (dolist (early '(t nil))
      (let ((runs 0) (buffer (generate-new-buffer "*claimed*")) (warm-restart-passive t))
        (with-current-buffer buffer
          (romacs-desktop-view-when-shown (lambda () (cl-incf runs)))
          (when early (should (romacs-desktop-view-claim))))
        (setq warm-restart-passive nil)
        (warm-restart--activate)
        (unless early (with-current-buffer buffer (should (romacs-desktop-view-claim))))
        (romacs-desktop-view-tests--show buffer)
        (should (= runs 0))
        (should-not (with-current-buffer buffer (romacs-desktop-view-claim)))))))

(ert-deftest romacs-desktop-view-fills-what-its-user-changed-it-to ()
  (romacs-desktop-view-tests--with
    (let ((buffer (romacs-desktop-view-tests--restore record)) (romacs-desktop-view-tests--late t))
      (warm-restart--activate)
      (romacs-desktop-view-tests--show buffer)
      (with-current-buffer buffer
        (setq romacs-desktop-view-tests--what "bread")
        (should (romacs-desktop-view-supersede))
        (should (equal (car romacs-desktop-view-tests--filled) '("*toy*" "bread" 7)))
        (should (equal (romacs-desktop-view-save nil) '("bread" . 7)))
        (romacs-desktop-view-tests--answer)
        ;; Read, it is the mode's own to change.
        (should-not (romacs-desktop-view-supersede))
        (should (length= romacs-desktop-view-tests--filled 2))))))

(ert-deftest romacs-desktop-view-entering-the-mode-again-drops-the-recipe ()
  (romacs-desktop-view-tests--with
    (let ((buffer (romacs-desktop-view-tests--restore record)))
      (warm-restart--activate)
      (with-current-buffer buffer (romacs-desktop-view-tests-mode))
      (romacs-desktop-view-tests--show buffer)
      (should-not romacs-desktop-view-tests--filled))))

(ert-deftest romacs-desktop-view-keeps-a-live-view-of-the-same-thing ()
  (romacs-desktop-view-tests--with
    (let ((live (romacs-desktop-view-tests--make "fruit" 1))
          (other (romacs-desktop-view-tests--saved "bread" 2)))
      (should (eq (romacs-desktop-view-tests--restore record) live))
      (should-not (with-current-buffer live (romacs-desktop-view-unseen-p)))
      (should-not (eq (romacs-desktop-view-tests--restore (plist-put other :name "*toy*")) live)))))

(ert-deftest romacs-desktop-view-saves-only-plain-public-data ()
  (romacs-desktop-view-tests--with
    (dolist (what (list (propertize "tag:x" 'romacs-secret t)
                        (list "a" (list (concat "b" (propertize "c" 'romacs-secret t))))
                        (current-buffer) (make-hash-table) (lambda () 1)))
      (let ((record (romacs-desktop-view-tests--saved what 1)))
        (should-not (plist-get record :misc))
        (should-not (romacs-desktop-view-tests--restore record))))
    (let ((misc (plist-get (romacs-desktop-view-tests--saved (propertize "fruit" 'face 'bold) '(1 . x)) :misc)))
      (should (equal-including-properties misc '("fruit" 1 . x))))
    (let ((buffer (romacs-desktop-view-tests--make "fruit" 1)))
      (with-current-buffer buffer
        (setq-local warm-restart-left-out "left out")
        (should-not (romacs-desktop-view-save nil))))))

(ert-deftest romacs-desktop-view-comes-back-from-a-desktop-file ()
  (romacs-desktop-view-tests--with
    (let ((dir (make-temp-file "romacs-desktop-view-" t))
          (desktop-restore-frames nil) (desktop-save-mode nil)
          (desktop-restore-eager t) (desktop-load-locked-desktop t))
      (unwind-protect
          (let ((buffer (romacs-desktop-view-tests--make "fruit" 7)))
            (desktop-save dir t)
            (kill-buffer buffer)
            ;; `desktop-read' does nothing in batch.
            (let ((noninteractive nil) (inhibit-interaction t) (desktop-dirname nil)) (desktop-read dir))
            (let ((buffer (get-buffer "*toy*")))
              (should (with-current-buffer buffer (romacs-desktop-view-unseen-p)))
              (should-not romacs-desktop-view-tests--filled)
              (romacs-desktop-view-tests--show buffer)
              (should (equal romacs-desktop-view-tests--filled '(("*toy*" "fruit" 7))))))
        (delete-directory dir t)))))

;; A window that is not selected keeps a point of its own.
(ert-deftest romacs-desktop-view-saves-and-moves-its-windows-points ()
  (romacs-desktop-view-tests--with
    (let ((buffer (romacs-desktop-view-tests--make "fruit" nil)) (window (split-window)))
      (put 'romacs-desktop-view-tests-point-mode 'romacs-desktop-view
           (list :save (lambda () (cons "point" (point)))))
      (with-current-buffer buffer
        (let ((inhibit-read-only t)) (insert "one\ntwo\nthree"))
        (goto-char (point-min))
        (setq major-mode 'romacs-desktop-view-tests-point-mode))
      (set-window-buffer window buffer)
      (set-window-point window 5)
      (with-current-buffer buffer
        (should (equal (romacs-desktop-view-save nil) '("point" . 5)))
        (should (= (point) 1))
        (romacs-desktop-view-goto 9)
        (should (= (point) (window-point window) 9))))))

(provide 'romacs-desktop-view-tests)
;;; romacs-desktop-view-tests.el ends here
