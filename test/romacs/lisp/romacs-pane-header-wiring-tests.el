;;; romacs-pane-header-wiring-tests.el --- Pane headers: config and wiring -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'romacs-chrome)
(require 'romacs-icons)
(require 'romacs-pane-header)

;; A segment's variable is made when the segment is configured.
(defvar romacs-pane-header--seg-search)
(defvar romacs-pane-header--seg-probe)
(defvar romacs-pane-header--seg-gprobe)

(defmacro romacs-pane-header-test--with-mode (&rest body)
  "Run BODY with `romacs-pane-header-mode' on, then turn it off."
  (declare (indent 0))
  `(unwind-protect (progn (romacs-pane-header-mode 1) ,@body)
     (romacs-pane-header-mode -1)))

(ert-deftest romacs-pane-header-installs-over-gnu-and-restores-it ()
  (let ((gnu (default-value 'mode-line-format)))
    (should (eq gnu romacs-pane-header--gnu-mode-line))
    (romacs-pane-header-test--with-mode
      (should (eq (default-value 'mode-line-format) romacs-pane-header-mode-line-format)))
    (should (eq (default-value 'mode-line-format) gnu))))

(ert-deftest romacs-pane-header-keeps-a-format-it-did-not-install ()
  (let ((gnu (default-value 'mode-line-format))
        (package (list "package" "%b")))
    (unwind-protect
        (romacs-pane-header-test--with-mode
          (setq-default mode-line-format package)
          (romacs-pane-header-mode -1)
          (should (eq (default-value 'mode-line-format) package))
          (romacs-pane-header-mode 1)
          (should (eq (default-value 'mode-line-format) package)))
      (setq-default mode-line-format gnu))))

(ert-deftest romacs-pane-header-stays-under-classic-chrome ()
  (let ((gnu (default-value 'mode-line-format)))
    (unwind-protect
        (progn
          (romacs-pane-header-mode 1)
          (romacs-classic-chrome 1)
          (should romacs-pane-header-mode)
          (should (eq (default-value 'mode-line-format) romacs-pane-header-mode-line-format))
          (romacs-classic-chrome -1)
          (should (eq (default-value 'mode-line-format) romacs-pane-header-mode-line-format)))
      (romacs-classic-chrome -1)
      (romacs-pane-header-mode -1)
      (setq-default mode-line-format gnu))))

(ert-deftest romacs-pane-header-leaves-a-buffers-own-format ()
  (with-temp-buffer
    (setq-local mode-line-format '("own"))
    (romacs-pane-header-test--with-mode
      (should (equal mode-line-format '("own"))))
    (should (equal mode-line-format '("own")))))

(ert-deftest romacs-pane-header-counts-search-matches-when-isearch-publishes ()
  (romacs-pane-header-test--with-mode
    (with-temp-buffer
      (let ((isearch-mode t) (isearch-lazy-count-current nil) (isearch-lazy-count-total nil))
        (run-hooks 'lazy-count-update-hook)
        (should-not romacs-pane-header--seg-search)
        (setq isearch-lazy-count-current 0 isearch-lazy-count-total 0)
        (run-hooks 'lazy-count-update-hook)
        (should-not romacs-pane-header--seg-search)
        (setq isearch-lazy-count-current 3 isearch-lazy-count-total 12)
        (run-hooks 'lazy-count-update-hook)
        (should (string-suffix-p " 3/12" (substring-no-properties romacs-pane-header--seg-search))))
      (let ((isearch-mode nil))
        (run-hooks 'isearch-mode-end-hook)
        (should-not romacs-pane-header--seg-search)))))

(defvar romacs-pane-header-test--computed 0)
(defvar romacs-pane-header-test-hook nil)
(defvar romacs-pane-header-test-var "a")

(ert-deftest romacs-pane-header-wires-function-on-hooks-and-vars ()
  (let ((saved romacs-pane-header-segments))
    (unwind-protect
        (romacs-pane-header-test--with-mode
          (with-temp-buffer
            (setq romacs-pane-header-test--computed 0 romacs-pane-header-test-var "a")
            (setopt romacs-pane-header-segments
                    (append saved `((probe :function ,(lambda ()
                                                        (setq romacs-pane-header-test--computed (1+ romacs-pane-header-test--computed))
                                                        (format "p:%s" romacs-pane-header-test-var))
                                           :on (romacs-pane-header-test-hook romacs-pane-header-test-var)))))
            (should (equal romacs-pane-header--seg-probe "p:a"))
            (let ((before romacs-pane-header-test--computed))
              (run-hooks 'romacs-pane-header-test-hook)
              (should (= romacs-pane-header-test--computed (1+ before))))
            (setq romacs-pane-header-test-var "b")
            (should (equal romacs-pane-header--seg-probe "p:b"))))
      (setopt romacs-pane-header-segments saved))))

