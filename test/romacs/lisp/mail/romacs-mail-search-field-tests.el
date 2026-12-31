;;; romacs-mail-search-field-tests.el --- The field over a list of threads -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Searches and filters are typed by their keys over lists of a real daemon
;; with a private index of invented mail.

;;; Code:

(require 'ert)
(require 'cl-lib)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-mail-place-test-support)
  (require 'romacs-mail-field-test-support))

(defun romacs-mail-search-field-tests--subjects ()
  "The first words of the subjects this list shows, each once."
  (delete-dups (cl-loop for row in (romacs-list-shown-rows) for text = (aref (plist-get row :cells) 4)
                        collect (and (string-match "Boats\\|Lamps" text) (match-string 0 text)))))

(defun romacs-mail-search-field-tests--field (&optional count)
  "What the field over this list says, or nil without one; with COUNT, the text
at its right."
  (when (< (point-min) (romacs-list-rows--from))
    (let ((said (split-string (buffer-substring-no-properties (point-min) (1- (romacs-list-rows--from))) "· ")))
      (if count (cadr said) (string-trim (car said) "[^[:alnum:]*]+")))))

(defun romacs-mail-search-field-tests--view (&optional window)
  "All there is of WINDOW's view that a search given up must leave.  Places are
rows and columns: rows read again may have less text before them."
  (let ((window (or window (selected-window))))
    (with-current-buffer (window-buffer window)
      (cl-flet ((place (at) (and at (save-excursion (goto-char at)
                                                    (list (or (get-text-property (pos-bol) 'romacs-list-id) (pos-bol)) (- at (pos-bol)))))))
        (list (current-buffer) (place (window-start window)) (window-vscroll window t) (place (window-point window))
              (place (mark t)) mark-active
              (romacs-mail-search-state-query romacs-mail-search--state) (romacs-mail-search-filtered-p)
              (romacs-mail-search-state-total romacs-mail-search--state) (romacs-mail-search-field-tests--field))))))

(defun romacs-mail-search-field-tests--same (keys &rest does)
  "Type KEYS with DOES and check that every window is as it was, with no prompt."
  (let ((views (mapcar #'romacs-mail-search-field-tests--view (window-list))))
    (apply #'romacs-mail-search-field-tests--type keys does)
    (should-not (active-minibuffer-window))
    (should (romacs-mail-e2e--wait #'romacs-mail-search-field-tests--settled-p))
    (should (equal (cons keys (mapcar #'romacs-mail-search-field-tests--view (window-list))) (cons keys views)))))

(defun romacs-mail-search-field-tests--scroll-to (row)
  "Have the selected window begin with ROW, counted from 0, and point there."
  (goto-char (romacs-list-rows--from))
  (forward-line row)
  (set-window-start nil (point))
  (set-window-point nil (point))
  (romacs-mail-point-seen))

;;; Whose a list is

;; Red when a search accepted elsewhere takes the list a filter is being typed
;; over, and `*' then tags what that prompt does not say.
(ert-deftest romacs-mail-search-field-a-list-typed-over-is-not-taken ()
  (romacs-mail-search-field-tests--with 20
    (let ((first (current-buffer)) (window (selected-window)) (other (split-window)) (taken nil))
      (romacs-mail-search-field-tests--type
       "/ boats <f5> <f6> C-g"
       (lambda ()
         (with-selected-window other
           (switch-to-buffer (get-buffer-create "*scratch*"))
           (use-local-map (define-keymap "s" #'romacs-mail-search))
           ;; What was shown as it was typed is that list from then on.
           (romacs-mail-search-field-tests--type "s * <f5> RET")
           (set-buffer (window-buffer))
           (should (romacs-mail-e2e--wait #'romacs-mail-search-field-tests--settled-p))
           (setq taken (current-buffer))
           (should-not romacs-mail-search-typing-over)
           (should-not (eq taken first))
           (should (= 20 (length (romacs-list-shown-rows)))))
         (with-selected-window window
           (should (equal (romacs-mail-search-field-tests--subjects) '("Boats")))
           (goto-char (romacs-list-rows--from))
           (romacs-mail-point-seen)
           (romacs-mail-tag-all '(("probe"))))
         (should (length= (romacs-mail-identity-tests--tagged "probe") 2))))
      (should taken)
      ;; Nobody types there any more: it is the one of its words again.
      (with-selected-window other
        (romacs-mail-search-field-tests--list "*")
        (should (eq (current-buffer) first))))))

;; Red when a list is claimed only by the first key that changes what it shows.
(ert-deftest romacs-mail-search-field-a-second-reader-is-refused-from-the-start ()
  (romacs-mail-search-field-tests--with 20
    (let ((window (selected-window)))
      (dolist (keys '("/ <f6> C-g" "l <f6> C-g" "E <f6> C-g" "s <f6> C-g"))
        (romacs-mail-search-field-tests--same
         keys
         (lambda ()
           (with-selected-window window
             (dolist (command '(romacs-mail-search-filter romacs-mail-search-edit romacs-mail-search))
               (should-error (call-interactively command) :type 'user-error))
             (should-error (romacs-mail-search-filter-by-tag "inbox") :type 'user-error)))))
      ;; An error that ends the reading frees it too.
      (cl-letf (((symbol-function 'romacs-mail-read-query) (lambda (&rest _) (error "No"))))
        (dolist (command '(romacs-mail-search-filter romacs-mail-search-edit romacs-mail-search))
          (should-error (call-interactively command))
          (should-not romacs-mail-search-typing-over))))))

;;; What size it takes

;; Red when the size of the field is only carried by a list that was shown.
(ert-deftest romacs-mail-search-field-a-list-has-the-size-of-its-field ()
  (romacs-mail-home-tests--with-search
    (let ((sizes nil))
      (pcase-dolist (`(,zoom . ,keys) '((2 . "s x RET") (0 . "s x <f5> RET") (2 . "s RET") (1 . "s x <f5> <f6> RET") (2 . "s x <f5> RET")))
        (with-current-buffer home (text-scale-set zoom))
        (search keys (lambda () (kill-buffer (preview))))
        (push (with-current-buffer (window-buffer window) (list keys (romacs-ui-zoom))) sizes)
        (set-window-buffer window home)
        (set-buffer home))
      (should (equal (nreverse sizes) '(("s x RET" 2) ("s x <f5> RET" 0) ("s RET" 2) ("s x <f5> <f6> RET" 1) ("s x <f5> RET" 2))))
      ;; One opened by no field keeps its own.
      (romacs-mail-search "x")
      (with-current-buffer (window-buffer window) (should (= (romacs-ui-zoom) 2))))))

;;; Given up

;; Red when C-g leaves another row, start, filter or mark in any window, or a
;; field scrolled away stays brought back.
(ert-deftest romacs-mail-search-field-given-up-leaves-the-view-as-it-was ()
  (romacs-mail-search-field-tests--with 260
    (let ((keys '("s C-g" "s boats <f5> C-g" "s nothinghere <f5> C-g" "E C-g" "E C-a C-k boats <f5> C-g" "/ C-g" "/ boats <f5> C-g" "l nothinghere <f5> C-g")))
      ;; With the field, then scrolled off by its own height.
      (mapc #'romacs-mail-search-field-tests--same keys)
      (romacs-mail-search-field-tests--scroll-to 0)
      (should (= (window-start) (romacs-list-rows--from)))
      (mapc #'romacs-mail-search-field-tests--same keys)
      ;; Past the first page of rows, with a region, narrowed or not.
      (goto-char (point-max))
      (while (< (length (romacs-list-shown-rows)) 260)
        (goto-char (point-max))
        (should (romacs-list-rows-grow)))
      (romacs-mail-search-field-tests--scroll-to 230)
      (push-mark (pos-bol 4) t t)
      (mapc #'romacs-mail-search-field-tests--same keys)
      (romacs-mail-search-filter "lamps")
      (should (romacs-mail-e2e--wait #'romacs-mail-search-field-tests--settled-p))
      (romacs-mail-search-field-tests--scroll-to 40)
      (push-mark (pos-bol 3) t t)
      (mapc #'romacs-mail-search-field-tests--same keys))))

;; Red when the other window on a list goes along with the one typed in.
(ert-deftest romacs-mail-search-field-given-up-leaves-both-windows ()
  (romacs-mail-search-field-tests--with 60
    (let ((other (split-window)))
      (romacs-mail-search-field-tests--scroll-to 0)
      (with-selected-window other (romacs-mail-search-field-tests--scroll-to 25))
      (dolist (keys '("s boats <f5> C-g" "E C-a C-k boats <f5> C-g" "/ C-g" "/ boats <f5> C-g"))
        (romacs-mail-search-field-tests--same keys))
      (with-selected-window other
        (romacs-mail-search-field-tests--same "/ boats <f5> C-g")))))

(defun romacs-mail-search-field-tests--deletes (keys said &rest does)
  "With m109 seen at row 10 of 30, type KEYS with DOES and check that `d' then
deletes that mail or, with SAID, first says that it is another's turn."
  (let ((list (current-buffer)))
    (romacs-mail-search-field-tests--scroll-to 4)
    (romacs-mail-place-tests--go "m109")
    (romacs-mail-point-seen)
    (apply #'romacs-mail-search-field-tests--type keys does)
    (should (eq (window-buffer) list))
    (should (romacs-mail-e2e--wait #'romacs-mail-search-field-tests--settled-p))
    (romacs-list-rows--freshen t)
    (should (equal (list keys said) (list keys (and (romacs-mail-place-tests--deletes-only "m109") t))))))

;; Red when a reader has the place it came from by a number of the index before:
;; `d' then deletes the mail that has that number now.
(ert-deftest romacs-mail-search-field-given-up-over-a-new-index-is-on-its-mail ()
  (dolist (late '(nil t))
    (dolist (keys (if late '("s boats <f5> <f6> C-g" "/ <f6> C-g" "/ boats <f5> <f6> C-g")
                    '("s boats <f5> <f6> C-g" "E C-a C-k boats <f5> <f6> C-g" "s <f6> C-g" "E <f6> C-g" "/ <f6> C-g" "l <f6> C-g")))
      (romacs-mail-search-field-tests--with 30
        (let ((other (split-window)))
          (with-selected-window other (romacs-mail-place-tests--go "m123"))
          (romacs-mail-search-field-tests--deletes
           keys nil
           (lambda ()
             ;; The list hears of the new index before the search is given up, or after.
             (let ((romacs-mail-reconnect-functions (unless late romacs-mail-reconnect-functions)))
               (rebuild (cl-loop for n below 30 collect (list (number-to-string (+ 300 n)) (format "new%d" n) "New"))
                        (romacs-mail-search-field-tests--mails 30))
               (when late (run-at-time 0 nil #'romacs-mail-search--on-reconnect)))))
          (should (equal (list keys "m123") (list keys (romacs-mail-place-tests--id other)))))))))

;; Red when a mail that went while something was typed leaves another selected,
;; and the next command acts on that.
(ert-deftest romacs-mail-search-field-given-up-selects-no-other-mail ()
  (dolist (keys '("s boats <f5> <f6> C-g" "/ <f6> C-g" "/ boats <f5> <f6> C-g"))
    (romacs-mail-search-field-tests--with 30
      (romacs-mail-search-field-tests--deletes
       keys t (lambda () (rebuild (cl-remove "m109" (romacs-mail-search-field-tests--mails 30) :key #'cadr :test #'equal)))))
    ;; It is in the index still, and not in the list.
    (romacs-mail-search-field-tests--with 30
      (romacs-mail-search-field-tests--list "tag:inbox")
      (let ((list (current-buffer)))
        (romacs-mail-search-field-tests--deletes
         keys t
         (lambda ()
           (let* ((heard nil) (romacs-mail-changed-functions `(,@romacs-mail-changed-functions ,(lambda (_) (setq heard t)))))
             (romacs-mail-tag-named (romacs-mail-term 'thread (romacs-mail-identity-tests--name "m109")) nil '("inbox"))
             (should (romacs-mail-e2e--wait
                      (lambda () (and heard (with-current-buffer list (romacs-mail-search-field-tests--settled-p)))))))))))))

;; Red when a filter given up is still to be undone by the daemon: what comes
;; before that answer then finds the list as the filter had it.
(ert-deftest romacs-mail-search-field-given-up-is-given-up-at-once ()
  (dolist (next '("/ boats <f5> C-g" "s boats <f5> C-g" lost restart))
    (romacs-mail-search-field-tests--with 30
      (romacs-mail-search-field-tests--scroll-to 4)
      (romacs-mail-place-tests--go "m109")
      (let* ((list (current-buffer)) (record nil))
        (romacs-mail-search-field-tests--type
         "/ boats <f5> <f6> C-g" (lambda () (setq record (romacs-mail-desktop-tests--record list))))
        (pcase next
          ((pred stringp) (romacs-mail-search-field-tests--type next))
          ('lost (romacs-mail-disconnect)
                 (setq romacs-mail--was-connected t)
                 (romacs-mail-connect)
                 (should (romacs-mail-e2e--wait #'romacs-mail-connected-p)))
          ;; Saved while the filter was typed.
          ('restart (setq list (romacs-mail-desktop-tests--restart list record))
                    (romacs-mail-desktop-tests--show list)
                    (should (romacs-mail-e2e--wait (lambda () (not (romacs-desktop-view-recipe)))))))
        (set-buffer list)
        (should (romacs-mail-e2e--wait #'romacs-mail-search-field-tests--settled-p))
        (romacs-list-rows--freshen t)
        (should (equal (list next "m109") (list next (romacs-mail-place-tests--here))))
        (should-not (romacs-mail-place-tests--type "d"))
        (should (equal (list next '("m109")) (list next (romacs-mail-identity-tests--tagged "deleted"))))))))

;; Red when the daemon works on for a search that nobody waits for any more.
(ert-deftest romacs-mail-search-field-given-up-is-cancelled ()
  (romacs-mail-search-field-tests--with 30
    ;; A daemon that does not know `cancel' is sent none.
    (should (romacs-mail-find-capable-p "cancel"))
    (dolist (keys '("s boats C-g" "s boats C-a C-k <f6> C-g"))
      (let ((sent nil) (emptied nil) (send (symbol-function 'romacs-agent-rpc-send)))
        (cl-letf (((symbol-function 'romacs-agent-rpc-send)
                   (lambda (rpc request)
                     (push (cons (gethash "method" request) (gethash "id" (if (equal (gethash "method" request) "cancel") (gethash "params" request) request))) sent)
                     (funcall send rpc request)))
                  ;; No answer comes while keys are typed.
                  ((symbol-function 'sit-for) #'always))
          (romacs-mail-search-field-tests--type keys (lambda () (setq emptied (seq-count (lambda (each) (equal (car each) "cancel")) sent)))))
        (let ((asked (cl-loop for (method . id) in sent when (equal method "search") collect id)))
          (should asked)
          ;; Already as the field is emptied, not only as it goes.
          (when emptied (should (= emptied (length asked))))
          (should (equal (list keys asked) (list keys (cl-loop for (method . id) in sent when (equal method "cancel") collect id)))))))))

;; Red when emptying the field has the rows under it back where they were, and
;; the field one types in off the window.
(ert-deftest romacs-mail-search-field-stays-in-view-while-it-is-typed-in ()
  (romacs-mail-search-field-tests--with 60
    (romacs-mail-search-field-tests--scroll-to 25)
    (let* ((list (current-buffer)) (window (selected-window)) (looked 0)
           (look (lambda ()
                   (should (romacs-mail-e2e--wait (lambda () (eq (window-buffer window) list))))
                   (should (= (window-start window) (point-min)))
                   (should (romacs-ui-field-typed-p window))
                   (cl-incf looked))))
      (dolist (keys '("s boats <f5> C-a C-k <f6> lamps <f5> C-a C-k <f6> C-g" "E C-a C-k <f6> boats <f5> C-a C-k <f6> C-g"))
        (romacs-mail-search-field-tests--same keys (lambda () (with-current-buffer list (funcall look))) (lambda () (with-current-buffer list (funcall look)))))
      (should (= looked 4)))))

;;; Taken

;; Red when RET shows what a list of that name was narrowed to, or nothing,
;; until the daemon has answered again.
(ert-deftest romacs-mail-search-field-taken-shows-what-it-showed ()
  (romacs-mail-search-field-tests--with 50
    (let ((list (current-buffer)) (window (selected-window)) (other (split-window)))
      (dolist (from '("*scratch*" nil))
        (with-current-buffer list (romacs-mail-search-filter "boats"))
        (should (romacs-mail-e2e--wait (lambda () (with-current-buffer list (romacs-mail-search-field-tests--settled-p)))))
        (when from
          (switch-to-buffer (get-buffer-create from))
          (use-local-map (define-keymap "s" #'romacs-mail-search)))
        (romacs-mail-search-field-tests--type "s * <f5> RET")
        (cl-flet ((check ()
                    (should (eq (window-buffer) list))
                    (should (eq (window-buffer other) list))
                    (with-current-buffer list
                      (should (equal (list 50 "*" '("Lamps" "Boats"))
                                     (list (length (romacs-list-shown-rows)) (romacs-mail-search-field-tests--field) (romacs-mail-search-field-tests--subjects))))
                      (should-not (romacs-mail-search-state-refuses romacs-mail-search--state))
                      (should (= (window-start window) (point-min)))
                      (should (= (window-point window) (romacs-list-rows--from))))))
          ;; No answer can have come yet.
          (check)
          (should-not (get-buffer "*romacs-mail-search*"))
          (set-buffer list)
          (should (romacs-mail-e2e--wait #'romacs-mail-search-field-tests--settled-p))
          (check)))
      ;; It is a list like any.
      (romacs-mail-place-tests--go "m149")
      (should-not (romacs-mail-place-tests--type "d"))
      (should (equal '("m149") (romacs-mail-identity-tests--tagged "deleted"))))))

;; Red when what RET selects does not count as seen: `d' then refuses once.
(ert-deftest romacs-mail-search-field-taken-is-seen ()
  (dolist (keys '("s * <f5> RET" "s * RET" "s RET" "E RET" "/ boats <f5> RET" "/ boats RET" "/ RET" "/ * RET" "/ * <f5> RET"))
    (romacs-mail-search-field-tests--with 20
      (romacs-mail-place-tests--go "m105")
      (romacs-mail-search-field-tests--type keys)
      (set-buffer (window-buffer))
      (should (romacs-mail-e2e--wait #'romacs-mail-search-field-tests--settled-p))
      (let ((here (romacs-mail-place-tests--here)))
        (when (string-prefix-p "/ *" keys) (should (equal "m119" here)))
        (should (equal (list keys nil) (list keys (romacs-mail-place-tests--type "d"))))
        (should (equal (list keys (list here)) (list keys (romacs-mail-identity-tests--tagged "deleted"))))))))

(ert-deftest romacs-mail-search-field-refused-filter-keeps-the-selection ()
  (romacs-mail-search-field-tests--with 15
    (romacs-mail-place-tests--go "m105")
    (romacs-mail-search-field-tests--type "/ ( RET")
    (set-buffer (window-buffer))
    (should (romacs-mail-e2e--wait #'romacs-mail-search-field-tests--settled-p))
    (should (equal "m105" (romacs-mail-place-tests--here)))
    (should-not (romacs-mail-place-tests--type "d"))
    (should (equal '("m105") (romacs-mail-identity-tests--tagged "deleted")))))

;; A filter must never finish its base's quote or group and offer unrelated rows to `*'.
(ert-deftest romacs-mail-search-field-refused-search-stays-refused ()
  (romacs-mail-search-field-tests--with 15
    (dolist (keys '("s \"boats RET" "/ red\" SPC or SPC lamps RET" "s ((boats RET" "/ or SPC lamps) RET"))
      (romacs-mail-search-field-tests--type keys)
      (set-buffer (window-buffer))
      (should (romacs-mail-e2e--wait (lambda () (not (romacs-mail-view-asked-p "search")))))
      (should (romacs-mail-search-state-refuses romacs-mail-search--state))
      (should-not (romacs-list-shown-rows))
      ;; Asked again it is refused again: the key named is the one that edits it.
      (should (string-match "^\\(.\\) edits the search" (buffer-string)))
      (should (eq (key-binding (match-string-no-properties 1 (buffer-string))) #'romacs-mail-search-edit))
      (should-error (romacs-mail-point) :type 'user-error))))

;; Red when a mark that waits for its row to be shown is taken for a window.
(ert-deftest romacs-mail-search-field-a-mark-far-down-waits ()
  (romacs-mail-search-field-tests--with 300
    (goto-char (point-max))
    (while (< (length (romacs-list-shown-rows)) 300)
      (goto-char (point-max))
      (should (romacs-list-rows-grow)))
    (romacs-mail-search-field-tests--scroll-to 270)
    (push-mark (point) t)
    (let ((marked (romacs-mail-place-tests--here)))
      (romacs-mail-search-field-tests--scroll-to 10)
      (romacs-list-rows-redraw)
      (should (< (length (romacs-list-shown-rows)) 271))
      (dolist (keys '("/ C-g" "/ boats <f5> C-g" "s * <f5> RET"))
        (romacs-mail-search-field-tests--type keys)
        (should (romacs-mail-e2e--wait #'romacs-mail-search-field-tests--settled-p)))
      (while (< (length (romacs-list-shown-rows)) 300)
        (goto-char (point-max))
        (should (romacs-list-rows-grow)))
      (goto-char (mark t))
      (should (equal marked (romacs-mail-place-tests--here))))))

;; Red when a filter goes to whatever buffer is current once its list is gone:
;; `d' then deletes a mail nobody selected, and what was typed is still in the way.
(ert-deftest romacs-mail-search-field-a-filter-is-for-the-list-it-was-typed-over ()
  (dolist (keys '("/ 105 SPC or SPC 107 <f5> <f6> RET" "/ 105 SPC or SPC 107 <f6> RET" "/ <f6> RET" "t inbox <f6> RET"))
    (romacs-mail-search-field-tests--with 30
      (let ((other (current-buffer)))
        (romacs-mail-place-tests--go "m109")
        (romacs-mail-search-field-tests--list "lamps")
        (let ((list (current-buffer)))
          (should-error (romacs-mail-search-field-tests--type keys (lambda () (kill-buffer list) (set-window-buffer (minibuffer-selected-window) other)))
                        :type 'user-error)
          (should-not (active-minibuffer-window))
          (should-not (buffer-live-p list)))
        (switch-to-buffer other)
        (should (equal (list keys "m109" nil "*" "*")
                       (list keys (romacs-mail-place-tests--here) (romacs-mail-search-filtered-p)
                             (romacs-mail-search-state-query romacs-mail-search--state) (romacs-mail-search-field-tests--field))))
        ;; Nothing is left of it that what is typed next would run into.
        (should-not (get-buffer "*romacs-mail-search*"))
        (romacs-mail-search-field-tests--type "/ boats <f5> RET")
        (should (equal (romacs-mail-search-field-tests--subjects) '("Boats")))))
    ;; What is searched for has a list of its own, whatever it was typed over.
    (romacs-mail-search-field-tests--with 30
      (dolist (keys '("E C-a C-k boats <f5> <f6> RET" "s boats <f5> <f6> RET" "s boats <f6> RET"))
        (romacs-mail-search-field-tests--list "lamps")
        (let ((list (current-buffer)))
          (romacs-mail-search-field-tests--type keys (lambda () (kill-buffer list))))
        (set-buffer (window-buffer))
        (should (romacs-mail-e2e--wait #'romacs-mail-search-field-tests--settled-p))
        (should (equal (list keys "boats" '("Boats")) (list keys (romacs-mail-search-field-tests--field) (romacs-mail-search-field-tests--subjects))))
        (romacs-mail-search-field-tests--same "/ 105 SPC or SPC 107 <f5> C-g")
        (kill-buffer)))))

;; Red when a search accepted before its answer shows what the list of that name
;; was narrowed to, and never asks.
(ert-deftest romacs-mail-search-field-taken-before-its-answer-is-asked-for ()
  (romacs-mail-search-field-tests--with 50
    (romacs-mail-search-filter "boats")
    (should (romacs-mail-e2e--wait #'romacs-mail-search-field-tests--settled-p))
    (let ((receive (symbol-function 'romacs-mail--receive)) (held nil))
      (cl-letf (((symbol-function 'romacs-mail--receive) (lambda (&rest answer) (push answer held))))
        (romacs-mail-search-field-tests--type
         "s * <f6> RET"
         (lambda ()
           (should (romacs-mail-e2e--wait
                    (lambda () (when-let* ((preview (get-buffer "*romacs-mail-search*")))
                                 (romacs-mail-search-state-asked (buffer-local-value 'romacs-mail-search--state preview)))))))))
      (dolist (answer (nreverse held)) (apply receive answer)))
    (set-buffer (window-buffer))
    (should (romacs-mail-e2e--wait #'romacs-mail-search-field-tests--settled-p))
    (should (equal (list 50 "*" nil) (list (length (romacs-list-shown-rows)) (romacs-mail-search-field-tests--field) (romacs-mail-search-filtered-p))))))

(defun romacs-mail-search-field-tests--kept-p (rows)
  "Whether the daemon keeps ROWS rows of searches, once it did what it was told.
It keeps those of a preview for a moment: only a number that stays is its last."
  (let ((times 0))
    (romacs-mail-e2e--wait
     (lambda ()
       (or (= times 5)
           (progn (setq times (if (equal rows (caar (romacs-mail-identity-tests--rows "select count(*) from search_results"))) (1+ times) 0))
                  nil)))
     3)))

;; Red when the rows of a preview given up, taken, or answered too late, or of a
;; list that is closed, stay in the index until the daemon ends.
(ert-deftest romacs-mail-search-field-leaves-no-rows-behind ()
  (romacs-mail-search-field-tests--with 60
    (romacs-mail-search-field-tests--list "lamps")
    (let ((list (current-buffer)))
      (should (romacs-mail-search-field-tests--kept-p 54))
      ;; Given up as shown, before any answer, and with two asked before that.
      (dolist (keys '("/ 105 SPC or SPC 107 <f5> C-g" "/ 105 SPC or SPC 107 C-g" "s boats <f5> C-g" "s boats C-g" "E C-a C-k boats <f5> C-g"))
        (dotimes (_ 2) (romacs-mail-search-field-tests--same keys))
        (should (equal (list keys t) (list keys (romacs-mail-search-field-tests--kept-p 54)))))
      (romacs-mail-search-field-tests--same
       "s boats <f6> C-g"
       (lambda ()
         ;; One typed after the other, with no answer between.
         (cl-letf (((symbol-function 'sit-for) #'always))
           (dolist (more '("boats" "105" "lamps")) (delete-minibuffer-contents) (insert more) (run-hooks 'post-command-hook)))))
      (should (romacs-mail-search-field-tests--kept-p 54))
      ;; Taken: a filter, no filter, and a search for the same words.
      (dotimes (_ 2)
        (pcase-dolist (`(,keys . ,rows) '(("/ 105 SPC or SPC 107 <f5> RET" . 2) ("/ C-a C-k <f5> RET" . 54) ("/ 105 SPC or SPC 107 RET" . 2) ("s lamps <f5> RET" . 54) ("s lamps RET" . 54)))
          (romacs-mail-search-field-tests--type keys)
          (should (eq (window-buffer) list))
          (set-buffer list)
          (should (romacs-mail-e2e--wait #'romacs-mail-search-field-tests--settled-p))
          (should (equal (list keys t) (list keys (romacs-mail-search-field-tests--kept-p rows))))))
      ;; What it shows is still there to be read.
      (romacs-rows-changed romacs-mail-search--source)
      (should (= 54 (length (romacs-list-shown-rows))))
      (kill-buffer list)
      (should (romacs-mail-search-field-tests--kept-p 0)))))

;; Red when a filter finds other mail than what is both in the list and in it, as
;; when the daemon cuts one at an `or' that is not seen here: `*' then tags the rest.
(ert-deftest romacs-mail-search-field-a-filter-only-narrows ()
  (romacs-mail-search-field-tests--with 30
    (let* ((glued (cl-loop for key in '("from:" "to:" "-from:" "")
                           append (cl-loop for text in '("\"ann\"*or boats" "\"nobody\"*or lamps" "\"nobody\"or boats" "\"nobody\"-boats" "\"nobody\"\"ann\"or lamps" "ann* boats" "\"ann\" boats")
                                           collect (concat key text))))
           (sides `("from:(ann or bob)" "\"ann\\\"(bob\"" "boats" "105" "from:nobody or boats" "lamps OR boats" "not boats" "-tag:inbox" "\"boats 110\"" "\"lamps)\" or boats" "boats or" "or" "(boats" "lamps\for boats" "lamps\tor\tboats" ,@glued))
           (counts nil))
      (cl-flet ((ask (query)
                  (let ((cell (list query)))
                    (romacs-mail-request "count" (romacs-agent-rpc-object "query" query)
                                         (lambda (result err) (setcdr cell (if err 'refused (gethash "count" result)))))
                    cell)))
        (dolist (base sides)
          (dolist (filter sides)
            (push (cons (ask (romacs-mail-find-combine-query base filter)) (ask (format "(%s) and (%s)" base filter))) counts)))
        ;; None of these is both: out of its own brackets it would be beside the list,
        ;; whatever it opens after them.
        (dolist (base '("boats" "boats or lamps" "from:(ann or bob)"))
          (dolist (torn '("nobody)" "a)" "\"a)\")" ")" "from:nobody)"))
            (dolist (rest '("" " or (b" " or ((lamps" " or (((lamps" " or ((b) or (c" " or from:((ann" " ((\"(\" or lamps"))
              (push (cons (ask (romacs-mail-find-combine-query base (concat torn rest))) '(nil . refused)) counts))))
        (should (romacs-mail-e2e--wait (lambda () (not (cl-some (lambda (pair) (null (cdar pair))) counts)))))
        (should-not (cl-remove-if (lambda (pair) (equal (cdar pair) (cddr pair))) counts))
        ;; What is plain is said as it was typed.
        (should (equal (romacs-mail-find-combine-query "tag:inbox" "from:ann@example.org -tag:a/b bud* date:2w..")
                       "tag:inbox from:ann@example.org -tag:a/b bud* date:2w.."))))))

;;; Over every list

;; Red when a kind of list has no field, it says another search, or a row
;; command counts it.
(ert-deftest romacs-mail-search-field-is-over-every-list ()
  (romacs-mail-search-field-tests--with 60
    (cl-flet ((says (text)
                (should (equal (romacs-mail-search-field-tests--field) text))
                (should (= (window-start) (point-min)))
                (should (= (point) (romacs-list-rows--from)))
                (romacs-list-previous 1)
                (should (= (point) (romacs-list-rows--from)))
                (romacs-list-next 1)
                (should (eq 1 (count-lines (romacs-list-rows--from) (point))))
                (romacs-list-previous 1)))
      (says "*")
      (romacs-mail-search-field-tests--list "boats")
      (says "boats")
      ;; `s' is empty there, `E' has the words, and a filter says what it narrows.
      ;; No bracket is lit where one types: that would look selected.
      (let* ((typed nil) (look (lambda () (push (list (minibuffer-contents-no-properties) (eobp) show-paren-mode) typed))))
        (romacs-mail-search-field-tests--type "s <f6> C-g" look)
        (romacs-mail-search-field-tests--type "E <f6> C-g" look)
        (should (equal typed '(("boats" t nil) ("" t nil)))))
      (romacs-mail-search-field-tests--type "/ 100 <f5> RET")
      (should (romacs-mail-e2e--wait #'romacs-mail-search-field-tests--settled-p))
      (should (equal (romacs-mail-search-field-tests--field) "boats / 100"))
      (should (= 1 (length (romacs-list-shown-rows))))
      (romacs-mail-search-field-tests--type "/ C-a C-k <f5> RET")
      (should (romacs-mail-e2e--wait #'romacs-mail-search-field-tests--settled-p))
      (says "boats")
      (romacs-mail-search-field-tests--type "s lamps <f5> RET")
      (set-buffer (window-buffer))
      (should (romacs-mail-e2e--wait #'romacs-mail-search-field-tests--settled-p))
      (says "lamps"))))

;; Red when what is found takes the tab of the window as it shows and gives it back
;; as it goes, or a list that was taken keeps another's.
(ert-deftest romacs-mail-search-field-typing-keeps-the-tab ()
  (romacs-mail-search-field-tests--with 60
    (let* ((list (current-buffer)) (tabs nil)
           (tab (lambda ()
                  (with-current-buffer (window-buffer (minibuffer-selected-window))
                    (push (list (eq (current-buffer) list) (or romacs-pane-header-tab-buffer (current-buffer))) tabs)))))
      (dolist (keys '("s <f6> boats <f5> <f6> C-g" "/ <f6> boats <f5> <f6> C-g"))
        (setq tabs nil)
        (romacs-mail-search-field-tests--same keys tab tab)
        (should (equal (list keys tabs) `(,keys ((nil ,list) (t ,list))))))
      (romacs-mail-search-field-tests--type "s boats <f5> RET")
      (should-not (eq (window-buffer) list))
      (should-not (buffer-local-value 'romacs-pane-header-tab-buffer (window-buffer))))))

(defun romacs-mail-search-field-tests--accented (beg end)
  "What is drawn in the accent from BEG to END, without blanks."
  (cl-loop for at from beg below end
           when (memq 'romacs-ui-accent (flatten-tree (get-char-property at 'face))) concat (string-trim (char-to-string (char-after at)))))

;; Red when a query is in one colour, or loses its colours as it is taken: what is a
;; key and what a word is then not seen, here `or' in quotes.
(ert-deftest romacs-mail-search-field-tells-keys-from-words ()
  (romacs-mail-search-field-tests--with 60
    (cl-letf (((symbol-function 'romacs-page-field-columns) (lambda () 160)) ((symbol-function 'romacs-list-columns) (lambda (_) 200)))
      (let* ((typed nil) (mark (string-trim (romacs-ui-field-mark)))
             (look (lambda () (setq typed (romacs-mail-search-field-tests--accented (point-min) (point-max))))))
        (pcase-dolist (`(,keys . ,accented)
                       '(("s FROM:nobody SPC or SPC boats SPC -subject:\"x SPC or\" <f5> <f6> RET" . "FROM:or-subject:")
                         ("/ id:100 SPC or SPC boats <f5> <f6> RET" . "FROM:or-subject:/id:or")))
          (romacs-mail-search-field-tests--type keys look)
          (set-buffer (window-buffer))
          (should (romacs-mail-e2e--wait #'romacs-mail-search-field-tests--settled-p))
          (should (equal (list keys typed) (list keys (concat mark accented))))
          (should (equal (romacs-mail-search-field-tests--accented (point-min) (romacs-list-rows--from)) typed)))))))

(defun romacs-mail-search-field-tests--noted (keys)
  "Type KEYS and return what is at the right of what is typed at their <f6>,
nothing having been searched for that."
  (let ((searched nil) (noted nil) (request (symbol-function 'romacs-agent-rpc-request)))
    (cl-letf (((symbol-function 'romacs-agent-rpc-request)
               (lambda (conn method &rest more)
                 (when (equal method "search") (setq searched t))
                 (apply request conn method more))))
      (romacs-mail-search-field-tests--type
       keys (lambda ()
              (romacs-ui-field-draw-note)
              (setq noted (and romacs-ui-field--note (overlay-get romacs-ui-field--note 'after-string))))))
    (should-not searched)
    (and noted (cadr (split-string (substring-no-properties noted) "· ")))))

;; Red when how many there are goes on RET, is asked for by itself, or is not
;; there as `E' or `/' opens on what is not changed.
(ert-deftest romacs-mail-search-field-says-how-many-there-are ()
  (romacs-mail-search-field-tests--with 60
    (cl-letf (((symbol-function 'romacs-page-field-columns) (lambda () 60))) ; A batch frame has 16.
      (romacs-mail-search--fit)
      (cl-flet ((says (count query)
                  (set-buffer (window-buffer))
                  (should (romacs-mail-e2e--wait #'romacs-mail-search-field-tests--settled-p))
                  (should (equal (list count query) (list (romacs-mail-search-field-tests--field t) (romacs-mail-search-field-tests--field))))))
        (says "60 threads" "*")
        (should (equal (romacs-mail-search-field-tests--noted "E <f6> C-g") "60 threads"))
        (should (equal (romacs-mail-search-field-tests--noted "/ <f6> C-g") "60 threads"))
        (should-not (romacs-mail-search-field-tests--noted "s <f6> C-g"))
        (romacs-mail-search-field-tests--type "s boats <f5> RET")
        (says "6 threads" "boats")
        (romacs-mail-search-field-tests--type "/ 100 <f5> RET")
        (says "1 thread" "boats / 100")
        (should (equal (romacs-mail-search-field-tests--noted "/ <f6> C-g") "1 thread"))
        ;; Its number alone where the rest has no room.
        (cl-letf (((symbol-function 'romacs-page-field-columns) (lambda () (+ (string-width (romacs-ui-field-mark)) (length "boats / 100") 5))))
          (romacs-mail-search--fit)
          (says "1" "boats / 100"))))))

;; Red when all that may be typed is said and the count is cut for it.
(ert-deftest romacs-mail-search-field-hint-makes-room-for-the-count ()
  (romacs-mail-search-field-tests--with 60
    (pcase-dolist (`(,room . ,said) '((40 . "filter by words, from:ann") (30 . "filter by words") (20 . "filter by words")))
      (let ((hint nil))
        (cl-letf (((symbol-function 'romacs-ui-field-room) (lambda () room)))
          (romacs-mail-search-field-tests--type
           "/ <f6> C-g"
           (lambda () (setq hint (mapconcat (lambda (overlay) (or (overlay-get overlay 'after-string) "")) romacs-ui-field--overlays "")))))
        (should (equal (cons room said) (cons room (substring-no-properties hint))))))))

;; Red when that is copied as one starts to type: a mail that comes then is under
;; it and not counted.
(ert-deftest romacs-mail-search-field-says-how-many-there-are-now ()
  (romacs-mail-search-field-tests--with 30
    (cl-letf (((symbol-function 'romacs-page-field-columns) (lambda () 60)))
      (let ((list (current-buffer)) (count 30))
        (pcase-dolist (`(,keys . ,over) '(("E <f6> C-g" . field) ("/ <f6> C-g" . field) ("E <f6> C-g" . prompt) ("/ <f6> C-g" . prompt)))
          (cl-letf (((symbol-function 'romacs-ui-field--room-p) (lambda (_) (eq over 'field))))
            (romacs-mail-search-field-tests--type
             keys
             (lambda ()
               (cl-flet ((says ()
                           (let ((note (if (eq over 'field) (and romacs-ui-field--note (overlay-get romacs-ui-field--note 'after-string))
                                         (overlay-get romacs-mail-find--status 'before-string))))
                             (and note (string-match "[0-9]+ threads" note) (substring-no-properties (match-string 0 note))))))
                 (should (equal (list keys over (says)) (list keys over (format "%d threads" count))))
                 (cl-incf count)
                 (let ((id (number-to-string (+ 100 count)))) (index (list (list id (concat "m" id) "Lamps")) count))
                 (should (romacs-mail-e2e--wait
                          (lambda () (with-current-buffer list (and (romacs-mail-search-field-tests--settled-p) (eql count (romacs-mail-search-state-total romacs-mail-search--state)))))))
                 (should (equal (list keys over (says)) (list keys over (format "%d threads" count))))))))
          (should-not romacs-mail-search--follower))))))

;; Red when what is typed in a window too short for the field and two suggestions
;; is in the field all the same, with those over the next window.
(ert-deftest romacs-mail-search-field-is-not-typed-in-where-no-suggestion-fits-under-it ()
  (romacs-mail-search-field-tests--with 60
    (let ((list (current-buffer)) (fits (symbol-function 'romacs-ui-field--room-p)))
      (pcase-dolist (`(,height . ,over) '((81 . prompt) (137 . prompt) (160 . field)))
        (dolist (keys '("s <f6> C-g" "s boats <f5> <f6> C-g" "E <f6> C-g" "/ boats <f5> <f6> C-g"))
          (let ((typed nil))
            ;; As in a frame, whose cells are not a pixel large.
            (cl-letf (((symbol-function 'romacs-ui-field--room-p)
                       (lambda (window)
                         (cl-letf (((symbol-function 'display-graphic-p) #'always)
                                   ((symbol-function 'window-default-line-height) (lambda (&rest _) 25))
                                   ((symbol-function 'window-body-height) (lambda (&rest _) height)))
                           (funcall fits window)))))
              (romacs-mail-search-field-tests--same
               keys (lambda ()
                      (let ((window (minibuffer-selected-window)))
                        (with-current-buffer (window-buffer window)
                          (setq typed (if (romacs-ui-field-typed-p window) 'field 'prompt)))))))
            (should (equal (list height keys over) (list height keys typed)))
            (should (eq (window-buffer) list))))))))

(ert-deftest romacs-mail-search-field-filter-hints-fit ()
  (with-temp-buffer
    (romacs-mail-search-mode)
    (let ((commands (cons 'romacs-mail-search-clear-filter romacs-mail-search--header-hints)))
      (dotimes (room 20)
        (let ((hints (romacs-mail-view-hints commands room t)))
          (should (<= (string-width hints) room))
          (should (equal hints (cond ((>= room 14) "L clear filter")
                                     ((>= room 6) "? keys")
                                     (t "")))))))))

;; Red when the header repeats what the field over the rows says, or nothing
;; says it once that is scrolled off.
(ert-deftest romacs-mail-search-field-out-of-sight-is-said-above ()
  (romacs-mail-search-field-tests--with 60
    (romacs-mail-search-filter "lamps")
    (should (romacs-mail-e2e--wait #'romacs-mail-search-field-tests--settled-p))
    (goto-char (romacs-list-rows--from))
    (set-window-start nil (point-min))
    (should-not (string-search "lamps" (romacs-mail-search--header-line)))
    (romacs-mail-search-field-tests--scroll-to 0)
    ;; Of what this narrows only where the buffer's name, which has it, is whole
    ;; before that.  `l' looks like a 1.
    (pcase-dolist (`(,width . ,before) '((160 . "") (80 . "\\*")))
      (cl-letf (((symbol-function 'window-body-width) (lambda (&rest _) width)))
        (should (string-match-p (format "\\` *[^ *[:alnum:]]? %s ?/ lamps · L clear filter .*/ filter" before)
                                (substring-no-properties (romacs-mail-search--header-line))))))
    ;; Point on the first row brings nothing back by itself.
    (let ((start (window-start)))
      (run-hooks 'post-command-hook)
      (should (= (window-start) start)))))

;; Red when a list comes back on another row, or its field over rows that had
;; scrolled it off.
(ert-deftest romacs-mail-search-field-comes-back-as-it-was-scrolled ()
  (romacs-mail-search-field-tests--with 60
    (dolist (row '(nil 0 12))
      (if row (romacs-mail-search-field-tests--scroll-to row)
        (goto-char (romacs-list-rows--from))
        (set-window-start nil (point-min))
        (romacs-mail-point-seen))
      (let* ((before (romacs-mail-search-field-tests--view)) (buffer (romacs-mail-desktop-tests--restart (current-buffer))))
        (romacs-mail-desktop-tests--show buffer)
        (should (romacs-mail-e2e--wait (lambda () (not (romacs-desktop-view-recipe)))))
        (should (romacs-mail-e2e--wait #'romacs-mail-search-field-tests--settled-p))
        (should (equal (romacs-mail-search-field-tests--field) "*"))
        (should (equal (cdr (romacs-mail-search-field-tests--view)) (cdr before)))))))

;; Red when rows stay cut for a narrower window that shows the list no more, whose
;; leaving changes no size, or, zoomed, are where the smaller text had them: a
;; page's columns are then as many.
(ert-deftest romacs-mail-search-field-rows-are-cut-to-what-shows-them ()
  (romacs-mail-identity-tests--with (list (list "100" "m100" (make-string 200 ?x)))
    (romacs-mail-search-field-tests--list "*")
    (let ((list (current-buffer)))
      (cl-flet ((subject () (romacs--run-window-change-functions)
                         (with-current-buffer list (aref (plist-get (car (romacs-list-shown-rows)) :cells) 4))))
        (split-window-right 30)
        (let ((both (cl-count ?x (subject))))
          (switch-to-buffer (get-buffer-create "*scratch*"))
          (should (< both (cl-count ?x (subject)))))
        (switch-to-buffer list)
        (delete-other-windows)
        (let* ((before (subject)) (at (text-property-not-all 0 (length before) 'display nil before))
               (columns (car (romacs-mail-find-buffer-metrics list))))
          (cl-letf (((symbol-function 'romacs-mail-find-buffer-metrics) (lambda (_) (cons columns 2))))
            (run-hooks 'text-scale-mode-hook)
            (should-not (equal (get-text-property at 'display before) (get-text-property at 'display (subject))))))))))

;; Defect: the field, asked for after a jump to the end, is over threads from the
;; middle, and goes out of sight as those before them come.
(ert-deftest romacs-mail-search-field-after-a-jump-is-over-the-first-threads ()
  (romacs-mail-search-field-tests--with 260
    (let ((romacs-list-rows--walk 50) (romacs-list-rows-ahead 60) (seen nil) (first (progn (goto-char (romacs-list-rows--from)) (romacs-mail-point-name))))
      (romacs-list-rows-redraw t)
      (romacs-mail-search-field-tests--type "M->")
      (should (plist-get romacs-list-rows--ends :less))
      (romacs-mail-search-field-tests--type
       "E <f6> C-g"
       (lambda ()
         (with-current-buffer (window-buffer (minibuffer-selected-window))
           (cl-loop repeat 50 while (romacs-list-rows--growable-p) do (romacs-list-rows--turn (current-buffer)))
           (let ((window (minibuffer-selected-window)))
             (setq seen (list (romacs-list-rows-headed-p window) (plist-get romacs-list-rows--ends :less)
                              (save-excursion (goto-char (romacs-list-rows--from)) (car (funcall romacs-mail-point-function)))))))))
      (should (equal seen (list t nil first))))))

(provide 'romacs-mail-search-field-tests)
;;; romacs-mail-search-field-tests.el ends here
