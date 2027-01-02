;;; org-fold-isearch-tests.el --- Searching folded Org text  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'org)
(require 'isearch)

(defun org-fold-isearch-tests--check-cleanup ()
  "The nested folds are closed again and no search overlays remain."
  (should (invisible-p 15))
  (should (org-fold-folded-p 15 'drawer))
  (should (org-fold-folded-p 15 'outline))
  (should-not isearch-opened-overlays)
  (should-not org-fold-core--isearch-overlays)
  (dolist (ov (overlays-in (point-min) (point-max)))
    (should-not (overlay-get ov 'isearch-invisible))
    (when (eq org-fold-core-style 'text-properties)
      (should-not (overlay-get ov 'isearch-open-invisible)))))

(ert-deftest org-fold-isearch-restores-nested-folds ()
  "Search a folded drawer inside a folded entry, then a different entry."
  (dolist (org-fold-core-style '(text-properties overlays))
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (insert "* A\n:LOGBOOK:\nneedle one\n:END:\n* B\nneedle two\n")
      (org-mode)
      (goto-char 5)
      (org-fold-hide-drawer-toggle t)
      (org-overview)
      (goto-char 1)
      (let ((search-invisible 'open)
            (isearch-lazy-highlight nil)
            (isearch-lazy-count nil))
        (should (invisible-p 15))
        (should (funcall isearch-filter-predicate 15 21))
        (should-not (invisible-p 15))
        (isearch-clean-overlays)
        (org-fold-isearch-tests--check-cleanup)
        (dolist (cancel '(t nil))
          (should (invisible-p 36))
          (isearch-forward nil 1)
          (isearch-process-search-string "needle" "needle")
          (should (= (point) 21))
          (should-not (invisible-p 15))
          (isearch-repeat-forward)
          (should (= (point) 42))
          (should (invisible-p 15))
          (should-not (invisible-p 36))
          (if cancel (condition-case nil (isearch-cancel) (quit)) (isearch-exit))
          (should (= (point) (if cancel 1 42)))
          (org-fold-isearch-tests--check-cleanup))))))

;;; org-fold-isearch-tests.el ends here
