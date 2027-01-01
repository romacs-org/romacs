;;; romacs-complete-count-tests.el --- The count beside the input  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; The count keeps to the right edge in any font, and gives way to the input.

;;; Code:

(require 'ert)
(require 'romacs-complete)

(ert-deftest romacs-complete-prompt-clears-the-library-icon ()
  (with-temp-buffer
    (insert "Library: ")
    (let ((romacs-complete--count-ov (make-overlay 1 1))
          (romacs-complete--metadata '(metadata (category . library-item)))
          (romacs-icons-mode t)
          (romacs-icons-surfaces '(completion)))
      (romacs-complete--display-count)
      (should (equal (overlay-get romacs-complete--count-ov 'before-string)
                     (concat " " (romacs-icons-cell nil 'completion)))))))

(ert-deftest romacs-complete-icon-stays-inside-the-band ()
  (with-temp-buffer
    (let ((romacs-complete--count-ov (make-overlay 1 1))
          (romacs-complete--metadata '(metadata (category . file)))
          (romacs-complete--total 2) (romacs-complete--candidates ["menus/" "tools/"])
          (romacs-complete-count 2) (romacs-icons--font t) (romacs-icons-ascii nil)
          (romacs-icons-source 'romacs) (romacs-icons-surfaces '(completion)))
      (dolist (romacs-complete--preview-limit '(18 nil))
        (dolist (romacs-icons-mode '(t nil))
          (romacs-complete--display-count)
          (dolist (romacs-complete--index '(0 1))
            (let* ((line (car (romacs-complete--panel-lines 40)))
                   (prompt (overlay-get romacs-complete--count-ov 'before-string)))
              ;; The layer samples the first character to paint its band.
              (should (eq (eq (get-text-property 0 'face line) 'romacs-complete-current)
                          (zerop romacs-complete--index)))
              (should (string-prefix-p (if romacs-icons-mode " " "menus/") line))
              (should (= (length prompt) (string-search "menus/" line))))))))))

(ert-deftest romacs-complete-count-keeps-the-pixel-remainder ()
  (with-temp-buffer
    (insert "Pick: 🙂")
    (let ((romacs-complete--count-ov (make-overlay 1 1)))
      (cl-letf (((symbol-function 'frame-char-width) (lambda (&rest _) 10))
                ((symbol-function 'window-body-width) (lambda (&rest _) 600))
                ((symbol-function 'string-pixel-width)
                 (lambda (text &optional _) (+ (* 10 (length text)) 14))))
        (romacs-complete--display-count)
        (let ((suffix (overlay-get romacs-complete--count-ov 'after-string)))
          (should (get-text-property 0 'cursor suffix))
          (should (equal '(space :align-to (- right (34))) (get-text-property 1 'display suffix))))))))

(ert-deftest romacs-complete-count-keeps-joined-emoji-on-one-row ()
  (with-temp-buffer
    (insert "Free: 👩‍💻")
    (let ((romacs-complete--count-ov (make-overlay 1 1)))
      (romacs-complete--display-count)
      (let ((line (concat (buffer-string) (overlay-get romacs-complete--count-ov 'after-string))))
        (should (< (apply #'+ (mapcar #'char-width line)) (window-width (minibuffer-window))))))))

(ert-deftest romacs-complete-count-fits-a-styled-prompt-and-zoomed-input ()
  (with-temp-buffer
    (insert (propertize "Pick" 'face '(:height 1.5)) ": a")
    (let ((romacs-complete--count-ov (make-overlay 1 1))
          (measure (lambda (text &optional buffer)
                     (* (if (and buffer (buffer-local-value 'face-remapping-alist buffer)) 2 1)
                        (+ (length text) (if (get-text-property 0 'face text) 2 0))))))
      (cl-letf (((symbol-function 'window-body-width) (lambda (&rest _) 81))
                ((symbol-function 'default-font-width) (lambda () 2))
                ((symbol-function 'string-pixel-width) measure))
        (dolist (zoom '(((default (:height 2.0) default)) nil))
          (setq-local face-remapping-alist zoom)
          (romacs-complete--display-count)
          (let ((suffix (overlay-get romacs-complete--count-ov 'after-string)))
            (should (equal (get-text-property 1 'display suffix)
                           `(space :align-to (- right (,(if zoom 8 4))))))))))))

(ert-deftest romacs-complete-count-yields-to-a-message-between-keys ()
  (let ((on romacs-complete-mode) (executing-kbd-macro t) (unread-command-events (list 'f7 ?\C-g))
        (romacs-complete-map (copy-keymap romacs-complete-map)) before during after)
    (define-key romacs-complete-map [f7]
      (lambda () (interactive)
        (romacs-complete--update)
        (romacs-complete--display-count)
        (setq before (overlay-get romacs-complete--count-ov 'after-string))
        (minibuffer-message "Match required")
        (setq during (overlay-get romacs-complete--count-ov 'after-string))
        (romacs-complete--display-count)
        (setq during (or during (overlay-get romacs-complete--count-ov 'after-string)))
        (minibuffer--delete-message-overlay)
        (setq after (overlay-get romacs-complete--count-ov 'after-string))))
    (unwind-protect
        (cl-letf (((symbol-function 'frame-creation-function) #'romacs--create-frame))
          (romacs-complete-mode 1)
          (condition-case nil (completing-read "Name: " '("one" "two") nil t) (quit nil))
          (should before)
          (should-not during)
          (should (equal before after)))
      (unless on (romacs-complete-mode -1)))))

(provide 'romacs-complete-count-tests)
;;; romacs-complete-count-tests.el ends here
