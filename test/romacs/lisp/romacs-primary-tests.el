;;; romacs-primary-tests.el --- Offering and pasting the primary selection  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'romacs-primary)
(require 'romacs-pgtk)

(defvar romacs-primary-tests--said nil "What was said, newest first.")

(defmacro romacs-primary-tests--with (text &rest body)
  "BODY in a window on a buffer of TEXT, point at its start.
`(answer TEXT)' has the asked owner give TEXT, or signal it when a list.
`offered' is what other programs were offered, newest first."
  (declare (indent 1))
  `(let ((offered nil) (asked nil) (given nil) (romacs-primary-tests--said nil)
         (romacs-primary--offered nil) (romacs-primary--timer nil) (select-active-regions t) (transient-mark-mode t))
     (with-temp-buffer
       (save-window-excursion
         (set-window-buffer nil (current-buffer))
         (insert ,text)
         (goto-char (point-min))
         (cl-letf (((symbol-function 'display-selections-p) #'always)
                   ((symbol-function 'gui-set-selection) (lambda (type text) (should (eq type 'PRIMARY)) (push (substring-no-properties text) offered)))
                   ((symbol-function 'run-at-time) (lambda (_time _repeat function &rest args) (setq asked (append asked (list (cons function args))))))
                   ((symbol-function 'run-with-idle-timer) (lambda (&rest _) (timer-create)))
                   ((symbol-function 'romacs-pgtk-primary) (lambda () (if (consp given) (signal (car given) (cdr given)) given)))
                   ((symbol-function 'message) (lambda (format &rest args) (push (apply #'format-message format args) romacs-primary-tests--said))))
           (cl-flet ((answer (text) (setq given text) (apply (pop asked)))
                     (select (start end) (goto-char end) (push-mark start t t)))
             (ignore #'answer #'select)
             (unwind-protect (progn ,@body) (romacs-primary--ended))))))))

(ert-deftest romacs-primary-text-typed-meanwhile-stays-after-the-paste ()
  (romacs-primary-tests--with "one two"
    (goto-char 5)
    (romacs-primary-yank)
    (should (equal (buffer-string) "one two"))
    (insert "typed ")
    (answer "καλημέρα ")
    (should (equal (buffer-string) "one καλημέρα typed two"))
    (should (looking-at-p "two"))))

(ert-deftest romacs-primary-point-left-there-moves-past-the-paste ()
  (romacs-primary-tests--with "one two"
    (goto-char 5)
    (let ((other (split-window)) (buffer (current-buffer)))
      (set-window-point other 5)
      (romacs-primary-yank)
      (with-temp-buffer (answer "and "))
      (should (eq (current-buffer) buffer))
      (should (= (window-point other) 9)))
    (should (= (point) 9))
    (should (= (mark t) 5))
    ;; Shown no more when the answer comes, it keeps point there too.
    (romacs-primary-yank)
    (set-window-buffer nil (get-buffer-create "*scratch*"))
    (answer "so ")
    (should (= (point) 12))))

(ert-deftest romacs-primary-a-place-that-is-gone-gets-nothing-and-says-so ()
  (romacs-primary-tests--with "text"
    (romacs-primary-yank)
    (setq buffer-read-only t)
    (answer "new ")
    (setq buffer-read-only nil)
    (should (string-match-p "Nothing pasted.*read-only" (pop romacs-primary-tests--said)))
    (with-current-buffer (generate-new-buffer "gone")
      (romacs-primary-yank)
      (kill-buffer))
    (answer "new ")
    (should (string-match-p "Nothing pasted.*gone" (pop romacs-primary-tests--said)))
    (dolist (nothing '((error "The owner did not answer") (quit) nil ""))
      (romacs-primary-yank)
      (answer nothing)
      (should (string-match-p "Nothing pasted" (pop romacs-primary-tests--said))))
    (should (equal (buffer-string) "text"))))

(ert-deftest romacs-primary-a-place-narrowed-away-gets-nothing ()
  (romacs-primary-tests--with "one two three"
    (goto-char 1)
    (romacs-primary-yank)
    (narrow-to-region 5 8)
    (answer "new ")
    (widen)
    (should (equal (buffer-string) "one two three"))
    (should (string-match-p "Nothing pasted" (car romacs-primary-tests--said)))))

(ert-deftest romacs-primary-a-late-paste-leaves-the-yank-before-it-alone ()
  (romacs-primary-tests--with "one two three"
    (goto-char 5)
    (romacs-primary-yank)
    (goto-char (point-max))
    (push-mark nil t)
    (insert " yanked")
    (let ((last-command 'yank))
      (answer "late ")
      (should (equal (buffer-substring (mark t) (point)) " yanked"))
      (while asked (apply (pop asked)))
      (should-not last-command))
    (should (equal (buffer-string) "one late two three yanked"))))

(ert-deftest romacs-primary-a-region-come-back-to-is-not-offered-again ()
  (romacs-primary-tests--with "one two three"
    (select 1 4)
    (romacs-primary--idle)
    (let ((buffer (current-buffer)))
      (with-temp-buffer
        (set-window-buffer nil (current-buffer))
        (romacs-primary--idle))
      (set-window-buffer nil buffer))
    (run-hooks 'activate-mark-hook)
    (romacs-primary--idle)
    (should (equal offered '("one")))))

(ert-deftest romacs-primary-a-selection-is-offered-once ()
  (romacs-primary-tests--with "one two three"
    (select 1 4)
    (let ((track-mouse t)) (romacs-primary--idle))
    (should-not offered)
    (romacs-primary--idle)
    (should (equal offered '("one")))
    ;; Another program selects now: no pause here and no end takes it back.
    (romacs-primary--idle)
    ;; Nor does output put in its buffer, before a command or by one.
    (dolist (began '(ignore romacs-primary--command))
      (funcall began)
      (save-excursion (goto-char (point-max)) (let (deactivate-mark) (insert " four")))
      (romacs-primary--idle))
    (should saved-region-selection)
    ;; `mouse-set-region' ends the region and sets it again.
    (deactivate-mark)
    (select 1 4)
    (romacs-primary--idle)
    (should (equal offered '("one")))
    ;; Selected anew after a while, the same text is this session's again.
    (deactivate-mark)
    (romacs-primary--idle)
    (select 1 4)
    (romacs-primary--idle)
    (goto-char 8)
    (romacs-primary--idle)
    (should (equal offered '("one two" "one" "one")))
    (deactivate-mark)
    (romacs-primary--idle)
    (should-not romacs-primary--timer)))

(ert-deftest romacs-primary-a-selection-ended-at-once-is-offered-too ()
  (romacs-primary-tests--with "one two three"
    (select 5 8)
    (deactivate-mark)
    (should (equal offered '("two")))
    (romacs-primary--idle)
    ;; A command that changed the region first: what it held.
    (select 5 8)
    (run-hooks 'pre-command-hook)
    (delete-region 5 8)
    (should (equal saved-region-selection "two"))
    (deactivate-mark)
    (should (equal offered '("two" "two")))
    (should-not saved-region-selection)))

(ert-deftest romacs-primary-a-region-past-the-limit-is-not-copied ()
  (romacs-primary-tests--with "one two three"
    (let ((region-extract-function (lambda (_) (error "Copied"))))
      (cl-letf (((symbol-function 'region-end) (lambda () (+ 2 romacs-primary-limit))))
        (select 1 4)
        (romacs-primary--idle)))
    (setq saved-region-selection (make-string (1+ romacs-primary-limit) ?x) romacs-primary--size (length saved-region-selection))
    (deactivate-mark)
    (should-not offered)))

(ert-deftest romacs-primary-own-text-keeps-its-properties ()
  (let* ((own (propertize "own" 'yank-handler '(ignore))) (desktop "own")
         (romacs-pgtk--selections `((PRIMARY . ,own))) (romacs-pgtk--offered '((PRIMARY . "own"))))
    (cl-letf (((symbol-function 'romacs--clipboard-text) (lambda (&optional primary) (should primary) desktop)))
      (should (eq (romacs-pgtk-primary) own))
      (setq desktop "theirs")
      (should (equal (romacs-pgtk-primary) "theirs"))
      (dolist (_ '(1 2)) (should-not (pgtk-selection-owner-p 'PRIMARY))))))

(ert-deftest romacs-primary-a-selection-made-while-asking-is-kept ()
  (let ((romacs-pgtk--selections (list (cons 'PRIMARY "old"))) (romacs-pgtk--offered (list (cons 'PRIMARY "old"))))
    (cl-letf (((symbol-function 'romacs-pgtk--frame) #'ignore)
              ((symbol-function 'romacs--primary-offer) #'ignore)
              ((symbol-function 'romacs--clipboard-text)
               (lambda (&rest _) (pgtk-own-selection-internal 'PRIMARY "new") "theirs")))
      (should (pgtk-selection-owner-p 'PRIMARY))
      (should (equal (alist-get 'PRIMARY romacs-pgtk--selections) "new")))))

(provide 'romacs-primary-tests)

;;; romacs-primary-tests.el ends here
