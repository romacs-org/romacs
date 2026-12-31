;;; romacs-browser-hint-tests.el --- Hint labels, keys and colours  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Hint labels, keys and colours read from real faces.  The
;; overlay itself is tested on CEF in romacs-browser-mode-tests.el.

;;; Code:

(require 'ert)
(require 'romacs-browser-hint)

;;;; Hint labels and input

(ert-deftest romacs-browser-hint-labels-are-prefix-free ()
  "Labels are as many as asked, distinct, of one length, the shortest
that fits, so none is a prefix of another."
  (dolist (count '(0 1 9 10 81 82 700))
    (let ((labels (romacs-browser-hint-labels count "asdfghjkl")))
      (should (= (length labels) count))
      (should (= (length (delete-dups (copy-sequence labels))) count))
      (should (<= (length (delete-dups (mapcar #'length labels))) 1))
      (when labels
        (should (= (length (car labels)) (cond ((<= count 9) 1) ((<= count 81) 2) (t 3)))))))
  (should (equal (romacs-browser-hint-labels 3 "ab") '("aa" "ab" "ba")))
  (should (equal (romacs-browser-hint-labels 3 "aab") '("aa" "ab" "ba")))
  (should (equal (romacs-browser-hint-labels 1 "a") '("a")))
  (should-error (romacs-browser-hint-labels 2 "aa") :type 'user-error)
  (should-error (romacs-browser-hint-labels 1 "") :type 'user-error))

(ert-deftest romacs-browser-hint-step-reads-keys ()
  "A hint character extends the typed text, DEL drops one, C-g and ESC
cancel, and other keys change nothing."
  (should (equal (romacs-browser--hint-step "a" ?s "asdf") "as"))
  (should (equal (romacs-browser--hint-step "as" 127 "asdf") "a"))
  (should (equal (romacs-browser--hint-step "" 'backspace "asdf") ""))
  (should (eq (romacs-browser--hint-step "a" 7 "asdf") 'cancel))
  (should (eq (romacs-browser--hint-step "a" 'escape "asdf") 'cancel))
  (should-not (romacs-browser--hint-step "a" ?z "asdf"))
  (should-not (romacs-browser--hint-step "a" 'up "asdf")))

;;;; Colours

(defconst romacs-browser-hint-tests--unset
  '(:foreground unspecified :background unspecified :inherit unspecified)
  "Attributes that leave a face without colours.")

(defconst romacs-browser-hint-tests--faces
  `((highlight ,@romacs-browser-hint-tests--unset)
    (shadow ,@romacs-browser-hint-tests--unset)
    (romacs-browser-hint :foreground unspecified :background unspecified :inherit highlight)
    (romacs-browser-hint-typed :foreground unspecified :background unspecified :inherit shadow))
  "The faces hint colours come from, as they ship, no theme colouring them.")

(defun romacs-browser-hint-tests--set (specs)
  "Set each (FACE ATTRIBUTE VALUE...) of SPECS."
  (dolist (spec specs) (apply #'set-face-attribute (car spec) nil (cdr spec))))

(defun romacs-browser-hint-tests--saved ()
  "The present attributes of the hint faces, as (FACE ATTRIBUTE VALUE...)."
  (mapcar (lambda (spec)
            (let ((face (car spec)))
              (cons face (mapcan (lambda (attribute) (list attribute (face-attribute face attribute)))
                                 (list :foreground :background :inherit)))))
          romacs-browser-hint-tests--faces))

(defun romacs-browser-hint-tests--colors (&rest specs)
  "The hint colours with SPECS set over the uncoloured faces."
  (let ((saved (romacs-browser-hint-tests--saved)))
    (unwind-protect
        (progn (romacs-browser-hint-tests--set romacs-browser-hint-tests--faces)
               (romacs-browser-hint-tests--set specs)
               (romacs-browser--hint-colors))
      (romacs-browser-hint-tests--set saved))))

(ert-deftest romacs-browser-hint-colors-read-on-any-highlight ()
  "A theme that gives `highlight' only a background gets a label in the
better of black and white, and a typed prefix, `shadow' by default, that
reads on it too."
  (pcase-dolist (`(,background ,label) '(("#51576d" "#ffffff") ("#b4eeb4" "#000000")
                                         ("#777777" "#000000") (unspecified "#000000")))
    (dolist (shadow '("#838ba7" "#7f7f7f" unspecified))
      (ert-info ((format "highlight %s, shadow %s" background shadow))
        (let* ((colors (romacs-browser-hint-tests--colors `(highlight :background ,background)
                                                          `(shadow :foreground ,shadow)))
               (bg (plist-get colors :bg)))
          (should (equal (plist-get colors :fg) label))
          (should (>= (romacs-color-contrast label bg) 4.5))
          (should (>= (romacs-color-contrast (plist-get colors :typed) bg) 4.5)))))))

(ert-deftest romacs-browser-hint-colors-keep-what-faces-choose ()
  "A label foreground, its own or from `highlight', and the typed face's
own foreground are kept as chosen, however they contrast; one the typed
face inherits is made to read."
  (let ((ground '(highlight :background "#51576d")))
    (should (equal (plist-get (romacs-browser-hint-tests--colors '(highlight :background "#51576d" :foreground "#303446")) :fg)
                   "#303446"))
    (should (equal (romacs-browser-hint-tests--colors
                    ground '(romacs-browser-hint :foreground "#111111" :background "#222222")
                    '(romacs-browser-hint-typed :foreground "#333333"))
                   '(:fg "#111111" :bg "#222222" :typed "#333333")))
    (should (equal (plist-get (romacs-browser-hint-tests--colors ground '(shadow :foreground "#f2f2f2")) :typed)
                   "#f2f2f2"))
    (let ((colors (romacs-browser-hint-tests--colors ground '(highlight :foreground "#838ba7")
                                                     '(romacs-browser-hint-typed :inherit highlight))))
      (should (equal (plist-get colors :fg) "#838ba7"))
      (should (>= (romacs-color-contrast (plist-get colors :typed) "#51576d") 4.5)))))

(provide 'romacs-browser-hint-tests)
;;; romacs-browser-hint-tests.el ends here
