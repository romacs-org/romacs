;;; gnosis-test-review-layout.el --- Review window layout tests -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

(require 'ert)
(require 'cl-lib)
(require 'gnosis-review)

(defmacro gnosis-test-review-layout--with-buffer (&rest body)
  "Evaluate BODY in an isolated, visible review buffer."
  (declare (indent 0) (debug t))
  `(save-window-excursion
     (delete-other-windows)
     (let* ((buffer (generate-new-buffer " *gnosis-layout-test*"))
            (gnosis-review-buffer-name (buffer-name buffer))
            (gnosis-review--running nil))
       (unwind-protect
           (progn
             (switch-to-buffer buffer)
             (gnosis-mode)
             ,@body)
         (kill-buffer buffer)))))

(defun gnosis-test-review-layout--prefix (window position)
  "Return the review line padding display for WINDOW at POSITION.
Padding is a `before-string' stretch: Neomacs ignores overlay `line-prefix'."
  (seq-some (lambda (overlay)
              (when (eq window (overlay-get overlay 'window))
                (should-not (overlay-get overlay 'line-prefix))
                (get-text-property 0 'display (overlay-get overlay 'before-string))))
            (overlays-at position)))

(ert-deftest gnosis-review-layout-resize-retains-text-and-reading-state ()
  (gnosis-test-review-layout--with-buffer
    (let ((text (concat "Short question\n"
                        (mapconcat #'identity (make-list 30 "wide Ελληνικά") " "))))
      (gnosis-display-keimenon text)
      ;; Initial filling keeps the established readable measure.  Resize
      ;; must not bake in padding or refill this rendered text.
      (should (string-prefix-p "\nShort question\nwide" (buffer-string)))
      (should (seq-every-p (lambda (line) (<= (string-width line) fill-column))
                           (split-string (buffer-string) "\n")))
      (should word-wrap)
      (should-not truncate-lines)

      (let* ((left (selected-window))
             (before (buffer-string))
             (wide-prefix (gnosis-test-review-layout--prefix left 2))
             (right (split-window-right)))
        (set-window-buffer right (current-buffer))
        (goto-char 8)
        (set-mark 5)
        (set-window-point right 12)
        (set-window-start right 2 t)
        (let ((point (point)) (mark (mark))
              (right-point (window-point right))
              (right-start (window-start right)))
          ;; Batch redisplay does not deliver configuration hooks.  Exercise
          ;; the installed callback here; a native lab proves event delivery.
          (run-hooks 'window-configuration-change-hook)
          (should (equal-including-properties before (buffer-string)))
          (should (= point (point)))
          (should (= mark (mark)))
          (should (= right-point (window-point right)))
          (should (= right-start (window-start right)))
          (should (eq left (selected-window)))
          (should-not (equal wide-prefix
                             (gnosis-test-review-layout--prefix left 2)))
          (delete-window right)
          (run-hooks 'window-configuration-change-hook)
          (should (equal wide-prefix
                         (gnosis-test-review-layout--prefix left 2))))))))

(ert-deftest gnosis-review-layout-independent-windows-and-hidden-buffer ()
  (gnosis-test-review-layout--with-buffer
    (gnosis-display-keimenon "Question")
    (let* ((review (current-buffer))
           (left (selected-window))
           (right (split-window-right 30))
           (draft (generate-new-buffer " *gnosis-layout-draft*")))
      (unwind-protect
          (progn
            (set-window-buffer right review)
            (run-hooks 'window-configuration-change-hook)
            (should-not (equal (gnosis-test-review-layout--prefix left 2)
                               (gnosis-test-review-layout--prefix right 2)))
            (set-window-buffer right draft)
            (select-window right)
            (insert "Unsubmitted draft")
            (goto-char 6)
            (set-mark 3)
            (let ((text (buffer-string)) (point (point)) (mark (mark)))
              (window-resize left 5 t)
              (with-current-buffer review
                (run-hooks 'window-configuration-change-hook))
              (should (eq right (selected-window)))
              (should (eq draft (current-buffer)))
              (should (= point (point)))
              (should (= mark (mark)))
              (should (equal text (buffer-string))))
            (set-window-buffer left draft)
            (with-current-buffer review
              (run-hooks 'window-configuration-change-hook)
              (should-not gnosis-review--layout-overlays))
            (set-window-buffer left review)
            (with-current-buffer review
              (run-hooks 'window-configuration-change-hook)
              (should (gnosis-test-review-layout--prefix left 2))))
        (kill-buffer draft)))))

(ert-deftest gnosis-review-layout-disabled-and-mode-cleanup ()
  (gnosis-test-review-layout--with-buffer
    (setq-local gnosis-center-content nil)
    (gnosis-display-keimenon "Question")
    (split-window-right)
    (run-hooks 'window-configuration-change-hook)
    (should-not gnosis-review--layout-overlays)
    (should (string-prefix-p "\nQuestion\n" (buffer-string)))
    (setq-local gnosis-center-content t)
    (run-hooks 'window-configuration-change-hook)
    (should gnosis-review--layout-overlays)
    (let ((overlays gnosis-review--layout-overlays))
      (fundamental-mode)
      (should-not (seq-some #'overlay-buffer overlays))
      (should-not (memq #'gnosis-review--refresh-layout
                        window-configuration-change-hook))
      (should-not (memq #'gnosis-review--refresh-layout
                        after-change-functions)))))

(ert-deftest gnosis-review-layout-narrow-windows-wrap-with-or-without-centering ()
  (dolist (center '(t nil))
    (gnosis-test-review-layout--with-buffer
      (setq-local gnosis-center-content center)
      ;; The default partial-window policy otherwise truncates below 50
      ;; columns even when `truncate-lines' is nil and `word-wrap' is t.
      (setq-local truncate-partial-width-windows 50)
      (gnosis-display-keimenon
       "A question with enough words to require wrapping in a narrow window.")
      (gnosis-display-basic-answer
       "A long answer whose final words must remain visible." t "")
      (goto-char 8)
      (set-mark 4)
      (let ((before (buffer-string))
            (point (point)) (mark (mark))
            (state gnosis-review--state))
        (split-window-right 35)
        (run-hooks 'window-configuration-change-hook)
        (should-not (truncated-partial-width-window-p))
        (should (equal-including-properties before (buffer-string)))
        (should (= point (point)))
        (should (= mark (mark)))
        (should (eq state gnosis-review--state))))))

(ert-deftest gnosis-review-layout-answer-omits-absent-response ()
  "A wrong answer without a nameable response shows no placeholder line."
  (gnosis-test-review-layout--with-buffer
    (gnosis-display-basic-answer "Inferior angle" nil nil)
    (should (string-match-p "Answer: Inferior angle" (buffer-string)))
    (should-not (string-match-p "Your answer" (buffer-string)))
    (gnosis-display-basic-answer "Inferior angle" nil "Right humerus")
    (should (string-match-p "Your answer: Right humerus" (buffer-string)))))

(ert-deftest gnosis-review-layout-correct-and-reference-labels-differ ()
  "Accepted typed answers show Correct Answer highlighted; ungraded
self-grade reveals show Reference in neutral prose."
  (gnosis-test-review-layout--with-buffer
    (gnosis-display-basic-answer "pericardiocentesis" t "pericardiocentesis")
    (should (string-match-p "Correct Answer: pericardiocentesis" (buffer-string)))
    (goto-char (point-min))
    (search-forward "pericardiocentesis")
    (should (eq 'gnosis-face-correct (get-text-property (match-beginning 0) 'face))))
  (gnosis-test-review-layout--with-buffer
    (gnosis-display-basic-answer "pericardiocentesis" t nil "Reference")
    (should (string-match-p "Reference: pericardiocentesis" (buffer-string)))
    (should-not (string-match-p "Correct Answer:\\|\\bAnswer:" (buffer-string)))
    (goto-char (point-min))
    (search-forward "pericardiocentesis")
    (should-not (get-text-property (match-beginning 0) 'face))))

(ert-deftest gnosis-review-layout-answer-blocks-preserve-media-and-literals ()
  "Keep media geometry and literal typed links when formatting feedback."
  (dolist (center '(nil t))
    (gnosis-test-review-layout--with-buffer
      (let* ((gnosis-center-content center)
             (fill-column 100)
             (media (propertize " " 'display '(space :width 5)
                                'gnosis-image-mask '(retained-mask)))
             (answer (concat "Caption\n" media "\n\nTail"))
             (input "[[https://example.org/source][Literal typed link]]")
             (answer-snapshot (copy-sequence answer))
             (input-snapshot (copy-sequence input)))
        (gnosis-display-keimenon "Question")
        (gnosis-display-basic-answer answer nil input)
        (gnosis-display-cloze-user-answer input)
        (should (text-property-any (point-min) (point-max) 'display
                                   (get-text-property 0 'display media)))
        (should (equal '(retained-mask)
                       (get-text-property
                        (text-property-not-all (point-min) (point-max)
                                               'gnosis-image-mask nil)
                        'gnosis-image-mask)))
        (goto-char (point-min))
        (should (search-forward input nil t))
        (should (search-forward input nil t))
        (should (equal-including-properties answer answer-snapshot))
        (should (equal-including-properties input input-snapshot))))))

(ert-deftest gnosis-review-layout-explicit-geometry-is-not-prose ()
  "Keep independent blocks intact even without a native display property."
  (gnosis-test-review-layout--with-buffer
    (let* ((fill-column 12)
           (block (propertize "   Renderer owns this entire block   "
                              'gnosis-display-layout 'independent))
           (snapshot (copy-sequence block)))
      (gnosis-display-keimenon (concat "Prose\n" block "\nTail"))
      (goto-char (point-min))
      (search-forward block)
      (should (equal-including-properties
               block (buffer-substring (match-beginning 0) (match-end 0))))
      (should-not (gnosis-test-review-layout--prefix
                   (selected-window) (line-beginning-position)))
      (forward-line 1)
      (should (gnosis-test-review-layout--prefix (selected-window) (point)))
      (should (equal-including-properties block snapshot)))))

(ert-deftest gnosis-review-layout-latex-image-retains-independent-geometry ()
  "Transfer native LaTeX image ownership without classifying subscripts as media."
  (let* ((gnosis-center-content t)
         (gnosis-latex-preview t)
         (fill-column 5)
         (image '(image :type svg :data "disposable test image")))
    ;; Avoid external TeX processes, but exercise the real overlay transfer.
    (cl-letf (((symbol-function 'org-format-latex)
               (lambda (&rest _)
                 (overlay-put (make-overlay (point-min) (point-max))
                              'display image))))
      (let* ((text (gnosis-org-format-string "$x + y$"))
             (result (gnosis-review--format-string text)))
        (should (equal-including-properties text result))
        (should (eq 'independent (get-text-property 0 'gnosis-display-layout result)))
        (should (equal image (get-text-property 0 'display result)))))))

(ert-deftest gnosis-review-layout-centers-model-picture-only-when-marked ()
  "A marked model picture is centered; other media keep their own layout."
  (gnosis-test-review-layout--with-buffer
    (gnosis-display-keimenon "Find the bone")
    (let ((inhibit-read-only t) picture image)
      (goto-char (point-max))
      (insert "\n")
      (setq picture (point))
      (insert (propertize " " 'display '(space :width (40))) "\n")
      (setq image (point))
      (insert (propertize " " 'display '(space :width (40))) "\n")
      (gnosis-review--mark-picture picture (1+ picture))
      (let ((window (selected-window)))
        (should (equal (gnosis-review--picture-bounds) (cons picture (1+ picture))))
        (should (gnosis-test-review-layout--prefix window picture))
        (should-not (gnosis-test-review-layout--prefix window image))
        ;; Question text is centered with the same padding primitive.
        (should (gnosis-test-review-layout--prefix window 2))
        ;; Padding never takes the first text's underline or background:
        ;; it is the theme's own background, across a theme switch too.
        (let ((padding (seq-some (lambda (overlay) (overlay-get overlay 'before-string))
                                 (overlays-at picture))))
          (should (plist-member (get-text-property 0 'face padding) :underline))
          (should-not (plist-get (get-text-property 0 'face padding) :underline))
          (should (eq (plist-get (get-text-property 0 'face padding) :inherit) 'default)))))))

(ert-deftest gnosis-review-layout-feedback-pins-picture ()
  "Feedback shows a retained picture from the top without moving text."
  (gnosis-test-review-layout--with-buffer
    (let ((inhibit-read-only t) (window (selected-window)))
      (insert "Question\n")
      (let ((picture (point)))
        (insert " \n")
        (gnosis-review--mark-picture picture (1+ picture)))
      (insert "Answer\nNext review\n")
      (let ((text (buffer-string)) (point (point)))
        (dolist (visible '(t nil))
          (set-window-point window point)
          (set-window-start window 12)
          (cl-letf (((symbol-function 'pos-visible-in-window-p) (lambda (&rest _) visible)))
            (gnosis-review--pin-picture))
          (should (= (point-min) (window-start window)))
          (should (equal text (buffer-string)))
          ;; Point moves only when it would otherwise scroll the picture away.
          (should (= (if visible point (point-min)) (window-point window)))))
      ;; Without a model picture, feedback windows are untouched.
      (with-silent-modifications
        (remove-text-properties (point-min) (point-max) '(gnosis-model-picture nil)))
      (set-window-start window 12)
      (gnosis-review--pin-picture)
      (should (= 12 (window-start window))))))

(ert-deftest gnosis-review-layout-header-count-is-not-an-error ()
  "The header's count reads as progress, not as an error."
  (with-temp-buffer
    (setq-local gnosis-review--state
                (gnosis-review-state-create :reviewed 0 :total 1 :remaining '(1)))
    (let* ((header (gnosis-review--header-line))
           (faces (cl-loop for i below (length header)
                           append (ensure-list (get-text-property i 'face header)))))
      (should (string-match-p "0 / 1" header))
      (should (memq 'gnosis-face-header-count faces))
      (should-not (memq 'gnosis-face-false faces))
      (should-not (memq 'error faces)))))

(provide 'gnosis-test-review-layout)
;;; gnosis-test-review-layout.el ends here
