;;; romacs-input-paging-tests.el --- A floating input over the page it belongs to  -*- lexical-binding: t; -*-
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
                        (should (window-parameter window 'romacs-covered-lines))
                        (romacs-input-hide session)
                        (should-not (window-parameter window 'romacs-covered-lines))))
                  (setq-default next-screen-context-lines 2)
                  (romacs-input-destroy session)
                  (kill-buffer input)))))
        (delete-frame frame)))))

;; Defects: every window on the page paged and ended as if the input were
;; over it, and one whose buffer changed under a pill went on doing so.
(ert-deftest romacs-input-covers-the-window-it-is-over-while-it-is-there ()
  (let* ((romacs-layer-glass nil) (told nil) (over nil)
         (frame (romacs--create-frame `((parent-frame . ,(selected-frame)) (width . 60) (height . 60))))
         (owner (generate-new-buffer " *covered*")) (input (generate-new-buffer " *covering*"))
         (session (romacs-input-create :owner owner :buffer input :pill-fn (lambda () "Draft")
                                       :side-inset 0 :top-inset 0 :bottom-inset 0
                                       :cover-fn (lambda (window pixels) (setq told (list window pixels))))))
    (cl-letf (((symbol-function 'romacs-input-active-p) (lambda (&optional _) t))
              ((symbol-function 'romacs-layer-show)
               (lambda (buffer &rest look)
                 (setq over (romacs--create-frame `((parent-frame . ,frame) (width . 60) (height . ,(plist-get look :lines)))))
                 (set-window-buffer (frame-root-window over) buffer)
                 (make-frame-visible over)
                 over)))
      (unwind-protect
          (with-selected-frame frame
            (switch-to-buffer owner)
            (let* ((one (selected-window)) (two (split-window)))
              (cl-flet ((covered () (mapcar (lambda (w) (and (window-parameter w 'romacs-covered-lines) t)) (list one two))))
                (dolist (at (list one two))
                  (romacs-input-open session at)
                  (should (equal (covered) (list (eq at one) (eq at two))))
                  (should (and (eq (car told) at) (> (cadr told) 0))))
                (select-window one)
                (romacs-input-hide session)
                (should (romacs-input-pill-visible-p session))
                (should (equal (covered) '(nil t)))
                (dolist (w (list one two)) (set-window-buffer w (get-buffer-create "*scratch*")))
                (romacs-input--follow)
                (should-not (romacs-input-pill-visible-p session))
                (should (equal (covered) '(nil nil)))
                (should (equal told '(nil 0))))))
        (romacs-input-destroy session)
        (delete-frame frame)
        (mapc #'kill-buffer (list owner input))))))

;; Defect: whole columns only, so the input ended up to a column short of the cards above it.
(ert-deftest romacs-input-is-as-wide-as-its-page ()
  (let* ((placed nil) (romacs-layer-glass nil)
         (frame (romacs--create-frame `((parent-frame . ,(selected-frame)) (width . 60) (height . 24))))
         (window (frame-root-window frame))
         (input (generate-new-buffer " *wide input*"))
         (session (romacs-input-create :owner (current-buffer) :buffer input :side-inset 0 :top-inset 0 :bottom-inset 0)))
    (cl-letf (((symbol-function 'romacs-input-active-p) (lambda (&optional _) t))
              ((symbol-function 'romacs-input-window-for) (lambda (&rest _) window))
              ((symbol-function 'frame-char-width) (lambda (&optional _) 7))
              ((symbol-function 'romacs-layer-show)
               (lambda (_ &rest look)
                 (setq placed (romacs-layer--placement (plist-get look :position) (plist-get look :columns)
                                                       (plist-get look :lines) 1 (plist-get look :root)))
                 nil)))
      (unwind-protect
          (pcase-let ((`(,left ,_ ,right ,_) (window-edges window t nil t)))
            (should-not (zerop (% (- right left 2) 7)))
            (romacs-input-fit session window t)
            (should (= (nth 0 placed) left))
            (should (= (+ left (nth 2 placed) 2) right)))
        (romacs-input-destroy session)
        (kill-buffer input)
        (delete-frame frame)))))

(provide 'romacs-input-paging-tests)
;;; romacs-input-paging-tests.el ends here
