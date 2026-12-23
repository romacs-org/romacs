;;; gnosis-test-save-and-batch-guards.el --- Lost edits and wrong batches -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; Scheduled batches keep the daily bury policy, and saving a draft never
;; drops or misfiles what was written.

;;; Code:

(require 'ert)
(require 'gnosis-test-helpers)
(require 'gnosis-agent)
(require 'gnosis-review)
(require 'gnosis-inbox)

;;; Scheduled batches

(defun gnosis-test-guards--cards (&rest ids)
  "Create one due basic card for each of IDS."
  (dolist (id ids)
    (gnosis-test--add-basic-thema (format "Question %d" id) "a" nil nil id)))

(defun gnosis-test-guards--select (groups limit due)
  "Return the selected and excluded IDs of GROUPS under LIMIT and DUE."
  (let ((selection (gnosis-agent--group-selection nil groups limit due)))
    (list (mapcan (lambda (group) (append (plist-get group :selected-ids) nil))
                  (append (plist-get selection :groups) nil))
          (append (plist-get selection :excluded-ids) nil))))

(ert-deftest gnosis-guards-buried-card-takes-no-group-slot ()
  (gnosis-test-with-db
    (gnosis-test-guards--cards 101 102 103)
    (gnosis-db-bury-thema 101)
    (should (equal '((102) (101)) (gnosis-test-guards--select '((101 102 103)) 1 t)))
    ;; Practice ignores burial.
    (should (equal '((101) nil) (gnosis-test-guards--select '((101 102 103)) 1 nil)))))

(ert-deftest gnosis-guards-groups-take-one-sibling-of-a-family ()
  (gnosis-test-with-db
    (gnosis-test-guards--cards 101 102 103)
    (gnosis-db-set-family '(101 102) "double:x")
    (should (equal '((102 103) (101)) (gnosis-test-guards--select '((102 103) (101)) 5 t)))
    (let ((gnosis-bury-siblings nil))
      (should (equal '((102 103 101) nil)
                     (gnosis-test-guards--select '((102 103) (101)) 5 t))))))

(ert-deftest gnosis-guards-scheduled-after-practice-skips-buried-and-sibling ()
  (gnosis-test-with-db
    (let ((gnosis-review-buffer-name "*Gnosis Guards Test*")
          (gnosis-review--running nil)
          (buffers (buffer-list))
          (register-alist nil)
          prompt started)
      (gnosis-test-guards--cards 101 102 103 104)
      (gnosis-db-set-family '(101 102) "double:x")
      (save-window-excursion
        (unwind-protect
            (progn
              (cl-letf (((symbol-function 'gnosis-review-process-thema)
                         (lambda (id state)
                           (let ((gnosis-review--state state))
                             (gnosis-review-result id t (gnosis-review-algorithm id t))))))
                (gnosis-review-loop '(101 102 103 104) 'practice))
              (gnosis-db-bury-thema 103)
              (cl-letf (((symbol-function 'y-or-n-p) (lambda (text) (setq prompt text) t))
                        ((symbol-function 'gnosis-review--run-state)
                         (lambda (_buffer state) (setq started state))))
                (gnosis-review-summary-scheduled))
              (should (string-search "Due: 2;" prompt))
              (should (string-search "0 not yet due, 2 buried or sibling." prompt))
              (should (equal '(101 104) (gnosis-review-state-selected started))))
          (mapc #'kill-buffer (seq-difference (buffer-list) buffers)))))))

;;; Native drafts

(defun gnosis-test-guards--change (old new)
  "Replace the last OLD in this draft with NEW."
  (goto-char (point-max))
  (search-backward old)
  (replace-match new t t))

(ert-deftest gnosis-guards-copied-entry-keeps-its-edit ()
  (gnosis-test-with-db
    (let ((gnosis-save-hook nil) (gnosis-review-editing-p nil))
      (gnosis-test--add-basic-thema "Question" "original" nil nil 101)
      (save-window-excursion
        (unwind-protect
            (progn
              (gnosis-edit-thema 101)
              ;; Copy the whole entry below itself and change only the copy.
              (let ((entry (buffer-string)))
                (goto-char (point-max))
                (insert "\n")
                (insert-for-yank entry))
              (gnosis-test-guards--change "original" "variant")
              (let ((text (buffer-string)))
                (should (string-search
                         "GNOSIS_ID to NEW"
                         (cadr (should-error (gnosis-save) :type 'user-error))))
                (should (equal text (buffer-string))))
              (should (equal '((101 ("original"))) (gnosis-select '[id answer] 'themata)))
              ;; As the message says, a NEW copy saves beside the original.
              (gnosis-test-guards--change ":GNOSIS_ID: 101" ":GNOSIS_ID: NEW")
              (gnosis-save)
              (should-not (get-buffer "*Gnosis Edit*"))
              (should (equal '("original") (gnosis-get 'answer 'themata '(= id 101))))
              (should (equal '(("original") ("variant"))
                             (sort (gnosis-select 'answer 'themata nil t)
                                   (lambda (a b) (string< (car a) (car b)))))))
          (when (get-buffer "*Gnosis Edit*") (kill-buffer "*Gnosis Edit*")))))))

(ert-deftest gnosis-guards-repeated-id-line-saves-nothing ()
  (dolist (line '(":gnosis_id:  101  \n" ":gnosis_id: NEW\n"))
    (ert-info (line)
      (gnosis-test-with-db
        (let ((gnosis-save-hook nil) (gnosis-review-editing-p nil))
          (gnosis-test--add-basic-thema "Question" "original" nil nil 101)
          (save-window-excursion
            (unwind-protect
                (progn
                  (gnosis-edit-thema 101)
                  (gnosis-test-guards--change "original" "variant")
                  (goto-char (point-min))
                  (search-forward ":GNOSIS_TYPE:")
                  (goto-char (line-beginning-position))
                  (insert-for-yank line)
                  (let ((text (buffer-string)))
                    (should (string-search
                             "delete the repeated line"
                             (cadr (should-error (gnosis-save) :type 'user-error))))
                    (should (equal text (buffer-string))))
                  (should (equal '((101 ("original")))
                                 (gnosis-select '[id answer] 'themata nil))))
              (when (get-buffer "*Gnosis Edit*") (kill-buffer "*Gnosis Edit*")))))))))

(ert-deftest gnosis-guards-double-links-follow-each-side ()
  (gnosis-test-with-db
    (pcase-let ((`(,forward ,reverse)
                 (gnosis-save-thema
                  '("NEW" "double" "Ask [[id:aaa][A]]" nil ("Reply [[id:bbb][B]]")
                    "See [[id:ccc][C]]" nil)
                  t)))
      (cl-flet ((links (id) (sort (gnosis-select 'dest 'thema-links `(= source ,id) t)
                                  #'string<)))
        (should (equal '("aaa" "ccc") (links forward)))
        (should (equal '("bbb" "ccc") (links reverse))))
      (should-not (gnosis--stale-links))
      (should-not (gnosis--missing-links)))))

;;; Inbox drafts

(defmacro gnosis-test-guards--with-proposal (target &rest body)
  "Propose replacing a stored card, bind its ID to TARGET and run BODY.
BODY runs in the inbox view."
  (declare (indent 1) (debug t))
  `(gnosis-test-with-db
     (let ((,target (gnosis-test--add-basic-thema "Old card" "old"))
           (gnosis-save-hook nil) (gnosis-review-editing-p nil))
       (gnosis-inbox-propose-rework
        ,target (list (list :type "basic" :keimenon "New card" :answer '("new")))
        :agent "test" :reason "rework")
       (save-window-excursion
         (unwind-protect (progn (gnosis-inbox) ,@body)
           (dolist (name '("*Gnosis Inbox Draft*" "*Gnosis Inbox*"))
             (when (get-buffer name) (kill-buffer name))))))))

(defun gnosis-test-guards--inbox ()
  "Return stored questions, suspensions and the inbox file."
  (list (gnosis-select '[id keimenon] 'themata nil)
        (gnosis-select '[thema-id suspended] 'scheduler-state nil)
        (gnosis-inbox--read (gnosis-inbox-file))))

(defun gnosis-test-guards--refuses (save message)
  "Require SAVE to refuse with MESSAGE and change nothing."
  (let ((before (list (buffer-string) (gnosis-test-guards--inbox))))
    (should (string-search message (cadr (should-error (funcall save) :type 'user-error))))
    (should (equal before (list (buffer-string) (gnosis-test-guards--inbox))))))

(ert-deftest gnosis-guards-any-save-approves-an-inbox-draft ()
  (gnosis-test-guards--with-proposal target
    (gnosis-inbox-edit)
    (should (eq #'gnosis-save (key-binding (kbd "C-c C-c"))))
    (gnosis-test-guards--change "New card" "Edited card")
    (call-interactively #'gnosis-save)
    (should-not (get-buffer "*Gnosis Inbox Draft*"))
    (should (= 1 (gnosis-get 'suspended 'scheduler-state `(= thema-id ,target))))
    (should (equal '(applied) (mapcar (lambda (entry) (plist-get entry :state))
                                      (gnosis-inbox-parse
                                       (gnosis-inbox--read (gnosis-inbox-file))))))))

(ert-deftest gnosis-guards-no-save-ignores-a-changed-target ()
  (dolist (save '(gnosis-save gnosis-inbox-draft-save))
    (gnosis-test-guards--with-proposal target
      (gnosis-inbox-edit)
      (gnosis-update-thema target "Changed" '("") '("old") "" nil nil)
      (gnosis-test-guards--refuses save "changed since the proposal"))))

(ert-deftest gnosis-guards-saved-proposal-takes-no-second-edit ()
  (dolist (save '(gnosis-save gnosis-inbox-draft-save))
    (gnosis-test-guards--with-proposal _target
      (gnosis-inbox-edit)
      (gnosis-test-guards--change "New card" "Second edit")
      ;; The cards are stored, but the inbox never recorded it.
      (gnosis-inbox-apply (car (gnosis-inbox-parse
                                (gnosis-inbox--read (gnosis-inbox-file)))))
      (gnosis-test-guards--refuses save "Already saved as #")
      (kill-buffer)
      (set-buffer "*Gnosis Inbox*")
      (gnosis-test-guards--refuses #'gnosis-inbox-edit "Already saved as #")
      (should-not (get-buffer "*Gnosis Inbox Draft*"))
      ;; Accepting closes the entry without a second card.
      (gnosis-inbox-accept)
      (should (equal '("New card" "Old card")
                     (sort (gnosis-select 'keimenon 'themata nil t) #'string<))))))

(provide 'gnosis-test-save-and-batch-guards)
;;; gnosis-test-save-and-batch-guards.el ends here
