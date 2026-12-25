;;; romacs-live-plan-tests.el --- Live update plans from plain values  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-live-plan)

(defun romacs-live-plan-tests--file (path old new &rest more)
  "Survey file PATH, whose forms change from OLD to NEW, with MORE keys."
  (append more (list :path path :old-forms old :forms new :new "new" :build-blob "build")))

(defun romacs-live-plan-tests--session (&rest keys)
  "A session of nothing but KEYS."
  (append keys (list :loaded (let ((table (make-hash-table :test #'equal)))
                               (dolist (file (plist-get keys :files) table) (puthash (plist-get file :path) (list (plist-get file :exact)) table))))))

(defun romacs-live-plan-tests--steps (plan)
  (mapcar (lambda (record) (list (plist-get record :path) (plist-get record :action))) (plist-get plan :records)))

(ert-deftest romacs-live-plan-a-dependent-loads-between-its-macro-and-its-user ()
  ;; b is unchanged and made with a's macro; c is changed and requires b.
  (let ((plan (romacs-live-plan
               (list :files (list (romacs-live-plan-tests--file "c" nil '((require 'b) (provide 'c)))
                                  (romacs-live-plan-tests--file "z" '((defmacro m () 1) (provide 'a)) '((defmacro m () 2) (provide 'a)))))
               (romacs-live-plan-tests--session
                :files '((:path "z" :exact "/z.el" :provides (a))
                              (:path "b" :exact "/b.el" :requires (a) :provides (b))
                              (:path "c" :exact "/c.el" :requires (b) :provides (c))
                              (:path "d" :exact "/d.el" :requires (b) :provides (d)))))))
    (should (equal (romacs-live-plan-tests--steps plan) '(("z" load) ("b" dependent) ("c" load))))))

(ert-deftest romacs-live-plan-a-struct-without-old-text-is-compared-with-the-session ()
  (cl-flet ((refusals (loaded layouts)
              (plist-get (romacs-live-plan
                          (list :files (list (romacs-live-plan-tests--file "a" nil '((cl-defstruct r x z)))))
                          (romacs-live-plan-tests--session :layouts layouts :files (and loaded '((:path "a" :exact "/a.el")))))
                         :refusals)))
    (should (string-match-p "r changes its layout (\\+z -y)" (car (refusals t '((r x y))))))
    (should-not (refusals t '((r x z))))
    (should-not (refusals t nil))
    (should-not (refusals nil '((r x y))))))

(provide 'romacs-live-plan-tests)
;;; romacs-live-plan-tests.el ends here
