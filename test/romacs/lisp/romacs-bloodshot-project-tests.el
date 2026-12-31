;;; romacs-bloodshot-project-tests.el --- Bloodshot project contracts  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'ert-x)
(require 'romacs-bloodshot-project)

(ert-deftest romacs-bloodshot-project-source-canvas ()
  ;; A phone video can have landscape coded dimensions and portrait display.
  (let ((probe '(:sources [(:video t :width 1920 :height 1080 :rotation 90
                            :display_size [1080 1920] :rate "30000/1001")])))
    (should (equal (romacs-bloodshot-project--init probe '("a.mp4" "b.mp4"))
                   '("init" "a.mp4" "b.mp4" "--size" "1080x1920" "--rate" "30000/1001"))))
  (should-error (romacs-bloodshot-project--init '(:sources [(:video :false)]) '("a.wav"))
                :type 'user-error))

(ert-deftest romacs-bloodshot-project-ops-array ()
  ;; An object wrapper fails on 0.1.1.  Preserve order and explicit false.
  (let* ((ops '((:op "trim" :id "π" :start 12 :end 36 :ripple :false)
                (:op "remove" :id "clip2")))
         (input (romacs-bloodshot-project--ops ops)))
    (should (equal (json-parse-string input :object-type 'plist :false-object :false)
                   (vconcat ops)))))

(ert-deftest romacs-bloodshot-project-exact-interval ()
  (romacs-bloodshot-project--check-range '(:range [2 6] :frames 4) 2 6)
  (should-error (romacs-bloodshot-project--check-range '(:range [2 5] :frames 3) 2 6))
  (should-error (romacs-bloodshot-project--check-range '(:range [1 2] :frames 1) 2 3))
  (should-error (romacs-bloodshot-project--check-range '(:range [2 6] :frames 3) 2 6)))

(ert-deftest romacs-bloodshot-project-rejects-wrong-still ()
  (ert-with-temp-directory dir
    (let ((romacs-bloodshot-program (expand-file-name "bloodshot" dir))
          (project (expand-file-name "cut.json" dir))
          (output (expand-file-name "still.png" dir)))
      (with-temp-file project (insert "f2\n"))
      ;; Always return frame 3, even when asked for frame 2.
      (with-temp-file romacs-bloodshot-program
        (insert "#!" (executable-find "sh") "\n"
                "test \"$1 $2 $4 $6\" = 'project still --at -o' || exit 1\n"
                "read expected < \"$3\" && test \"$5\" = \"$expected\" || exit 1\n"
                "echo picture > \"$7\" || exit 1\n"
                "echo '{\"ok\":true,\"range\":[3,4],\"frames\":1,\"rate\":\"30000/1001\"}'\n"))
      (set-file-modes romacs-bloodshot-program #o700)
      (let ((job (romacs-bloodshot-still project 2 output)))
        (with-timeout (10 (error "Still export timed out"))
          (while (eq (plist-get job :status) 'running)
            (accept-process-output nil 0.05)))
        (should-not (file-exists-p output))
        (should (eq (plist-get job :status) 'failed))
        (should (string-match-p "range" (plist-get job :error))))
      (with-temp-file project (insert "f3\n"))
      (let* (rate
             (job (romacs-bloodshot-still
                   project 3 output (lambda (done) (setq rate (plist-get done :rate))))))
        (with-timeout (10 (error "Still export timed out"))
          (while (eq (plist-get job :status) 'running)
            (accept-process-output nil 0.05)))
        (should (equal output (plist-get job :result)))
        (should (equal "30000/1001" rate))
        (should (equal rate (plist-get job :rate)))))))

(provide 'romacs-bloodshot-project-tests)
;;; romacs-bloodshot-project-tests.el ends here
