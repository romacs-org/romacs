;;; display-tall-images.el --- Visible work while editing around images -*- lexical-binding: t -*-

;; Both sizes fill the window. Converting a screenful of hard lines
;; instead would visit many more images at the larger size.
(scaling-probe display-tall-images :gui t :n 10 :k 8 :steps 12 :work-only t :budget 0.1
  :setup (let ((buffer (switch-to-buffer (get-buffer-create "scaling-tall-images")))
               (image '(image :type svg :data "<svg xmlns='http://www.w3.org/2000/svg' width='40' height='240'><rect width='40' height='240'/></svg>")))
           (erase-buffer)
           (setq-local truncate-lines nil)
           (dotimes (_ n)
             (dotimes (_ 8) (insert (propertize "cover" 'display image) " "))
             (insert "\n"))
           (goto-char 1)
           (set-window-start nil 1)
           buffer)
  :body (with-current-buffer it
          (romacs--display-stats t)
          (insert "x"))
  :ready (with-current-buffer (window-buffer)
           (let ((bytes (alist-get 'window-text-bytes (romacs--display-stats))))
             (unless (and (< (window-end) (point-max)) (> bytes 0))
               (error "Image buffer end %s maximum %s converted %s bytes"
                      (window-end) (point-max) bytes)))
           t))