(ert-deftest romacs-pane-header-computes-global-function-segment-once ()
  (let ((saved romacs-pane-header-segments)
        (buffers (list (generate-new-buffer "a") (generate-new-buffer "b"))))
    (unwind-protect
        (romacs-pane-header-test--with-mode
          (setq romacs-pane-header-test--computed 0)
          (setopt romacs-pane-header-segments
                  (append saved `((gprobe :function ,(lambda ()
                                                       (setq romacs-pane-header-test--computed (1+ romacs-pane-header-test--computed))
                                                       "G")
                                          :local nil))))
          (should (= romacs-pane-header-test--computed 1))
          (should (equal romacs-pane-header--seg-gprobe "G")))
      (setopt romacs-pane-header-segments saved)
      (mapc #'kill-buffer buffers))))

(ert-deftest romacs-icons-fall-back-without-their-font ()
  (let ((romacs-icons--font nil))
    (should (equal (romacs-icon 'modified) "●"))
    (should-not (romacs-icon 'lisp))
    (let ((romacs-icons-ascii t))
      (should (equal (romacs-icon 'modified) "*"))))
  (let ((romacs-icons--font t))
    (should (equal (romacs-icon 'modified) (string (romacs-icons-glyph "nf-md-content_save_edit"))))
    (should (equal (get-text-property 0 'face (romacs-icon 'error 'error)) '(error romacs-icon)))
    (with-temp-buffer
      (emacs-lisp-mode)
      (romacs-pane-header--refresh-mode-icon)
      (should (string-prefix-p (string (romacs-icons-glyph "nf-custom-emacs") ?\s) romacs-pane-header--mode-icon)))
    ;; A view no icon names shows Romacs's R, a file its own icon as in lists.
    (with-temp-buffer
      (special-mode)
      (romacs-pane-header--refresh-mode-icon)
      (should (string-prefix-p (string #xFE038 ?\s) romacs-pane-header--mode-icon))
      (setq buffer-file-name "/tmp/main.rs")
      (romacs-pane-header--refresh-mode-icon)
      (setq buffer-file-name nil)
      (should (string-prefix-p (string (romacs-icons-glyph "nf-dev-rust") ?\s) romacs-pane-header--mode-icon)))))

(ert-deftest romacs-pane-header-icon-follows-the-files-name ()
  (let ((romacs-icons--font t) (dir (make-temp-file "romacs-header-" t)))
    (unwind-protect
        (romacs-pane-header-test--with-mode
          (with-temp-buffer
            (text-mode)
            (set-visited-file-name (expand-file-name "note.txt" dir) t)
            (let ((before romacs-pane-header--mode-icon))
              (set-visited-file-name (expand-file-name "README.txt" dir) t)
              (should-not (equal romacs-pane-header--mode-icon before))
              (should (equal romacs-pane-header--mode-icon (concat (romacs-icons-for-file "README.txt") " "))))
            (set-buffer-modified-p nil)))
      (delete-directory dir t))))

(ert-deftest romacs-pane-header-refreshes-diagnostics-on-icon-change ()
  (let ((before romacs-icons-ascii))
    (unwind-protect
        (with-temp-buffer
          (setopt romacs-icons-ascii nil)
          (cl-letf (((symbol-function 'romacs-problems-counts) (lambda () '(1 0 0))))
            (romacs-pane-header-test--with-mode
              (setopt romacs-icons-ascii t)
              (should (string-match-p "!" (romacs-pane-header--diagnostics)))
              (should (equal (symbol-value 'romacs-pane-header--seg-diagnostics)
                             (romacs-pane-header--diagnostics))))))
      (setopt romacs-icons-ascii before))))

;;; romacs-pane-header-wiring-tests.el ends here
