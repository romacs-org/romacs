;;; romacs-media-tests.el --- Media file visits and playback  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'romacs-media)

(ert-deftest romacs-media-file-visit ()
  (let ((file (make-temp-file "romacs-media" nil ".MKV" "original bytes"))
        opened buffer)
    (unwind-protect
        (cl-letf (((symbol-function 'display-graphic-p) #'always)
                  ((symbol-function 'romacs-media-client-open)
                   (lambda (path ready status _error)
                     (push path opened)
                     (funcall ready 17)
                     (funcall status '((width . 1280) (height . 720) (time . 23))))))
          (let ((find-file-viewer-functions '(romacs-media-visit)))
            (setq buffer (find-file-noselect file))
            (should (eq buffer (find-file-noselect file)))
            (should (equal opened (list file))))
          (with-current-buffer buffer
            (should (derived-mode-p 'romacs-surface-view-mode))
            (should (equal (buffer-string) " "))
            (should (equal (seq-take (get-text-property 1 'display) 5) '(surface :id 17 :fit contain)))
            (should-not (buffer-modified-p))
            (should-error (run-hook-with-args-until-success 'write-contents-functions) :type 'user-error)
            (revert-buffer nil t)
            (should (equal opened (list file file)))
            (should-not (buffer-modified-p)))
          (with-temp-buffer
            (insert-file-contents-literally file)
            (should (equal (buffer-string) "original bytes"))))
      (when (buffer-live-p buffer) (kill-buffer buffer))
      (delete-file file))))

(ert-deftest romacs-media-status-does-not-rewrite-the-video ()
  (with-temp-buffer
    (romacs-media-mode)
    (romacs-media--ready 13)
    (romacs-media--status '((width . 320)))
    (let ((tick (buffer-modified-tick)))
      (romacs-media--status '((width . 320) (time . 133.6) (pause . t) (duration . 365)))
      (should (equal (buffer-modified-tick) tick))
      (should (string-match-p "Paused  2:13 / 6:05" romacs-media--header)))
    (romacs-media--failed "Playback failed")
    (should (equal (buffer-string) "Playback failed"))
    (should-not (get-text-property 1 'display))))

(ert-deftest romacs-media-resize ()
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (romacs-media-mode)
      (romacs-media--ready 13)
      (romacs-media--status '((width . 320)))
      (cl-letf (((symbol-function 'window-body-width) (lambda (_window _pixels) 77))
                ((symbol-function 'window-body-height) (lambda (_window _pixels) 33)))
        (romacs-media--resize (selected-window))
        (should (equal (get-text-property 1 'display)
                       '(surface :id 13 :fit contain :width 77 :height 33)))))))

(ert-deftest romacs-media-audio-and-keys ()
  (with-temp-buffer
    (romacs-media-mode)
    (setq romacs-media--source "/tmp/music.ogg")
    (romacs-media--ready 17)
    (romacs-media--status '((audio . "1") (volume . 90)))
    (should (equal (buffer-string) "music.ogg"))
    (should (string-match-p "90%" romacs-media--header))
    (should (eq (key-binding (kbd "f")) #'romacs-surface-view-toggle-fullscreen))
    (cl-letf (((symbol-function 'romacs-media-client-command) #'list))
      (should (equal (funcall (key-binding (kbd "SPC"))) '("cycle" "pause")))
      (should (equal (funcall (key-binding (kbd "<left>"))) '("seek" "-5" "relative"))))))

(ert-deftest romacs-media-visit-opt-out ()
  (let ((file (make-temp-file "romacs-media" nil ".mp4"))
        (romacs-media-extensions nil))
    (unwind-protect
        (should-not (romacs-media-visit file))
      (delete-file file))))

(provide 'romacs-media-tests)
;;; romacs-media-tests.el ends here
