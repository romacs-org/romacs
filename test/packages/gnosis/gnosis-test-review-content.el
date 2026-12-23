;;; gnosis-test-review-content.el --- Encounter content guards -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:
;; Native edits preserve answered encounters; unrelated drift cannot grade them.

;;; Code:
(require 'ert)
(require 'gnosis-review-test-support)
(require 'gnosis-image-test-support)
(require 'gnosis-model-test-support)
(require 'gnosis-review)
(require 'gnosis-export-import)

(defmacro gnosis-test-content-with (kind mode &rest body)
  "Run BODY in a review buffer with an unanswered KIND of card in MODE."
  (declare (indent 2) (debug t))
  `(gnosis-test-with-db
     (gnosis-test-content--add ,kind)
     (save-window-excursion
       (with-temp-buffer
         (gnosis-mode)
         (gnosis-test-content--state ,mode)
         ,@body))))

(defun gnosis-test-content--modes (rows)
  "Pair ROWS with the two study modes in turn."
  (cl-loop for row in rows for due = t then (not due)
           collect (cons (if due 'due 'practice) row)))

(ert-deftest gnosis-test-content-input-drift ()
  "No kind of answer survives a change, or a quit, while it is typed."
  (pcase-dolist (`(,mode ,kind ,fault)
                 (gnosis-test-content--modes
                  '(("mcq" content) ("mcq" encounter) ("cloze" encounter) ("cloze" content)
                    ("mc-cloze" content) ("mc-cloze" encounter) ("mcq" quit) ("cloze" quit)
                    ("mc-cloze" quit))))
    (ert-info ((format "%s %s %s" mode kind fault))
      (gnosis-test-content-with kind mode
                                (let ((before (gnosis-test-content--evidence))
                                      (state (copy-tree (gnosis-review--state-data gnosis-review--state)))
                                      signalled)
                                  (condition-case err
                                      (gnosis-test-content--answer
                                       kind (lambda ()
                                              (pcase fault
                                                ('content (gnosis-update 'themata '(= answer '("new")) '(= id 222)))
                                                ('encounter (setq gnosis-review--state
                                                                  (copy-gnosis-review-state gnosis-review--state)))
                                                ('quit (signal 'quit nil)))))
                                    ((user-error quit) (setq signalled (car err))))
                                  (should (eq signalled (if (eq fault 'quit) 'quit 'gnosis-review-content-changed)))
                                  (should (equal before (gnosis-test-content--evidence)))
                                  (should (equal state (gnosis-review--state-data gnosis-review--state)))
                                  (when (eq fault 'quit)
                                    (let ((answer (gnosis-test-content--answer kind)))
                                      (gnosis-review-result 222 (car answer) (cdr answer)))
                                    (should-not (gnosis-review-state-remaining gnosis-review--state))))))))

(ert-deftest gnosis-test-content-final-drift-and-retry ()
  "Any changed part of the card refuses the grade; unchanged, it is kept once."
  (pcase-dolist (`(,mode ,kind)
                 (gnosis-test-content--modes '(("mcq") ("cloze") ("mc-cloze") ("basic"))))
    (gnosis-test-content-with kind mode
                              (when (equal kind "basic")
                                (gnosis-update 'themata '(= hypothesis '("hint")) '(= id 222)))
                              (let* ((answer (gnosis-test-content--answer kind))
                                     (flipped (gnosis-review--override-result (cdr answer) (not (car answer))))
                                     (before (gnosis-test-content--evidence)))
                                (pcase-dolist (`(,table ,field ,value)
                                               '((themata answer ("new")) (themata keimenon "Changed question")
                                                 (themata hypothesis ("Changed hint"))
                                                 (extras parathema "Changed explanation")
                                                 (extras review-image "Changed image")))
                                  (ert-info ((format "%s %s %s" mode kind field))
                                    (let ((old (gnosis-get field table '(= id 222))))
                                      (gnosis-update table `(= ,field ',value) '(= id 222))
                                      (should-error (gnosis-review-result 222 (car answer) (cdr answer)) :type 'user-error)
                                      (should-error (gnosis-review-result 222 (not (car answer)) flipped) :type 'user-error)
                                      (should (equal before (gnosis-test-content--evidence)))
                                      (gnosis-update table `(= ,field ',old) '(= id 222)))))
                                (gnosis-review-result 222 (car answer) (cdr answer))
                                (let ((once (gnosis-test-content--evidence)))
                                  (gnosis-review-result 222 (car answer) (cdr answer))
                                  (should (equal once (gnosis-test-content--evidence))))
                                (should (= 1 (length (gnosis-select '* (if (eq mode 'due) 'review-events
                                                                         'practice-events)))))
                                (should-not (gnosis-review-state-remaining gnosis-review--state))))))

(defun gnosis-test-content--saved (fields)
  "Require the card's FIELDS, an alist of editor headings, to be stored."
  (pcase-dolist (`(,name . ,text) fields)
    (let ((value (pcase-exhaustive name
                   ("Keimenon" (gnosis-get 'keimenon 'themata '(= id 222)))
                   ("Hypothesis" (gnosis-get 'hypothesis 'themata '(= id 222)))
                   ("Answer" (gnosis-get 'answer 'themata '(= id 222)))
                   ("Parathema" (gnosis-get 'parathema 'extras '(= id 222))))))
      (should (equal text (if (listp value) (car value) value))))))

(ert-deftest gnosis-test-content-edit-action ()
  "Editing during feedback, then Next or Quit, keeps the original grade once."
  (let ((all '(cancel nil
                      (("Keimenon" . "The old revised question"))
                      (("Hypothesis" . "type"))
                      (("Keimenon" . "The new answer") ("Answer" . "new"))
                      (("Parathema" . "Revised explanation"))))
        (turn 0))
    (dolist (kind '("basic" "mcq" "cloze" "mc-cloze"))
      (dolist (edit all)
        ;; MCQ choices must continue to contain the canonical answer.
        (unless (and (member kind '("mcq" "mc-cloze")) (equal edit '(("Hypothesis" . "type"))))
          (let ((mode (if (cl-evenp turn) 'due 'practice))
                (success (< (% turn 4) 2))
                (final (if (memq (% turn 3) '(0 1)) ?n ?q)))
            (cl-incf turn)
            (ert-info ((format "%s %s %s %c %S" kind mode success final edit))
              (gnosis-test-content-with kind mode
                                        (when (equal kind "cloze")
                                          (sqlite-execute gnosis-db "UPDATE themata SET hypothesis = 'nil' WHERE id = 222"))
                                        (let* ((answer (gnosis-test-content--answer kind nil (if success "old" "wrong")))
                                               (scheduled (gnosis-select '* 'scheduler-state))
                                               (content (gnosis--draft-content gnosis-db 222))
                                               (accepted (gnosis-test-content--edit-actions answer (list edit) (list final))))
                                          (should (eq success (car accepted)))
                                          (should (equal (plist-get (cdr answer) :preview) (plist-get (cdr accepted) :preview)))
                                          (should (equal (list (cons 222 success))
                                                         (gnosis-review-state-outcomes gnosis-review--state)))
                                          (should (equal (and (not success) '(222))
                                                         (gnosis-review-state-remaining gnosis-review--state)))
                                          (let ((once (gnosis-test-content--evidence)))
                                            (gnosis-review-result 222 (car accepted) (cdr accepted))
                                            (should (equal once (gnosis-test-content--evidence))))
                                          (should (equal (if (eq mode 'due) '(1 0) '(0 1))
                                                         (list (length (gnosis-select '* 'review-events))
                                                               (length (gnosis-select '* 'practice-events)))))
                                          (when (eq mode 'practice)
                                            (should (equal scheduled (gnosis-select '* 'scheduler-state))))
                                          (if (eq edit 'cancel)
                                              (should (equal content (gnosis--draft-content gnosis-db 222)))
                                            (gnosis-test-content--saved edit)))))))))))

(ert-deftest gnosis-test-content-repeated-edit-and-aliases ()
  "Repeated saves keep the captured grade; only an override changes it."
  (pcase-dolist (`(,mode ,success ,override)
                 '((due nil nil) (practice t nil) (practice nil t) (due t t)))
    (ert-info ((format "%s success %s override %s" mode success override))
      (gnosis-test-content-with "basic" mode
                                (let ((accepted
                                       (gnosis-test-content--edit-actions
                                        (gnosis-test-content--answer "basic" nil (if success "old" "wrong"))
                                        '((("Accepted aliases" . "- wrong")) (("Answer" . "new"))
                                          (("Accepted aliases" . "")) cancel nil)
                                        (if override '(?o ?n) '(?n)))))
                                  (should (eq (if override (not success) success) (car accepted)))
                                  (should (equal '("new") (gnosis-get 'answer 'themata '(= id 222))))
                                  (should-not (gnosis-get 'accepted-aliases 'themata '(= id 222)))
                                  (should (= 1 (gnosis-review-state-reviewed gnosis-review--state))))))))

(ert-deftest gnosis-test-content-edit-untrusted-changes ()
  "Native edits never acknowledge foreign content, connections or encounters."
  (let ((mode 'practice))
    (dolist (phase '(before-edit before-save after-save))
      (dolist (fault '(content deletion database owner checkpoint successor))
        (setq mode (if (eq mode 'due) 'practice 'due))
        (gnosis-test-with-db
          (gnosis-test-content--add "basic")
          (save-window-excursion
            (with-temp-buffer
              (gnosis-mode)
              (gnosis-test-content--state mode)
              (let* ((answer (gnosis-test-content--answer "basic"))
                     (origin (current-buffer))
                     (database gnosis-db)
                     (gnosis-save-hook nil)
                     (choices '(?e ?n))
                     expected
                     (mutate
                      (lambda ()
                        (with-current-buffer origin
                          (pcase fault
                            ('content (gnosis-update 'themata '(= answer '("foreign")) '(= id 222)))
                            ('deletion (gnosis-delete-themata '(222)))
                            ('database (setq gnosis-db (gnosis-sqlite-open gnosis-test--db-file)))
                            ('owner (setq gnosis-review--state (copy-gnosis-review-state gnosis-review--state)))
                            ('checkpoint (setf (gnosis-review-state-event-id gnosis-review--state) "other-attempt"))
                            ('successor
                             (let ((successor (copy-gnosis-review-state gnosis-review--state)))
                               (setf (gnosis-review-state-session-id successor) "successor")
                               (gnosis-sqlite-with-transaction gnosis-db
                                 (gnosis-review--save-session successor)))))
                          (setq expected (gnosis-test-content--evidence))))))
                (unwind-protect
                    (cl-letf (((symbol-function 'gnosis-review--read-action) (lambda (&rest _) (pop choices)))
                              ((symbol-function 'y-or-n-p) (lambda (&rest _) nil))
                              ((symbol-function 'recursive-edit)
                               (lambda ()
                                 (gnosis-test-content--edit-field "Keimenon" "Native revision")
                                 (when (eq phase 'before-save) (funcall mutate))
                                 (cl-letf (((symbol-function 'exit-recursive-edit) #'ignore))
                                   (call-interactively (key-binding (kbd "C-c C-c"))))
                                 (set-buffer origin)
                                 (when (eq phase 'after-save) (funcall mutate)))))
                      (when (eq phase 'before-edit) (funcall mutate))
                      (let ((err (should-error
                                  (gnosis-review-actions (car answer) 222 (cdr answer)))))
                        (should (string-match-p "changed\\|outdated\\|stale\\|deleted"
                                                (error-message-string err))))
                      (should expected)
                      (should (equal expected (gnosis-test-content--evidence)))
                      (should-not (sqlite-select gnosis-db "SELECT * FROM review_events"))
                      (should-not (sqlite-select gnosis-db "SELECT * FROM practice_events")))
                  (unless (eq gnosis-db database)
                    (gnosis-sqlite-close gnosis-db)
                    (setq gnosis-db database))
                  (when (get-buffer "*Gnosis Edit*")
                    (with-current-buffer "*Gnosis Edit*" (set-buffer-modified-p nil))
                    (kill-buffer "*Gnosis Edit*")))))))))))

(ert-deftest gnosis-test-content-edit-occurrence-and-rollback ()
  "A replacement draft or failed save cannot acknowledge a pending edit."
  (pcase-dolist (`(,mode ,fault)
                 '((due replacement) (practice rollback) (due cancel-foreign)))
    (ert-info ((symbol-name fault))
      (gnosis-test-with-db
        (gnosis-test-content--add "basic")
        (save-window-excursion
          (with-temp-buffer
            (gnosis-mode)
            (gnosis-test-content--state mode)
            (let* ((answer (gnosis-test-content--answer "basic"))
                   (before (gnosis-test-content--evidence))
                   (origin (current-buffer))
                   (gnosis-save-hook nil)
                   (save (symbol-function 'gnosis-save-thema))
                   (choices '(?e ?n)))
              (unwind-protect
                  (cl-letf (((symbol-function 'gnosis-review--read-action) (lambda (&rest _) (pop choices)))
                            ((symbol-function 'recursive-edit)
                             (lambda ()
                               (when (eq fault 'replacement)
                                 ;; Reusing the same buffer/ID is still a new native edit.
                                 (set-buffer-modified-p nil)
                                 (gnosis-edit-thema 222))
                               (gnosis-test-content--edit-field "Keimenon" "Native revision")
                               (when (eq fault 'cancel-foreign)
                                 (gnosis-update 'themata '(= answer '("foreign")) '(= id 222)))
                               (cl-letf (((symbol-function 'exit-recursive-edit) #'ignore)
                                         ((symbol-function 'gnosis-save-thema)
                                          (lambda (thema &optional return-ids)
                                            (prog1 (funcall save thema return-ids)
                                              (when (eq fault 'rollback) (error "Injected save failure"))))))
                                 (call-interactively (key-binding
                                                      (kbd (if (eq fault 'cancel-foreign)
                                                               "C-c C-k" "C-c C-c")))))
                               (set-buffer origin))))
                    (should-error (gnosis-review-actions (car answer) 222 (cdr answer)))
                    (should (equal before (gnosis-test-content--evidence)))
                    (when (eq fault 'rollback)
                      (should (equal "The old answer" (gnosis-get 'keimenon 'themata '(= id 222))))))
                (when (get-buffer "*Gnosis Edit*")
                  (with-current-buffer "*Gnosis Edit*" (set-buffer-modified-p nil))
                  (kill-buffer "*Gnosis Edit*"))))))))))

(ert-deftest gnosis-test-content-edited-alias-applies-next-time ()
  "Adding an alias cannot turn the captured failure into success."
  (gnosis-test-content-with "basic" 'due
                            (let ((accepted (gnosis-test-content--edit-actions
                                             (gnosis-test-content--answer "basic" nil "wrong")
                                             '((("Accepted aliases" . "- wrong"))))))
                              (should-not (car accepted))
                              ;; The failure is still requeued under the existing retry policy.
                              (should (equal '(222) (gnosis-review-state-remaining gnosis-review--state)))
                              (should (car (gnosis-test-content--answer "basic" nil "wrong"))))))

(defun gnosis-test-content--media-answer (kind success)
  "Capture a real KIND review result for SUCCESS, faking only device input."
  (let ((depth 0)
        (gnosis-review-buffer-name (buffer-name)))
    (cl-letf (((symbol-function 'gnosis-model-open) #'gnosis-test-model--canvas)
              ((symbol-function 'gnosis-model--canvas-size) (lambda () 400))
              ((symbol-function 'recursion-depth) (lambda () depth))
              ((symbol-function 'exit-recursive-edit) #'ignore)
              ((symbol-function 'recursive-edit)
               (lambda ()
                 (setq depth 1)
                 (gnosis-test-model--wait-for-preparation)
                 (when (equal kind "model")
                   (gnosis-test-model--review-pick (if success "triangle" "other")))
                 (call-interactively (key-binding (kbd "RET")))))
              ((symbol-function 'gnosis--read-string-with-input-method)
               (lambda (&rest _) (if success "old" "wrong")))
              ((symbol-function 'gnosis-image-input)
               (lambda (&rest _) (list t (if success "left" "right")))))
      (cadr (gnosis-review--display-thema 222)))))

(ert-deftest gnosis-test-content-media-edit-actions ()
  "Image, model and combined owners preserve outcomes but retain stale guards."
  (dolist (kind '("model" "model-name" "image-region" "image-occlusion" "basic"))
    (pcase-dolist (`(,mode ,success ,fault)
                   '((practice nil nil) (due t override) (practice t content)
                     (due nil resource) (due t owner)))
      (ert-info ((format "%s %s %s %s" kind mode success fault))
        (gnosis-test-with-db
          (let* ((model (member kind '("model" "model-name")))
                 (reference (if model (gnosis-model-import (gnosis-test-model--scene))
                              (gnosis-image-import (gnosis-test-image--file) gnosis-test-image--regions)))
                 (asset (if model
                            (expand-file-name "triangle.obj"
                                              (file-name-directory (expand-file-name reference (gnosis-assets-root))))
                          (alist-get 'path (gnosis-image-resolve reference))))
                 (hypothesis (pcase kind
                               ("model" (list reference "0" "0" "1"))
                               ("model-name" (list reference "triangle" "0" "0" "1"))
                               ("image-region" (list reference))
                               ("image-occlusion" (list reference "left" "hide-target"))))
                 (canonical (pcase kind ("model" "triangle") ("image-region" "left") (_ "old"))))
            (gnosis-add-thema-fields
             kind (if (equal kind "basic") (format "Question [[gnosis-image:%s]]" reference) "Question")
             hypothesis (list canonical) "Explanation" nil 0 nil nil 222)
            (save-window-excursion
              (with-temp-buffer
                (gnosis-mode)
                (gnosis-test-content--state mode)
                (cl-letf (((symbol-function 'gnosis-image--decode) #'ignore)
                          ((symbol-function 'gnosis-image-mask) (lambda (&rest _) "[image]"))
                          ((symbol-function 'gnosis-image-format-string) (lambda (text &rest _) text)))
                  (let* ((answer (gnosis-test-content--media-answer kind success))
                         (before (gnosis-test-content--evidence))
                         (scheduled (sqlite-select gnosis-db "SELECT * FROM scheduler_state"))
                         (edits (list '(("Keimenon" . "Future question"))
                                      (list (cons "Answer" (pcase kind
                                                             ("model" "other")
                                                             ("image-region" "right")
                                                             (_ "new")))))))
                    (when (member kind '("basic" "model-name" "image-occlusion"))
                      (setq edits (append edits '((("Accepted aliases" . "- wrong"))))))
                    (should (eq success (car answer)))
                    (if (memq fault '(content resource owner))
                        (progn
                          (should-error
                           (gnosis-test-content--edit-actions
                            answer edits nil
                            (lambda ()
                              (pcase fault
                                ('content (gnosis-update 'themata '(= keimenon "Foreign question") '(= id 222)))
                                ('resource (delete-file asset))
                                ('owner (setq gnosis-review--state (copy-gnosis-review-state gnosis-review--state)))))))
                          (should (equal before (gnosis-test-content--evidence))))
                      (let ((accepted (gnosis-test-content--edit-actions
                                       answer edits (if (eq fault 'override) '(?o ?q) '(?q)))))
                        (should (eq (if (eq fault 'override) (not success) success)
                                    (car accepted)))
                        (should (= 1 (gnosis-review-state-reviewed gnosis-review--state)))
                        (let ((once (gnosis-test-content--evidence)))
                          (gnosis-review-result 222 (car accepted) (cdr accepted))
                          (should (equal once (gnosis-test-content--evidence)))))
                      (when (eq mode 'practice)
                        (should (equal scheduled (sqlite-select gnosis-db "SELECT * FROM scheduler_state")))
                        (should-not (sqlite-select gnosis-db "SELECT * FROM review_events"))))))))))))))

(provide 'gnosis-test-review-content)
;;; gnosis-test-review-content.el ends here
