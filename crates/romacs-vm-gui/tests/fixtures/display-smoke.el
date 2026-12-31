;;; display-smoke.el --- Native editor smoke -*- lexical-binding: t; -*-

(defun display-smoke-fail (failure)
  (write-region (format "%S\n" failure) nil "/dev/stderr")
  (kill-emacs 1))

(defun display-smoke-resized (before deadline)
  (cond
   ((>= (frame-pixel-width) (+ before 160))
    (write-region "pasted, resized\n" nil "display-smoke-result")
    (kill-emacs 0))
   ((< (float-time) deadline)
    (run-at-time 0.05 nil #'display-smoke-resized before deadline))
   (t (display-smoke-fail (list 'resize before (frame-pixel-width))))))

(defconst display-smoke-timeout-errors
  '("clipboard request timed out"
    "The program that owns the selection did not answer")
  "Transient 1 s clipboard deadline errors retried up to the smoke deadline.")

(defun display-smoke-clipboard (round before deadline)
  "Set and read the clipboard at once from ROUND on: a read finds the last text."
  (condition-case failure
      (progn
        (while (< round 20)
          (let ((text (format "Romacs clipboard ✓ %d\r\n" round)))
            (romacs--clipboard-set text)
            (let ((pasted (romacs--clipboard-text)))
              (unless (equal pasted text)
                (error "Clipboard round %d returned %S" round pasted))))
          (setq round (1+ round)))
        (write-region (format "%s\n" before) nil "display-smoke-ready")
        (run-at-time 0.05 nil #'display-smoke-resized before (+ (float-time) 10)))
    (error
     (if (and (member (cadr failure) display-smoke-timeout-errors)
              (< (float-time) deadline))
         (run-at-time 0.05 nil #'display-smoke-clipboard round before deadline)
       (display-smoke-fail failure)))))

(defun display-smoke-run ()
  (condition-case failure
      (let ((before (frame-pixel-width)))
        (unless (and (eq window-system 'pgtk)
                     (equal (pgtk-backend-display-class) (getenv "ROMACS_SMOKE_CLASS"))
                     (equal (terminal-name) (getenv "ROMACS_SMOKE_DISPLAY")))
          (error "Unexpected display %S %S %S" window-system
                 (pgtk-backend-display-class) (terminal-name)))
        (run-at-time 0.05 nil #'display-smoke-clipboard 0 before (+ (float-time) 10)))
    (error (display-smoke-fail failure))))

(run-at-time 0 nil #'display-smoke-run)
