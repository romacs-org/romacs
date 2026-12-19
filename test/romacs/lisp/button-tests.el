;;; button-tests.el --- Tests for button navigation across widgets -*- lexical-binding: t; -*-

(require 'ert)
(require 'button)
(require 'wid-edit)
(require 'tree-widget)

(ert-deftest button-previous-skips-widgets ()
  (with-temp-buffer
    (let ((b1 (insert-text-button "first")))
      (insert " ")
      (widget-create 'link "link widget")
      (insert " ")
      (let* ((after-widget (point))
             (b2 (insert-button "second"))
             (from-gap (previous-button after-widget))
             (from-b2 (previous-button (button-start b2))))
        (should from-gap)
        (should (equal (button-label from-gap) "first"))
        (should (= (button-start from-gap) (button-start b1)))
        (should from-b2)
        (should (equal (button-label from-b2) "first"))
        (goto-char (button-start b2))
        (let ((moved (backward-button 1 t nil t)))
          (should moved)
          (should (equal (button-label moved) "first"))
          (should (= (point) (button-start b1))))))))

(ert-deftest button-previous-skips-multiple-widgets-and-non-category-button-prop ()
  (with-temp-buffer
    (let ((b1 (insert-button "overlay-first")))
      (widget-create 'link "w1")
      (insert " ")
      (widget-create 'push-button "w2")
      (insert (propertize "fake" 'button 'non-button))
      (insert " ")
      (let* ((b2 (insert-text-button "text-second"))
             (prev (previous-button (button-start b2))))
        (should (eq prev b1))
        (should (equal (button-label prev) "overlay-first"))))))

(ert-deftest button-previous-returns-nil-with-only-widgets ()
  (with-temp-buffer
    (widget-create 'link "only widget")
    (insert " trailing")
    (should-not (previous-button (point)))
    (should-not (previous-button (point-min)))))

(ert-deftest button-previous-respects-narrowing-past-widget ()
  (with-temp-buffer
    (insert-text-button "hidden")
    (insert " ")
    (let ((start (point)))
      (widget-create 'link "visible widget")
      (insert " ")
      (let ((b2 (insert-text-button "visible")))
        (save-restriction
          (narrow-to-region start (point-max))
          (should-not (previous-button (button-start b2))))))))

(ert-deftest button-backward-navigates-tree-widget-labels ()
  (with-temp-buffer
    (let* ((make-label (lambda (name)
                         (with-temp-buffer
                           (insert " o ")
                           (insert-text-button name)
                           (buffer-string))))
           (tree (widget-convert
                  'tree-widget
                  :tag (funcall make-label "root")
                  :open t
                  :args (list (widget-convert 'tree-widget
                                              :tag (funcall make-label "child1"))
                              (widget-convert 'tree-widget
                                              :tag (funcall make-label "child2"))))))
      (widget-create tree)
      (goto-char (point-min))
      (should (equal (button-label (forward-button 1 nil nil t)) "root"))
      (should (equal (button-label (forward-button 1 nil nil t)) "child1"))
      (should (equal (button-label (forward-button 1 nil nil t)) "child2"))
      (should (equal (button-label (backward-button 1 t nil t)) "child1"))
      (should (equal (button-label (backward-button 1 t nil t)) "root")))))

(ert-deftest button-previous-skips-many-widgets-iteratively ()
  (with-temp-buffer
    (insert-text-button "first")
    (dotimes (_ 2000)
      (insert " ")
      (widget-create 'link "x"))
    (insert " end")
    (let ((prev (previous-button (point))))
      (should prev)
      (should (equal (button-label prev) "first")))))

(ert-deftest button-previous-adjacent-and-bob-boundaries ()
  (with-temp-buffer
    (let ((b1 (insert-text-button "one"))
          (b2 (insert-text-button "two")))
      (should (equal (button-label (previous-button (button-start b2))) "one"))
      (should (equal (button-label (previous-button (button-start b2) t)) "two"))
      (should-not (previous-button (button-start b1)))
      (should (equal (button-label (previous-button (button-start b1) t)) "one")))))

;;; button-tests.el ends here
