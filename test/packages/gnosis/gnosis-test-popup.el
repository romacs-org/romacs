;;; gnosis-test-popup.el --- Popup command compatibility tests -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:

;; Exercise real popup rendering and public bindings, including source-loaded
;; declarations whose anonymous commands can lose their help descriptions.

;;; Code:

(require 'ert)
(require 'gnosis-dashboard)
(require 'gnosis-review)
(require 'gnosis-test-helpers)

(defmacro gnosis-test-popup-with-buffer (&rest body)
  "Run BODY in an owned buffer and clean up its popup and windows."
  (declare (indent 0) (debug t))
  `(save-window-excursion
     (let* ((buffer (generate-new-buffer " *Gnosis popup test*"))
            (gnosis-dashboard-buffer-name (buffer-name buffer))
            (gnosis-dashboard--history nil)
            (keymap-popup--buffer-name " *Gnosis popup help test*")
            (keymap-popup-persistent nil)
            (keymap-popup-backend #'keymap-popup-backend-side-window))
       (unwind-protect
           (progn
             (switch-to-buffer buffer)
             (gnosis-dashboard-mode)
             ,@body)
         (keymap-popup-dismiss)
         (when (buffer-live-p buffer) (kill-buffer buffer))))))

(defun gnosis-test-popup--key (key)
  "Execute KEY through the command loop, allowing normal C-g cancellation."
  (if (equal key "C-g")
      (condition-case nil
          (execute-kbd-macro (kbd key))
        (quit nil))
    (execute-kbd-macro (kbd key))))

(defun gnosis-test-popup--nodes ()
  "Create stored rows and open their owned nodes collection."
  (gnosis--insert-into
   'nodes '(["a" "a.org" "Alpha" 0 nil "0" "a"]
            ["b" "b.org" "Beta" 0 nil "0" "b"]
            ["c" "c.org" "Charlie" 0 nil "0" "c"]))
  (gnosis--insert-into 'node-links '(["a" "b"] ["a" "c"] ["c" "b"]))
  (dolist (node '("c" "c" "a"))
    (gnosis--insert-into
     'thema-links
     (list (vector (gnosis-test--add-basic-thema "Question" "Answer") node))))
  (gnosis-dashboard-output-nodes))

(ert-deftest gnosis-test-popup-review-selection-dispatch ()
  "Review keys defer prompts and collection until the review loop calls them."
  (gnosis-test-popup-with-buffer
    (pcase-dolist (`(,key ,selection)
                  '(("d" due) ("t" due-tags) ("o" overdue)
                    ("w" without-overdue) ("T" tags)))
      (let (collector collected prompted)
        (cl-letf (((symbol-function 'gnosis-review-loop)
                   (lambda (fn) (setq collector fn)))
                  ((symbol-function 'gnosis-review--read-selection)
                   (lambda (kind) (setq prompted kind) (list kind "tag")))
                  ((symbol-function 'gnosis-review--selection-ids)
                   (lambda (spec) (setq collected spec) '(42))))
          (keymap-popup gnosis-review-map)
          (gnosis-test-popup--key key)
          (should-not prompted)
          (should-not collected)
          (should (equal (funcall collector) '(42)))
          (if (memq selection '(due-tags tags))
              (progn (should (eq prompted selection))
                     (should (equal collected (list selection "tag"))))
            (should-not prompted)
            (should (equal collected (list selection)))))))))

(provide 'gnosis-test-popup)
;;; gnosis-test-popup.el ends here
