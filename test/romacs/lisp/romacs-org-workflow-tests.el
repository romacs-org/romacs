;;; romacs-org-workflow-tests.el --- Org editing and agenda workflows -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'ert-x)
(require 'org-capture)
(require 'org-agenda)
(require 'org-table)
(require 'org-src)
(defvar date)

(defun romacs-org-test--capture (original type prepend lines typed actions)
  (let* ((file (make-temp-file "captures" nil ".org" original))
         (base (find-file-noselect file))
         (prefix (pcase type ('entry "* ") ('item "- ") (_ "")))
         (org-capture-templates
          (mapcar (lambda (key)
                    (append (list key key type (list 'file file)
                                  (concat prefix (if (equal key "a") "%?" "B%?"))
                                  :prepend prepend)
                            (if (listp lines) lines (list :empty-lines lines))))
                  '("a" "b")))
         a b)
    (unwind-protect
        (progn
          (dolist (action actions)
            (pcase action
              ('a (switch-to-buffer base) (org-capture nil "a")
                  (setq a (current-buffer))
                  (when typed
                    (goto-char (point-min))
                    (insert prefix "A\n")))
              ('b (switch-to-buffer base) (org-capture nil "b")
                  (setq b (current-buffer)))
              ('type-end (goto-char (point-max)) (insert "abody"))
              ('abort-a (switch-to-buffer a) (org-capture-kill))
              ('abort-b (switch-to-buffer b) (org-capture-kill))
              ('save-a (switch-to-buffer a) (org-capture-finalize))
              ('save-b (switch-to-buffer b) (org-capture-finalize))))
          (with-temp-buffer (insert-file-contents file) (buffer-string)))
      (kill-buffer base)
      (delete-file file))))

(ert-deftest romacs-org-abort-adjacent-capture ()
  (save-window-excursion
    (should (equal "* Original\n* B\n"
                   (romacs-org-test--capture "* Original\n" 'entry nil 0 t
                                             '(a b save-b abort-a))))
    (should (equal "Original\n\n\n- A\n- \n\n\n"
                   (romacs-org-test--capture "Original\n" 'item nil 2 t
                                             '(a b abort-b save-a))))
    (should (equal "\n* B\n\n* Original\n"
                   (romacs-org-test--capture "* Original\n" 'entry t 1 t
                                             '(a b abort-a save-b))))
    (should (equal "Original\n\n"
                   (romacs-org-test--capture "Original\n" 'plain nil 0 nil
                                             '(a b save-a abort-b))))))

(defun romacs-org-test--cancel (actions)
  "Cancel captures into a file of one heading, taking ACTIONS on the way.
Return the file's text, then its buffer's and whether that is modified if
the buffer is still open."
  (let* ((file (make-temp-file "cancel" nil ".org" "* Old\n"))
         (org-capture-templates
          `(("e" "" entry (file ,file) "* %?") ("h" "" entry (file+headline ,file "New") "* %?")
            ("c" "" entry (file ,file) "* %?" :clock-in t) ("k" "" entry (file ,file) "* %?" :kill-buffer t)))
         (org-capture-after-finalize-hook nil)
         a b)
    (cl-flet ((base () (find-buffer-visiting file))
              (capture (key) (org-capture nil key) (insert "draft") (current-buffer))
              (end (buffer how)
                (should (buffer-live-p buffer)) (switch-to-buffer buffer) (funcall how)
                (should-not (buffer-live-p buffer))))
      (unwind-protect
          (progn
            (dolist (action actions)
              (pcase action
                ('open (find-file-noselect file))
                ('type (with-current-buffer (base) (goto-char (point-min)) (insert "mine\n")))
                ('untype (with-current-buffer (base) (goto-char (point-min)) (delete-line)))
                ('theirs (write-region "* Theirs\n" nil file)
                         (set-file-times file (time-add nil 10)))
                ('a (setq a (capture "e")))
                ('clock (setq a (capture "c")))
                ('kill (setq a (capture "k")))
                ('headline (setq a (capture "h")))
                ('b (setq b (capture "e")))
                ('more (with-current-buffer a (insert " again")))
                ('save (with-current-buffer a (save-buffer)))
                ;; No to a save over a file that changed on disk.
                ('cancel (cl-letf (((symbol-function 'yes-or-no-p) #'ignore)) (end a #'org-capture-kill)))
                ('keep (end a #'org-capture-finalize))
                ('cancel-b (end b #'org-capture-kill))
                ('keep-b (end b #'org-capture-finalize))))
            (cons (with-temp-buffer (insert-file-contents file) (buffer-string))
                  (when (base)
                    (with-current-buffer (base)
                      (list (org-with-wide-buffer (buffer-substring-no-properties (point-min) (point-max)))
                            (and (buffer-modified-p) t))))))
        (while (base)
          (with-current-buffer (base) (set-buffer-modified-p nil) (kill-buffer)))
        (delete-file file)))))

(ert-deftest romacs-org-cancelled-capture-takes-only-its-own-text ()
  "A cancelled capture neither saves nor drops text that is not its own."
  (save-window-excursion
    (pcase-dolist
        (`(,actions . ,left)
         '(;; Nothing else changed: as it was, and closed if the capture opened it.
           ((open a cancel) "* Old\n" "* Old\n" nil)
           ((a cancel) "* Old\n")
           ;; Text the user has not saved, from before the capture or during it.
           ((open type a cancel) "* Old\n" "mine\n* Old\n" t)
           ((open a type cancel) "* Old\n" "mine\n* Old\n" t)
           ((a type cancel) "* Old\n" "mine\n* Old\n" t)
           ;; A save during the capture wrote its text: take that back,
           ((open a save cancel) "* Old\n" "* Old\n" nil)
           ((open type a save cancel) "mine\n* Old\n" "mine\n* Old\n" nil)
           ((open type clock save cancel) "mine\n* Old\n" "mine\n* Old\n" nil)
           ;; but not by saving what the user changed since.
           ((open a save type cancel) "* Old\n* draft\n" "mine\n* Old\n" t)
           ((open a save more cancel) "* Old\n* draft\n" "* Old\n" t)
           ((a type save untype cancel) "mine\n* Old\n* draft\n" "* Old\n" t)
           ;; The file changed on disk: nothing to save, or the save is refused.
           ((open a theirs cancel) "* Theirs\n" "* Old\n" nil)
           ((open a save theirs cancel) "* Theirs\n" "* Old\n" t)
           ;; Another capture in the file stays open and can end either way.
           ((a b cancel) "* Old\n" "* Old\n* draft\n" t)
           ((a b cancel keep-b) "* Old\n* draft\n" "* Old\n* draft\n" nil)
           ((a b cancel-b cancel) "* Old\n")
           ((a b cancel cancel-b) "* Old\n" "* Old\n" nil)
           ((kill b keep cancel-b) "* Old\n* draft\n" "* Old\n* draft\n" nil)
           ((a b save cancel cancel-b) "* Old\n" "* Old\n" nil)
           ;; The heading made for a capture stays, not saved.
           ((headline cancel) "* Old\n" "* Old\n* New\n" t)))
      (ert-info ((format "%S" actions))
        (should (equal (romacs-org-test--cancel actions) left))))))

(ert-deftest romacs-org-cancelled-capture-saves-no-file-that-has-its-text ()
  "A cancel makes no file, and asks for none where the target visits none."
  (let ((file (make-temp-name (expand-file-name "cancel" temporary-file-directory)))
        (org-capture-after-finalize-hook nil) (saves 0))
    (with-temp-buffer
      (org-mode)
      (set-buffer-modified-p nil)
      (let* ((target (current-buffer))
             (org-capture-templates `(("f" "" entry (file ,file) "* %?")
                                      ("b" "" entry (function (lambda () (set-buffer ,target))) "* %?"))))
        (cl-letf (((symbol-function 'save-buffer) (lambda (&rest _) (cl-incf saves))))
          (save-window-excursion
            (dolist (key '("f" "b"))
              (org-capture nil key) (insert "draft")
              (should (equal (ert-with-message-capture said (org-capture-kill) said) "Capture cancelled\n")))))
        (should (equal (list saves (buffer-string) (file-exists-p file) (find-buffer-visiting file)) '(0 "" nil nil)))))))

(ert-deftest romacs-org-read-only-tab-before-first-heading ()
  "TAB above the first heading of a read-only text goes to it."
  (cl-flet ((tab (text)
              (with-temp-buffer
                (org-mode)
                (insert text)
                (goto-char 2)
                (setq buffer-read-only t)
                (org-cycle)
                (point))))
    (should (= (tab "Intro\n* One\n") 7))
    (should (= (tab "Intro\n") 2))))

(ert-deftest romacs-org-capture-header-has-the-keys-bound-now ()
  "A key changed as the capture opens is the one its header names."
  (with-temp-buffer
    (org-mode)
    (let* ((map (define-keymap "C-c C-k" #'ignore "<f9>" #'org-capture-kill))
           (org-capture-mode-hook
            (list (lambda () (setq-local minor-mode-overriding-map-alist (list (cons 'org-capture-mode map)))))))
      (org-capture-mode 1)
      ;; The header, and the two shorter ones a narrower window shows.
      (let ((header header-line-format))
        (dotimes (_ 3)
          (should (string-search "<f9>" header))
          (should-not (string-search "C-c C-k" header))
          (setq header (get-text-property 0 'romacs-header-narrower header)))
        (should-not header))
      (org-capture-mode -1)
      (should-not (local-variable-p 'header-line-format)))))

(ert-deftest romacs-org-entry-capture-edit-at-end ()
  (save-window-excursion
    (let ((original "* H\n* T\n"))
      (pcase-dolist (`(,prepend ,spacing ,saved)
                     '((nil (:empty-lines 1) "* H\n* T\n\n* abody\n\n")
                       (nil (:empty-lines-after 1) "* H\n* T\n* abody\n\n")
                       (nil (:empty-lines 2) "* H\n* T\n\n\n* abody\n\n\n")
                       (t (:empty-lines-after 2) "* abody\n\n\n* H\n* T\n")))
        (cl-flet ((run (action)
                    (romacs-org-test--capture original 'entry prepend spacing nil
                                              (list 'a 'type-end action))))
          (should (equal original (run 'abort-a)))
          (should (equal saved (run 'save-a))))))))

(ert-deftest romacs-org-source-save-interrupted ()
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (insert "#+begin_src emacs-lisp\n(foo)\n#+end_src\n")
      (org-mode)
      (goto-char (point-min))
      (forward-line)
      (let ((source (current-buffer))
            (org-src-window-setup 'current-window))
        (org-edit-special)
        (unwind-protect
            (dolist (failure '(error quit))
              (insert ";; changed\n")
              (with-current-buffer source
                (setq-local write-contents-functions
                            (list (lambda () (signal failure (list "Stopped save"))))))
              (should (eq failure (condition-case err (org-edit-src-save)
                                    ((error quit) (car err)))))
              (should (eq source (overlay-buffer org-src--overlay)))
              (should (buffer-modified-p)))
          (org-edit-src-abort))))))

(ert-deftest romacs-org-formula-currency-is-data ()
  (with-temp-buffer
    (insert "| $9.50 |   |\n#+TBLFM: $2='(identity $1)\n")
    (org-mode)
    (goto-char (point-min))
    (org-table-recalculate 'all)
    (should (equal "$9.50" (string-trim (org-table-get-field 2))))))

(ert-deftest romacs-org-repeat-without-deadline ()
  (let* ((today (org-today))
         (date (calendar-gregorian-from-absolute (+ 2 today)))
         (org-agenda-show-future-repeats t)
         (org-agenda-skip-scheduled-repeats-after-deadline t)
         (org-prefix-format-compiled '(nil "")))
    (with-temp-buffer
      (setq buffer-file-name (expand-file-name "repeat.org" temporary-file-directory))
      (insert "* TODO Repeat\nSCHEDULED: <" (format-time-string "%Y-%m-%d") " +1d>\n")
      (org-mode)
      (should (= 1 (length (org-agenda-get-scheduled)))))))

(ert-deftest romacs-org-delete-first-fold-opener ()
  (dolist (opener '("* H" "#+begin_example"))
    (with-temp-buffer
      (insert opener "\nbody\n#+end_example\n")
      (org-mode)
      (goto-char (point-min))
      (org-cycle)
      (should (invisible-p (+ 2 (length opener))))
      (org-delete-char (length opener))
      (run-hooks 'post-command-hook)
      (should-not (invisible-p 2)))))

(ert-deftest romacs-org-cancel-agenda-capture ()
  (with-temp-buffer
    (insert (propertize "Tomorrow" 'day (1+ (org-today))))
    (goto-char (point-min))
    (org-agenda-mode)
    (let ((org-capture-use-agenda-date t)
          (org-overriding-default-time nil)
          (org-capture-entry "q"))
      (should-error (org-capture) :type 'user-error)
      (should-not org-overriding-default-time))))

(ert-deftest romacs-org-return-in-wrapped-angle-link ()
  (with-temp-buffer
    (insert "See <https://example.org/a/\nmiddle\n/end>\n")
    (org-mode)
    (goto-char (point-min))
    (search-forward "mid")
    (let* ((org-return-follows-link t)
           (opened nil)
           (org-open-at-point-functions (list (lambda () (setq opened t)))))
      (org-return)
      (should opened))))

(ert-deftest romacs-calendar-uppercase-afternoon ()
  (let ((timer (run-at-time "1:30PM" nil #'ignore)))
    (unwind-protect
        (should (equal "13:30" (format-time-string "%H:%M" (timer--time timer))))
      (cancel-timer timer))))

(require 'icalendar)
(require 'diary-lib)

(ert-deftest romacs-calendar-recurring-import ()
  (let ((file (make-temp-file "diary")))
    (unwind-protect
        (with-temp-buffer
          (insert "BEGIN:VCALENDAR\n")
          (dolist (rule '("WEEKLY;BYDAY=MO,WE" "MONTHLY;INTERVAL=2" "YEARLY;INTERVAL=2"))
            (insert "BEGIN:VEVENT\nDTSTART;VALUE=DATE:20270104\nRRULE:FREQ="
                    rule "\nSUMMARY:Meeting\nEND:VEVENT\n"))
          (insert "END:VCALENDAR\n")
          (icalendar-import-buffer file)
          (with-current-buffer (find-file-noselect file)
            (goto-char (point-min))
            (dolist (excluded '((12 30 2026) (2 4 2027) (1 4 2028)))
              (let ((sexp (buffer-substring (+ (point) 2) (line-end-position))))
                (should (diary-sexp-entry sexp "Meeting" '(1 4 2027)))
                (should-not (diary-sexp-entry sexp "Meeting" excluded)))
              (forward-line))))
      (when-let* ((buf (find-buffer-visiting file))) (kill-buffer buf))
      (delete-file file))))

(ert-deftest romacs-org-align-display-widths ()
  (with-temp-buffer
    (org-mode)
    (font-lock-set-defaults)
    (font-lock-add-keywords nil '(("A | \\(WIDE\\)" 1 '(face nil display "1234"))
                                  ("B | \\(WIDE\\)" 1 '(face nil display "12345678"))))
    (insert "| A | WIDE |\n| B | WIDE |\n")
    (goto-char (point-min))
    (org-table-align)
    (should (equal org-table-last-column-widths '(1 8)))))

(require 'org-table-display-render)

(ert-deftest romacs-org-table-literal-markup ()
  (let ((cell (romacs-org-table-format-cell "~find . -name '*foo*'~ -> =a -> b=")))
    (should (equal cell "find . -name '*foo*' → a -> b"))
    (should (eq (get-text-property 0 'face cell) 'org-code))
    (should (eq (get-text-property (1- (length cell)) 'face cell) 'org-verbatim))))

(ert-deftest romacs-org-refresh-diary-holidays ()
  (let* ((file (make-temp-file "holiday" nil ".org" "* Holidays\n%%(org-calendar-holiday)\n"))
         (org-agenda-files (list file))
         (org-agenda-start-on-weekday nil)
         (calendar-holidays nil))
    (unwind-protect
        (save-window-excursion
          (org-agenda-list nil "2027-12-25" 1)
          (should-not (string-search "New holiday" (buffer-string)))
          (setq calendar-holidays '((holiday-fixed 12 25 "New holiday")))
          (org-agenda-list nil "2027-12-25" 1)
          (should (string-search "New holiday" (buffer-string))))
      (when-let* ((buf (find-buffer-visiting file))) (kill-buffer buf))
      (when (get-buffer "*Org Agenda*") (kill-buffer "*Org Agenda*"))
      (delete-file file))))

(ert-deftest romacs-org-source-save-parent-edits ()
  (save-window-excursion
    (dolist (latex '(t nil))
      (let* ((file (make-temp-file "parent" nil ".org"
                                   (if latex "\\(x\\)" "#+begin_src emacs-lisp\n(foo)\n#+end_src\n")))
             (source (find-file-noselect file))
             (org-src-window-setup 'current-window))
        (unwind-protect
            (progn
              (switch-to-buffer source)
              (goto-char (point-min))
              (if latex (forward-char 2) (forward-line))
              (setq-local require-final-newline t)
              (add-hook 'before-save-hook #'delete-trailing-whitespace nil t)
              (org-edit-special)
              (unwind-protect
                  (progn
                    (if latex (insert "y") (progn (end-of-line) (insert "   ")))
                    (org-edit-src-save)
                    (should (eq source (overlay-buffer org-src--overlay)))
                    (with-temp-buffer
                      (insert-file-contents file)
                      (should (string-suffix-p "\n" (buffer-string)))
                      (should-not (string-search "   \n" (buffer-string)))))
                (org-edit-src-abort)))
          (kill-buffer source)
          (delete-file file))))))

(require 'org-datetree)

(ert-deftest romacs-org-datetree-sibling-order ()
  (dolist (odd '(nil t))
    (with-temp-buffer
      (org-mode)
      (let* ((org-odd-levels-only odd)
             (compare (org-datetree-comparefun-from-regex "\\([0-9]+\\)"))
             seen
             (record (lambda (a b) (push a seen) (funcall compare a b))))
        (insert "* outside\n")
        (let ((start (point)))
          (insert "* \n*\tTitle\n*\n*  2022\n*** 2024\n* 2026\n")
          (narrow-to-region start (point-max))
          (should (org-datetree-find-create-hierarchy (list (list "2022" record)) t))
          (should (equal (nreverse seen) '("" "2022" "2022")))
          (should (looking-at-p "\\*  2022$"))
          (dolist (year '("2020" "2024" "2028"))
            (should-not (org-datetree-find-create-hierarchy (list (list year compare)) t))
            (should (looking-at-p (concat "\\* " year "$")))
            (should (= (point-min) start)))
          (should (equal (buffer-string)
                         (concat "* \n*\tTitle\n*\n* 2020\n*  2022\n"
                                 "*** 2024\n* 2024\n* 2026\n* 2028\n"))))))))

(ert-deftest romacs-org-datetree-placement ()
  (dolist (odd '(nil t))
    (dolist (base '("DATE_TREE" "WEEK_TREE" subtree-at-point))
      (with-temp-buffer
        (org-mode)
        (let ((org-odd-levels-only odd)
              (org-datetree-add-timestamp 'inactive)
              (week (equal base "WEEK_TREE")))
          (insert "* Journal\n")
          (when (stringp base)
            (insert ":PROPERTIES:\n:" base ": t\n:END:\n"))
          (insert "* Next\n")
          (goto-char (point-min))
          (if week
              (org-datetree-find-iso-week-create '(1 1 2021))
            (org-datetree-find-date-create '(1 1 2021) (and (symbolp base) base)))
          (should-not (buffer-narrowed-p))
          (should (looking-at-p (concat (regexp-quote (make-string (if odd 9 4) ?*))
                                        " 2021-01-01 ")))
          (save-excursion
            (forward-line -2)
            (should (equal (org-current-level) (if odd 5 2)))
            (should (equal (org-get-heading) (if week "2020" "2021")))
            (forward-line)
            (should (string-prefix-p (if week "2020-W53" "2021-01") (org-get-heading))))
          (should (search-forward "[2021-01-01" nil t))
          (should (search-forward "* Next" nil t))
          (let ((text (buffer-string)))
            (goto-char (point-min))
            (if week
                (org-datetree-find-iso-week-create '(1 1 2021))
              (org-datetree-find-date-create '(1 1 2021) (and (symbolp base) base)))
            (should (equal text (buffer-string)))))))))

(ert-deftest romacs-org-datetree-skips-descendant-callbacks ()
  (with-temp-buffer
    (org-mode)
    (dotimes (year 4)
      (insert (format "* %d\n" (+ 2020 year)))
      (dotimes (month 3)
        (insert (format "** %d-%02d Month\n" (+ 2020 year) (1+ month)))
        (dotimes (day 10)
          (insert (format "*** %d-%02d-%02d Day\n**** Note\n"
                          (+ 2020 year) (1+ month) (1+ day))))))
    (let ((map-elements (symbol-function 'org-element-cache-map))
          (original (buffer-string)))
      (dotimes (_ 2)
        (let ((visits 0))
          (cl-letf (((symbol-function 'org-element-cache-map)
                     (lambda (fn &rest args)
                       (apply map-elements
                              (lambda (el) (cl-incf visits) (funcall fn el))
                              args))))
            (org-datetree-find-date-create '(3 10 2023)))
          (should (looking-at-p "\\*\\*\\* 2023-03-10 Day"))
          (should (equal original (buffer-string)))
          (should (= visits (+ 4 3 10))))))))

(ert-deftest romacs-org-agenda-capture-goto-date ()
  (romacs-org-test--agenda-date nil)
  (romacs-org-test--agenda-date '("Journal")))

(defun romacs-org-test--agenda-date (path)
  (let* ((file (make-temp-file "datetree" nil ".org" (if path "* Journal\n" "")))
         (org-capture-templates
          (list (list "d" "Day" 'entry (append (list 'file+olp+datetree file) path) "* Note")))
         (org-capture-use-agenda-date t)
         (org-overriding-default-time nil))
    (unwind-protect
        (save-window-excursion
          (with-temp-buffer
            (switch-to-buffer (current-buffer))
            (insert (propertize "Day" 'day (calendar-absolute-from-gregorian '(4 5 2037))))
            (goto-char (point-min))
            (org-agenda-mode)
            (org-capture '(4) "d")
            (should (string-search "2037-04-05" (buffer-string)))
            (when path (should (string-search "* Journal\n** 2037" (buffer-string))))
            (should-not org-overriding-default-time)))
      (when-let* ((buf (find-buffer-visiting file)))
        (with-current-buffer buf (set-buffer-modified-p nil))
        (kill-buffer buf))
      (delete-file file))))

(ert-deftest romacs-org-table-literal-in-markup ()
  (let ((text "i+=a, j+= b path/~/foo/~/bar"))
    (should (equal text (romacs-org-table-format-cell text))))
  (let ((cell (romacs-org-table-format-cell
               "[[file:foo.org][The ~foo~ function]] *use ~make~ now* *~make~* ￼ =中 -> 中=")))
    (should (equal cell "The foo function use make now make ￼ 中 -> 中"))
    (should (eq (get-text-property 0 'face cell) 'org-link))
    (should (eq (get-text-property 17 'face cell) 'bold))))

(ert-deftest romacs-org-bad-diary-entry-reported-once ()
  (let* ((file (make-temp-file "diary" nil ".org"
                               "* Diary\n%%(when (= (cadr date) 25) (error \"broken diary\"))\n"))
         (org-agenda-files (list file))
         (calendar-debug-sexp nil)
         (warnings 0))
    (unwind-protect
        (save-window-excursion
          (cl-letf (((symbol-function 'beep) (lambda () (cl-incf warnings)))
                    ((symbol-function 'sleep-for) #'ignore))
            (dotimes (_ 2) (org-agenda-list nil "2027-12-25" 2))
            (should (= warnings 1))
            (with-current-buffer (find-file-noselect file)
              (goto-char (point-min))
              (search-forward "broken diary")
              (replace-match "edited diary")
              (save-buffer))
            (org-agenda-list nil "2027-12-25" 2)
            (should (= warnings 2))))
      (when-let* ((buf (find-buffer-visiting file))) (kill-buffer buf))
      (when (get-buffer "*Org Agenda*") (kill-buffer "*Org Agenda*"))
      (delete-file file))))

(ert-deftest romacs-org-quoted-plain-link ()
  (with-temp-buffer
    (insert "{'url': 'https://x.org/a'}\n'https://x.org/O'Brien'.\n'https://x.org/b'}next\n"
            "https://fr.wikipedia.org/wiki/L'%C3%89tranger\nhttps://x.org/getbytitle('Docs')/items\n"
            "(https://x.org/a')\nhttps://x.org/O'Brien';")
    (org-mode)
    (goto-char (point-min))
    (dolist (url '("https://x.org/a" "https://x.org/O'Brien" "https://x.org/b"
                   "https://fr.wikipedia.org/wiki/L'%C3%89tranger"
                   "https://x.org/getbytitle('Docs')/items"
                   "https://x.org/a" "https://x.org/O'Brien"))
      (search-forward "https:")
      (should (equal (org-element-property :raw-link (org-element-context)) url)))))

(ert-deftest romacs-org-formula-currency-in-range ()
  (with-temp-buffer
    (insert "| $9.50 | USD |   |\n#+TBLFM: $3='(concat $1..$2)\n")
    (org-mode)
    (goto-char (point-min))
    (org-table-recalculate 'all)
    (should (equal "$9.50USD" (string-trim (org-table-get-field 3))))))

(ert-deftest romacs-org-refile-outline-paths ()
  "Keep empty ancestors and duplicate markers without reparsing every heading."
  (with-temp-buffer
    (insert "* COMMENT [[id:x][Α/Β]] [1/2] :ARCHIVE:\n** \n*** Pick\n*** Pick\n** Last\n")
    (org-mode)
    (goto-char (point-min))
    (forward-line 2)
    (narrow-to-region (point) (point-max))
    (let ((org-refile-targets '((nil . (:maxlevel . 3))))
          (org-refile-use-outline-path t)
          (org-refile-use-cache t)
          (org-refile-target-verify-function nil)
          (org-refile-cache nil) (org-refile-markers nil)
          (parse (symbol-function 'org-element-at-point))
          (calls 0) rows)
      (cl-letf (((symbol-function 'org-element-at-point)
                 (lambda (&rest args) (cl-incf calls) (apply parse args))))
        (setq rows (org-refile-get-targets)))
      (should (equal (mapcar #'car rows)
                     '("Α\\/Β" "Α\\/Β//Pick" "Α\\/Β//Pick" "Α\\/Β/Last")))
      (should (equal (mapcar (lambda (r) (marker-position (nth 3 r))) rows)
                     (list 1 (point-min) (line-beginning-position 2) (line-beginning-position 3))))
      (should (zerop calls)))))
