;;; org-export-md-tests.el --- Markdown export of references and lists  -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'ox-md)

(defun org-export-md-tests--anchors (text)
  "Return the anchors of the headings of TEXT in a Markdown export."
  (let ((md (org-export-string-as text 'md t '(:with-toc nil))) (start 0) anchors)
    (while (string-match "<a id=\"\\([^\"]+\\)\"></a>" md start)
      (push (match-string 1 md) anchors)
      (setq start (match-end 0)))
    (nreverse anchors)))

(defun org-export-md-tests--heading (stars id &optional body)
  (format "%s %s\n:PROPERTIES:\n:CUSTOM_ID: %s\n:END:\n%s\n" stars id id (or body "")))

(ert-deftest org-export-md-anchors-what-is-referred-to ()
  "A heading has an anchor for a link or a table of contents above it."
  (let ((text (concat (org-export-md-tests--heading "*" "plain" "[[#linked]] [[#missing]]")
                      (org-export-md-tests--heading "*" "holder" "#+TOC: headlines 1 local")
                      (org-export-md-tests--heading "**" "listed")
                      (org-export-md-tests--heading "***" "too-deep")
                      (org-export-md-tests--heading "*" "global" "#+TOC: headlines 2")
                      (org-export-md-tests--heading "**" "below")
                      (org-export-md-tests--heading "*" "linked")))
        (org-export-with-broken-links t))
    (should (equal (org-export-md-tests--anchors text) '("listed" "below" "linked")))))

(ert-deftest org-export-md-anchors-follow-a-filter ()
  "A link a filter retargets during the export gives its new target the anchor."
  (let* ((retarget
          (lambda (text _backend info)
            (org-element-map (plist-get info :parse-tree) 'link
              (lambda (link) (org-element-put-property link :path "last")))
            text))
         (org-export-filter-headline-functions (list retarget)))
    (should (equal (org-export-md-tests--anchors
                    (concat (org-export-md-tests--heading "*" "first" "[[#first]]")
                            (org-export-md-tests--heading "*" "last")))
                   '("first" "last")))))

(ert-deftest org-export-md-numbers-nested-items ()
  "Items count on from a counter, each sub-list by itself."
  (should (equal (org-export-string-as
                  "1. a\n2. [@7] b\n   1. x\n   2. y\n3. c\n" 'md t '(:with-toc nil))
                 "1.  a\n7.  b\n    1.  x\n    2.  y\n8.  c\n\n")))

(provide 'org-export-md-tests)
;;; org-export-md-tests.el ends here
