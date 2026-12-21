;;; romacs-startup-visits-tests.el --- The GUI visit registry -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>
(require 'ert)

(defvar romacs-gui-visits)
(unless (fboundp 'romacs-gui-live-visits)
  (load "romacs-startup" nil t))

(defun romacs-startup-visits-tests--registry (n)
  "Return N fresh buffers, every odd one killed."
  (let ((buffers nil) (k 0))
    (dotimes (i n) (push (generate-new-buffer (format " visits-%d" i)) buffers))
    (setq buffers (nreverse buffers))
    (dolist (buffer buffers)
      (when (= (% k 2) 1) (kill-buffer buffer))
      (setq k (1+ k)))
    buffers))

(ert-deftest romacs-startup-live-visits-keeps-live-buffers-in-order ()
  ;; The same live buffer objects in registry order, in a fresh list: a
  ;; caller still holding the old registry sees it unchanged.
  (let* ((buffers (romacs-startup-visits-tests--registry 6))
         (old (copy-sequence buffers))
         (romacs-gui-visits old))
    (unwind-protect
        (progn
          (romacs-gui-live-visits)
          (should (equal romacs-gui-visits
                         (list (nth 0 buffers) (nth 2 buffers) (nth 4 buffers))))
          (should (eq (car romacs-gui-visits) (nth 0 buffers)))
          (should (equal old buffers))
          (should-not (eq romacs-gui-visits old)))
      (mapc #'kill-buffer buffers))))

(ert-deftest romacs-startup-live-visits-handles-empty-and-all-dead ()
  (let ((romacs-gui-visits nil))
    (should-not (romacs-gui-live-visits))
    (should-not romacs-gui-visits))
  (let* ((buffer (generate-new-buffer " visits-dead"))
         (romacs-gui-visits (list buffer)))
    (kill-buffer buffer)
    (romacs-gui-live-visits)
    (should-not romacs-gui-visits)))

(ert-deftest romacs-startup-live-visits-allocates-linearly ()
  ;; Pruning conses one cell per live buffer, not a copy per buffer.
  (let* ((n 2000)
         (buffers (romacs-startup-visits-tests--registry n))
         (romacs-gui-visits (copy-sequence buffers)))
    (unwind-protect
        (let ((before (car (memory-use-counts))))
          (romacs-gui-live-visits)
          (should (= (length romacs-gui-visits) (/ n 2)))
          (should (< (- (car (memory-use-counts)) before) (* 2 n))))
      (mapc #'kill-buffer buffers))))

;;; romacs-startup-visits-tests.el ends here
