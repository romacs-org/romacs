;;; romacs-bloodshot-film-tests.el --- Film jobs  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'romacs-bloodshot-film)

(defun romacs-bloodshot-film-tests--wait (job)
  (let ((end (+ (float-time) 5)))
    (while (and (eq 'running (plist-get job :status)) (< (float-time) end))
      (accept-process-output nil 0.05))
    (should-not (eq 'running (plist-get job :status)))
    job))

(defun romacs-bloodshot-film-tests--script (path body)
  (with-temp-file path (insert "#!/bin/sh\nset -eu\n" body))
  (set-file-modes path #o700))

(ert-deftest romacs-bloodshot-film-exact-frame ()
  (let* ((dir (make-temp-file "film " t))
         (romacs-bloodshot-program (expand-file-name "bloodshot" dir))
         (png (expand-file-name "still.png" dir))
         (edits '(("lift" . "100ms") ("lift" . "+50ms"))))
    (unwind-protect
        (progn
          ;; Like 0.1.1 this succeeds even for a request past the end.
          (romacs-bloodshot-film-tests--script
           romacs-bloodshot-program
           "[ \"$1 $2 $3 $4 $5 $6\" = 'demo celadon --set lift=100ms --set lift=+50ms' ]
shift 6
case $1 in
  --lint) echo '{\"clean\":false,\"frames\":2,\"findings\":{\"total\":1}}'; exit 1 ;;
  --dump-layout) [ \"$2 $3\" = 'f0 --json' ] && echo '{\"timeline\":{\"total_frames\":2,\"fps\":24}}' ;;
  --still) [ \"$3\" = --at ] && [ \"$5\" = --match-render ] && echo \"$4\" > \"$2\" ;;
esac")
          (should-error (romacs-bloodshot-film-still 'celadon -1 png edits) :type 'user-error)
          (let ((job (romacs-bloodshot-film-still 'celadon 2 png edits)))
            (should (eq 'failed (plist-get (romacs-bloodshot-film-tests--wait job) :status)))
            (should-not (file-exists-p png)))
          (let ((job (romacs-bloodshot-film-still 'celadon 1 png edits)))
            (should (equal png (plist-get (romacs-bloodshot-film-tests--wait job) :result)))
            (should (equal 24 (plist-get job :rate)))
            (should (equal 2 (plist-get job :total-frames)))
            (should (equal "f1\n" (with-temp-buffer (insert-file-contents png) (buffer-string))))))
      (delete-directory dir t))))

(ert-deftest romacs-bloodshot-film-verifier-findings ()
  (let ((film (make-temp-file "film")))
    (unwind-protect
        (progn
          (romacs-bloodshot-film-tests--script
           film "[ \"$*\" = '--lint --json' ] || exit 2
echo '{\"clean\":false,\"frames\":2,\"findings\":{\"total\":1}}'
exit 1")
          (let ((job (romacs-bloodshot-film-tests--wait (romacs-bloodshot-verify film))))
            (should (eq 'done (plist-get job :status)))
            (should (equal '(:clean :false :frames 2 :findings (:total 1))
                           (plist-get job :result))))
          (romacs-bloodshot-film-tests--script film "echo '{\"error\":\"bad input\"}'; exit 1")
          (let ((job (romacs-bloodshot-film-tests--wait (romacs-bloodshot-verify film))))
            (should (eq 'failed (plist-get job :status)))))
      (delete-file film))))

(ert-deftest romacs-bloodshot-film-explicit-build ()
  (let* ((romacs-bloodshot-checkout (make-temp-file "film checkout " t))
         (default-directory (file-name-as-directory romacs-bloodshot-checkout))
         (source (expand-file-name "src/examples/studies/layers/main.blood"))
         (target (expand-file-name "target/layers")))
    (unwind-protect
        (progn
          (make-directory (file-name-directory source) t)
          (make-directory "scripts")
          (make-directory "target")
          (with-temp-file source (insert "namespace bloodshot.layers"))
          (romacs-bloodshot-film-tests--script
           "scripts/bloodshot"
           "[ \"$1\" = build ] && [ \"$2\" = src/examples/studies/layers/main.blood ] || exit 1
cp scripts/film target/layers")
          (romacs-bloodshot-film-tests--script
           "scripts/film" "[ \"$*\" = '--params --json' ] && echo '{\"params\":[]}'")
          (should-error (romacs-bloodshot-params source) :type 'user-error)
          (let ((job (romacs-bloodshot-film-tests--wait (romacs-bloodshot-build source))))
            (should (equal source (plist-get job :source)))
            (should (equal target (plist-get job :result))))
          (with-temp-buffer
            (setq buffer-file-name source)
            (insert "unsaved")
            (should-error (romacs-bloodshot-build source) :type 'user-error)
            (should-error (romacs-bloodshot-params source) :type 'user-error))
          (delete-file "scripts/bloodshot")
          (let ((job (romacs-bloodshot-film-tests--wait (romacs-bloodshot-params source))))
            (should (equal '(:params []) (plist-get job :result))))
          (set-file-times target (seconds-to-time 100))
          (should-error (romacs-bloodshot-params source) :type 'user-error)
          (set-file-times target)
          (with-temp-file "src/examples/studies/layers.blood" (insert "namespace other"))
          (should-error (romacs-bloodshot-params source) :type 'user-error))
      (delete-directory romacs-bloodshot-checkout t))))

(provide 'romacs-bloodshot-film-tests)
;;; romacs-bloodshot-film-tests.el ends here
