;;; spell-typing.el --- scaling probe  -*- lexical-binding: t -*-

(defvar-local scaling--spell-polls nil)

(defun scaling--spell-render-settled-p ()
  "Whether a display pass since the mark landed had no paint in flight."
  ;; A mark can land while the edit is still drawing.  Even after the
  ;; mark is submitted, typing again before it retires can coalesce the
  ;; next edit with its check.  The host polls every in-flight paint on
  ;; each pass (roots::retire_selected).  Wait for a pass without a poll.
  (let ((polls (caddr (assq 'sender.render_poll (romacs--host-calls)))))
    (unless polls (error "Missing render poll count"))
    (if (eql polls scaling--spell-polls)
        t
      (setq scaling--spell-polls polls)
      (romacs--redisplay-since-mark t)
      nil)))

;; Type a word and a space in the middle of a buffer full of marks.
;; Work should follow the edit and the window.  At some sixty bytes per
;; line, reading the buffer would grow by more than the slope allows.
(scaling-probe spell-typing :gui t :n 2000 :k 10 :steps 20 :slope 10
  :setup (let* ((dir (make-temp-file "scaling-spell" t))
                (aff (expand-file-name "tt.aff" dir)))
           (with-temp-file aff (insert "SET UTF-8\n"))
           (with-temp-file (expand-file-name "tt.dic" dir)
             (insert "4\nline\nof\nsome\nprose\n"))
           (setq-default ispell-hunspell-dict-paths-alist (list (list "tt" aff))
                         ispell-dictionary "tt"
                         ispell-personal-dictionary (expand-file-name "personal" dir))
           (with-current-buffer (switch-to-buffer (scaling--lines-buffer "scaling-spell" n))
             (text-mode)
             (flyspell-mode 1)
             (unless (romacs-spell-languages) (error "Spell checking is off"))
             (goto-char (/ (point-max) 2))
             (beginning-of-line)
             (recenter)
             (current-buffer)))
  :setup-ready (with-current-buffer "scaling-spell"
                 (and (romacs-spell-errors (line-beginning-position) (line-end-position))
                      (scaling--spell-render-settled-p)))
  :ready (with-current-buffer "scaling-spell"
           (let ((beg (- (point) 5)) (end (1- (point))))
             (when (and (equal (romacs-spell-errors beg end) (list (cons beg end)))
                        (scaling--spell-render-settled-p))
               (unless (and (eq (window-buffer) (current-buffer))
                            (<= (window-start) beg end (window-end))
                            (equal (buffer-substring-no-properties beg (point)) "typo "))
                 (error "Expected visible typo at %d..%d" beg end))
               (let ((frames (alist-get 'frames-submitted (romacs--display-stats))))
                 (unless (= frames 2)
                   (error "Expected edit and mark, got %d frames" frames)))
               t)))
  :body (with-current-buffer it
          (setq scaling--spell-polls nil)
          (romacs--display-stats t)
          (dolist (c (append "typo " nil))
            (let ((last-command-event c) (this-command 'self-insert-command))
              (call-interactively #'self-insert-command)
              (run-hooks 'post-command-hook)))))
