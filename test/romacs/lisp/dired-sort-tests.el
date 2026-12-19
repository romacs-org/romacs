;;; dired-sort-tests.el --- Tests for Dired sort switch matching  -*- lexical-binding: t; -*-

(require 'dired)
(require 'ert)

(defun dired-sort-tests--mode-name (switches)
  "Return `mode-name' produced by `dired-sort-set-mode-line' for SWITCHES."
  (with-temp-buffer
    (setq major-mode 'dired-mode
          dired-actual-switches switches
          dired-switches-in-mode-line nil)
    (dired-sort-set-mode-line)
    mode-name))

(defun dired-sort-tests--with-sorting-switches (sorting-switches fn)
  "Reload `dired' with `dired-ls-sorting-switches' as SORTING-SWITCHES.
Call FN in that dynamic binding."
  (let ((dired-ls-sorting-switches sorting-switches)
        (dired-sort-by-name-regexp nil)
        (dired-sort-by-date-regexp nil))
    (makunbound 'dired-sort-by-name-regexp)
    (makunbound 'dired-sort-by-date-regexp)
    (load "dired" nil t)
    (funcall fn)))

(ert-deftest dired-sort-short-switches-mode-line ()
  (let ((dir (make-temp-file "dired-sort-" t)))
    (unwind-protect
        (dolist (switches '("-l" "-a -l"))
          (let ((buffer (dired-noselect dir switches)))
            (unwind-protect
                (with-current-buffer buffer
                  (should (equal mode-name "Dired by name"))
                  (dired-sort-toggle)
                  (should (equal mode-name "Dired by date"))
                  (dired-sort-toggle)
                  (should (equal dired-actual-switches switches))
                  (should (equal mode-name "Dired by name")))
              (when (buffer-live-p buffer)
                (kill-buffer buffer)))))
      (delete-directory dir t))))

(ert-deftest dired-sort-switch-classification ()
  (dolist (switches '("-l"
                      "-a -l"
                      "-al -h"
                      "-l --group-directories-first"
                      "-l --time-style \"+%Y-%m-%d %H:%M\""
                      "-al"))
    (should (equal (dired-sort-tests--mode-name switches) "Dired by name")))
  (dolist (switches '("-lt" "-l -t" "-t -l" "-alt"))
    (should (equal (dired-sort-tests--mode-name switches) "Dired by date")))
  (dolist (switches '("-alS" "-l -S" "-alX" "-alU" "-altS" "-"))
    (should (equal (dired-sort-tests--mode-name switches)
                   (concat "Dired " switches)))))

(ert-deftest dired-sort-custom-sorting-switches ()
  (let ((orig-regexp dired-sort-by-name-regexp))
    (dired-sort-tests--with-sorting-switches
     "SXUv"
     (lambda ()
       (dolist (switches '("-l" "-a -l" "-al"))
         (should (equal (dired-sort-tests--mode-name switches) "Dired by name")))
       (dolist (switches '("-lv" "-vl" "-alv" "-l -v"))
         (should (equal (dired-sort-tests--mode-name switches)
                        (concat "Dired " switches))))))
    (dired-sort-tests--with-sorting-switches
     "S"
     (lambda ()
       (dolist (switches '("-lU" "-Ul" "-l -U" "-lX" "-alX"))
         (should (equal (dired-sort-tests--mode-name switches) "Dired by name")))
       (dolist (switches '("-lS" "-Sl" "-l -S"))
         (should (equal (dired-sort-tests--mode-name switches)
                        (concat "Dired " switches))))))
    (should (equal dired-sort-by-name-regexp orig-regexp))))

;;; dired-sort-tests.el ends here
