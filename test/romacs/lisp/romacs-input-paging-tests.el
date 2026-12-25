;;; romacs-input-paging-tests.el --- Paging a buffer under its floating input  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
(require 'ert)
(require 'cl-lib)
(require 'romacs-input)

(defun romacs-input-paging-tests--lines-above (window frame)
  "The numbers of WINDOW's lines that are whole above FRAME's top, FRAME over its foot."
  (let* ((rows (/ (- (nth 3 (window-edges window t nil t)) (nth 1 (window-edges window t nil t)) (frame-pixel-height frame))
                  (romacs--line-height window))))
    (save-excursion
      (goto-char (window-start window))
      (cl-loop repeat rows until (eobp) collect (line-number-at-pos) do (forward-line 1)))))

;; Defect: a page kept two lines, and those the input covered were never seen.
(ert-deftest romacs-input-a-reader-pages-past-the-input-without-missing-a-line ()
  (cl-letf (((symbol-function 'romacs-input-active-p) (lambda (&optional _) t))
            ((symbol-function 'romacs-layer-show)
             (lambda (buffer &rest look)
               (let ((over (romacs--create-frame `((parent-frame . ,(selected-frame)) (width . 60) (height . ,(plist-get look :lines))))))
                 (set-window-buffer (frame-root-window over) buffer)
                 over))))
    (let ((romacs-layer-glass nil)
          (frame (romacs--create-frame `((parent-frame . ,(selected-frame)) (width . 60) (height . 24)))))
      (unwind-protect
          (dolist (draft '("" "one\ntwo\nthree\nfour\nfive\nsix"))
            (with-temp-buffer
              (dotimes (i 200) (insert (format "%d\n" (1+ i))))
              (goto-char (point-min))
              (let* ((owner (current-buffer)) (input (generate-new-buffer " *paging input*"))
                     (session (romacs-input-create :owner owner :buffer input :side-inset 0 :top-inset 0 :bottom-inset 0)) (seen nil))
                (unwind-protect
                    (with-selected-frame frame
                      (switch-to-buffer owner)
                      (with-current-buffer input (insert draft))
                      (setq-default next-screen-context-lines 1)
                      (let* ((window (selected-window)) (over (romacs-input-open session window)))
                        (select-frame frame)
                        (select-window window)
                        (dolist (page (list #'scroll-up-command #'scroll-down-command))
                          (setq seen nil)
                          (condition-case nil
                              (while t
                                (setq seen (append (romacs-input-paging-tests--lines-above window over) seen))
                                (funcall page))
                            ((beginning-of-buffer end-of-buffer) nil))
                          (let ((seen (sort (delete-dups seen) #'<)))
                            (should (equal seen (number-sequence 1 (car (last seen)))))
                            (should (> (car (last seen)) 180))))
                        (romacs-input-hide session)
                        (should (= next-screen-context-lines 1))
                        (should-not (local-variable-p 'next-screen-context-lines))))
                  (setq-default next-screen-context-lines 2)
                  (romacs-input-destroy session)
                  (kill-buffer input)))))
        (delete-frame frame)))))

(provide 'romacs-input-paging-tests)
;;; romacs-input-paging-tests.el ends here
