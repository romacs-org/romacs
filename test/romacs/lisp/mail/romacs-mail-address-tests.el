;;; romacs-mail-address-tests.el --- Recipient completion -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'romacs-mail-address)
(require 'romacs-complete)
(require 'romacs-fzf)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-mail-buffer-test-support))

(ert-deftest romacs-mail-address-one-daemon-failure ()
  (romacs-mail-test-buffers--excursion
    (dolist (failure '(disconnect upgrade outdated offline))
      (with-temp-buffer
        (let ((romacs-mail--conn (romacs-mail--conn-make)) (noninteractive nil)
              (romacs-mail--was-connected nil) notices)
          (cl-letf (((symbol-function 'romacs-mail-connect) (lambda () romacs-mail--conn))
                    ((symbol-function 'romacs-mail--notify) (lambda (why &rest _) (push why notices))))
            (dolist (prefix '("" "a" "an" "ann")) (romacs-mail-find--people "from" prefix))
            (pcase failure
              ('disconnect (romacs-mail--teardown romacs-mail--conn nil))
              ('upgrade (romacs-mail--handle-early romacs-mail--conn "upgrading" nil))
              ('outdated (romacs-mail--refuse romacs-mail--conn "outdated" "Restart"))
              ('offline (romacs-mail--give-up romacs-mail--conn "Offline")))
            (should (= (length notices) 1))
            (when (memq failure '(upgrade outdated))
              (romacs-mail-find-forget-people)
              (romacs-mail-find--people nil "ann")
              (should (= (length notices) 2)))))))))

(ert-deftest romacs-mail-address-failure-after-recovery ()
  (romacs-mail-test-buffers--excursion
    (with-temp-buffer
      (let ((noninteractive nil) notices reply)
        (cl-letf (((symbol-function 'romacs-mail-request) (lambda (_ _ cb) (setq reply cb)))
                  ((symbol-function 'romacs-mail--notify) (lambda (why &rest _) (push why notices))))
          (dolist (query '("a" "an" "ann"))
            (romacs-mail-find--people "from" query)
            (if (equal query "an")
                (funcall reply (romacs-agent-rpc-object "addresses" []) nil)
              (funcall reply nil (romacs-mail--error "unavailable" "Offline"))))
          (should (equal notices '("Offline" "Offline"))))))))

(ert-deftest romacs-mail-address-immediate-connection-failure ()
  (romacs-mail-test-buffers--excursion
    (with-temp-buffer
      (let ((romacs-mail--conn nil) (noninteractive nil) notices)
        (cl-letf (((symbol-function 'romacs-mail-ensure-runtime-dirs) (lambda () (error "Not private")))
                  ((symbol-function 'romacs-mail--notify) (lambda (why &rest _) (push why notices))))
          (dolist (prefix '("" "a" "an" "ann")) (romacs-mail-find--people "from" prefix))
          (should (equal notices '("Not private"))))))))

(ert-deftest romacs-mail-address-failed-handover ()
  "Both queued lookups hear the refusal, wherever the daemon retired."
  (romacs-mail-test-buffers--excursion
    (dolist (current '(t nil))
      (with-temp-buffer
        (let* ((messages-buffer-name (buffer-name)) (message-log-max t)
               (old (romacs-mail--conn-make :connecting t))
               (romacs-mail--conn old) (romacs-mail--was-connected nil))
          (with-temp-buffer
            (cl-letf (((symbol-function 'romacs-mail-ensure-runtime-dirs) (lambda () (error "Not private"))))
              (dolist (prefix '("a" "an")) (romacs-mail-find--people "from" prefix))
              (should (= (length (romacs-mail--conn-queued old)) 2))
              (setf (romacs-mail--conn-connecting old) nil (romacs-mail--conn-retiring old) t)
              (if current (romacs-mail--drop old) (with-temp-buffer (romacs-mail--drop old))))
            (should (equal (mapcar #'cdr romacs-mail-reader-errors) '("Not private")))
            (dolist (prefix '("a" "an"))
              (should (integerp (gethash (cons "from" prefix) romacs-mail-find--people)))))
          (should (equal (buffer-string) "Not private\n")))))))

(ert-deftest romacs-mail-address-never-filters-the-empty-query ()
  (romacs-mail-test-buffers--excursion
    (save-window-excursion
      (with-temp-buffer
        (switch-to-buffer (current-buffer))
        (insert "To: a\n\n")
        (backward-char 2)
        (let ((completion-at-point-functions '(romacs-mail-address-at-point))
              (completion-in-region-function #'romacs-complete-at-point)
              (completion-styles '(fzf basic)) (noninteractive nil) replies)
          (cl-labels ((person (name)
                        (romacs-agent-rpc-object "name" name "address" (concat name "@example.org")))
                      (answer (query &rest names)
                        (when-let* ((reply (cdr (assoc query replies))))
                          (funcall reply (romacs-agent-rpc-object "addresses" (vconcat (mapcar #'person names))) nil)))
                      (wake () (when completion-region--timer (timer-event-handler completion-region--timer))))
            (cl-letf (((symbol-function 'display-graphic-p) #'always)
                      ((symbol-function 'romacs-mail-request)
                       (lambda (_ args cb &rest _) (push (cons (gethash "text" args) cb) replies)))
                      ((symbol-function 'romacs-capf--room) (lambda () '(0 0 52 4 1 0)))
                      ((symbol-function 'romacs-popup-show) #'always)
                      ((symbol-function 'romacs-popup-hide) #'ignore))
              (unwind-protect
                  (progn
                    (execute-kbd-macro (kbd "C-M-i"))
                    (answer "a" "Ann")
                    (answer "" "Dan" "Joanna")
                    (wake)
                    (should-not (eq (key-binding (kbd "RET")) #'romacs-capf-accept))
                    (with-current-buffer romacs-capf--card
                      (should-not (text-property-not-all 1 (point-max) 'romacs-block nil)))
                    (execute-kbd-macro (kbd "C-n"))
                    (should (eq (key-binding (kbd "RET")) #'romacs-capf-accept))
                    (with-current-buffer romacs-capf--card
                      (should (text-property-any 1 (point-max) 'face 'romacs-complete-current)))
                    (execute-kbd-macro (kbd "n <down> RET"))
                    (should (equal (buffer-string) "To: an\n\n"))
                    (answer "an" "Ann")
                    (wake)
                    (execute-kbd-macro (kbd "TAB"))
                    (should (equal (buffer-string) "To: Ann <Ann@example.org>\n\n")))
                (romacs-capf-cancel)))))))))

(ert-deftest romacs-mail-address-offers-only-the-current-entry ()
  (romacs-mail-test-buffers--excursion
    (save-window-excursion
      (with-temp-buffer
        (switch-to-buffer (current-buffer))
        (insert "To: \"Doe, Jo\" <jo@example.org>, A, bob@example.org\n\n")
        (search-backward "A,")
        (forward-char)
        (let ((completion-at-point-functions '(romacs-mail-address-at-point))
              (completion-in-region-function #'romacs-complete-at-point)
              (noninteractive nil) replies shown
              (result (romacs-agent-rpc-object
                       "addresses" (vector (romacs-agent-rpc-object "name" "Αννα, Β" "address" "a@example.org")))))
          (cl-letf (((symbol-function 'display-graphic-p) #'always)
                    ((symbol-function 'completing-read) (lambda (&rest _) (ert-fail "Opened a second reader")))
                    ((symbol-function 'romacs-mail-request)
                     (lambda (_ args cb &rest _) (push (cons (gethash "text" args) cb) replies)))
                    ((symbol-function 'romacs-capf--room) (lambda () '(0 0 52 4 1 0)))
                    ((symbol-function 'romacs-popup-show) (lambda (_ buf &rest _) (setq shown buf)))
                    ((symbol-function 'romacs-popup-hide) (lambda (_) (setq shown nil))))
            (unwind-protect
                (progn
                  (execute-kbd-macro (kbd "C-M-i"))
                  (should completion-in-region-mode)
                  (funcall (cdr (assoc "A" replies)) result nil)
                  (timer-event-handler completion-region--timer)
                  (should shown)
                  (dotimes (_ 2)
                    (execute-kbd-macro "n")
                    (when completion-region--timer (timer-event-handler completion-region--timer)))
                  (funcall (cdr (assoc "An" replies)) result nil)
                  (should shown)
                  (execute-kbd-macro (kbd "TAB"))
                  (should (looking-at ", bob"))
                  (funcall (cdr (assoc "Ann" replies)) result nil)
                  (should completion-region--timer)
                  (timer-event-handler completion-region--timer)
                  (should shown)
                  (should (string-match-p "Αννα, Β" (with-current-buffer shown (buffer-string))))
                  (execute-kbd-macro (kbd "TAB"))
                  (should-not completion-in-region-mode)
                  (should-not romacs-mail-find--people)
                  (should (equal (buffer-string)
                                 "To: \"Doe, Jo\" <jo@example.org>, \"Αννα, Β\" <a@example.org>, bob@example.org\n\n")))
              (romacs-capf-cancel))))))))

(ert-deftest romacs-mail-address-waits-for-the-current-query ()
  "An older answer must not turn a pending lookup into a miss."
  (romacs-mail-test-buffers--excursion
    (let ((on romacs-complete-mode) (romacs-complete-map (copy-keymap romacs-complete-map))
          (executing-kbd-macro t) (unread-command-events (list 'f7 ?n 'f7 'f7 ?n 'f7 ?\r))
          (ann (romacs-agent-rpc-object "name" "Ann" "address" "ann@example.org"))
          replies seen)
      (define-key romacs-complete-map [f7]
        (lambda () (interactive)
          (romacs-complete--update)
          (pcase (length seen)
            (1 (funcall (cdr (assoc "a" replies)) nil nil))
            (2 (funcall (cdr (assoc "an" replies)) nil nil))
            (3 (funcall (cdr (assoc "ann" replies)) (romacs-agent-rpc-object "addresses" (vector ann)) nil)))
          (romacs-complete--update)
          (romacs-complete--lay-out)
          (push (length romacs-complete--lines) seen)))
      (unwind-protect
          (cl-letf (((symbol-function 'frame-creation-function) #'romacs--create-frame)
                    ((symbol-function 'romacs-mail-request)
                     (lambda (_ args cb &rest _) (push (cons (gethash "text" args) cb) replies))))
            (romacs-complete-mode 1)
            (should (equal (romacs-mail-address-read "Recipient: " "a") "Ann <ann@example.org>"))
            (should (equal (nreverse seen) '(0 0 1 1))))
        (unless on (romacs-complete-mode -1))))))

(ert-deftest romacs-mail-address-completes-a-person-as-one-entry ()
  "Offer the address unchanged for a name or exact match, even with query punctuation."
  (romacs-mail-test-buffers--excursion
    (with-temp-buffer
      (insert "To: \"Doe, Ann\" <a@example.org>, (HQ), b@example.org\n\n")
      (search-backward "(HQ)")
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_ table _pred _match initial &rest _)
                   (should (equal initial "(HQ)"))
                   (with-temp-buffer
                     (let* ((completion-styles nil)
                            (address "jk@example.org")
                            (person (romacs-agent-rpc-object "name" "Jan \"Jo\" (HQ)" "address" address))
                            (inputs (list "\"Jo" address initial)))
                       (setq romacs-mail-find--people (make-hash-table :test #'equal))
                       (dolist (typed inputs)
                         (puthash (cons nil typed) (vector person) romacs-mail-find--people))
                       (let ((found (mapcar (lambda (typed)
                                              (car (completion-all-completions typed table nil (length typed))))
                                            inputs)))
                         (should (equal found (list address address address)))
                         (car (last found))))))))
        (funcall (romacs-mail-address-at-point)))
      (should (equal (buffer-string)
                     "To: \"Doe, Ann\" <a@example.org>, \"Jan \\\"Jo\\\" (HQ)\" <jk@example.org>, b@example.org\n\n")))))

(ert-deftest romacs-mail-address-refuses-a-changed-recipient ()
  "An edit during the prompt must survive, even when point stays on Ann."
  (romacs-mail-test-buffers--excursion
    (dolist (change '(append replace move))
      (with-temp-buffer
        (insert "To: Ann\n\n")
        (goto-char (point-min))
        (end-of-line)
        (let (edited)
          (cl-letf (((symbol-function 'completing-read)
                     (lambda (_ _table _pred _match initial &rest _)
                       (should (equal initial "Ann"))
                       (pcase change
                         ('append (save-excursion (insert ", bob@example.org")))
                         ('replace (delete-char -3) (insert "Eve"))
                         ('move (goto-char (point-min))))
                       (setq edited (buffer-string))
                       "ann@example.org")))
            (should-error (funcall (romacs-mail-address-at-point)) :type 'user-error)
            (should (equal (buffer-string) edited))))))))

(ert-deftest romacs-mail-address-stays-in-the-draft ()
  "Switching or killing the draft must never redirect completion to another buffer."
  (romacs-mail-test-buffers--excursion
    (dolist (kill '(nil t))
      (with-temp-buffer
        (let ((other (current-buffer)))
          (insert "To: Ann\n\n")
          (goto-char (point-min))
          (end-of-line)
          (with-temp-buffer
            (insert "To: Ann\n\n")
            (goto-char (point-min))
            (end-of-line)
            (cl-letf (((symbol-function 'completing-read)
                       (lambda (&rest _)
                         (when kill (kill-buffer))
                         (set-buffer other)
                         "ann@example.org")))
              (should-error (funcall (romacs-mail-address-at-point)) :type 'user-error)))
          (should (equal (buffer-string) "To: Ann\n\n")))))))

(ert-deftest romacs-mail-address-expands-an-alias-and-accepts-a-manual-address ()
  "Expand an alias before prompting and leave both neighbours of a manual entry intact."
  (romacs-mail-test-buffers--excursion
    (with-temp-buffer
      (let ((local-abbrev-table (make-abbrev-table)))
        (define-abbrev local-abbrev-table "team" "team@example.org" nil :system t)
        (insert "To: team, Ann, bob@example.org\n\n")
        (goto-char (point-min))
        (search-forward "team")
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (_ _table _pred match initial &rest _)
                     (should-not match)
                     (should (equal initial "Ann"))
                     "ann@example.org")))
          (funcall (romacs-mail-address-at-point))
          (search-forward "Ann")
          (funcall (romacs-mail-address-at-point)))
        (should (equal (buffer-string) "To: team@example.org, ann@example.org, bob@example.org\n\n"))))))

(provide 'romacs-mail-address-tests)
;;; romacs-mail-address-tests.el ends here
