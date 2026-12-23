;;; gnosis-test-campaign-dashboard.el --- Collection refresh and retirement -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Regress native collection routes against disposable SQLite data.

;;; Code:
(require 'gnosis-test-dashboard-native)
(require 'gnosis-dashboard-table)

(ert-deftest gnosis-campaign-dashboard-revert-pending-data ()
  "Revert reads mutations once and retires old pending rows without losing context."
  (gnosis-test-with-db
    (cl-loop for id from 1 for text in '("Zulu" "Alpha" "Echo" "Bravo")
             do (gnosis-test--add-basic-thema text "Answer" nil nil id))
    (gnosis-test-dashboard--with-view
      (gnosis-dashboard-output-themata '(1 2 3 4))
      (let ((current-prefix-arg nil) (prefix-arg nil))
        (execute-kbd-macro (kbd "M C-0 S")))
      (gnosis-dashboard--goto-id 1)
      (move-to-column 3)
      (should callbacks)
      (with-temp-buffer
        (gnosis-toggle-suspend-themata '(1) 1 t)
        (gnosis-update 'themata '(= keimenon "Aardvark") '(= id 3))
        (gnosis-delete-themata '(2)))
      (revert-buffer nil t)
      (should-not gnosis-dashboard--pending-entries)
      (should (equal '(3 4 1) (gnosis-test-dashboard--visible-ids)))
      (should (equal '(1 3 4) gnosis-dashboard-themata-current-ids))
      (should (= 1 (tabulated-list-get-id)))
      (should (= 3 (current-column)))
      (should (equal '("Keimenon") tabulated-list-sort-key))
      (should (equal "Suspended" (aref (tabulated-list-get-entry) 5)))
      (gnosis-test-dashboard--assert-marks '(1))
      (let ((before (buffer-string)))
        (drain)
        (should (equal-including-properties before (buffer-string))))
      (tabulated-list-sort -1)
      (should (equal '(1 3 4) (gnosis-test-dashboard--visible-ids)))
      (gnosis-test-dashboard--assert-marks '(1)))))

(ert-deftest gnosis-campaign-dashboard-refresh-failure ()
  "Failed native refresh retains the prior projection and pending callbacks."
  (gnosis-test-with-db
    (dolist (id '(1 2 3))
      (gnosis-test--add-basic-thema (number-to-string id) "A" nil nil id))
    (gnosis-test-dashboard--with-view
      (gnosis-dashboard-output-themata '(1 2 3))
      (let ((before (buffer-string))
            (generation gnosis-dashboard--load-generation))
        (cl-letf (((symbol-function 'gnosis-sqlite-select-batch)
                   (lambda (&rest _) (error "Injected query failure"))))
          (should-error (revert-buffer nil t)))
        (should (equal before (buffer-string)))
        (should (= generation gnosis-dashboard--load-generation))
        (drain)
        (should (equal '(1 2 3) (gnosis-test-dashboard--visible-ids)))))))

(ert-deftest gnosis-campaign-dashboard-refresh-replaced-database ()
  "Explicit refresh can adopt a new database, but not its predecessor's marks."
  (gnosis-test-with-db
    (gnosis-test--add-basic-thema "Old" "A" nil nil 1)
    (gnosis-test-dashboard--with-view
      (gnosis-dashboard-output-themata '(1))
      (execute-kbd-macro (kbd "M"))
      (gnosis-test-with-db
        (gnosis-test--add-basic-thema "New" "A" nil nil 1)
        (revert-buffer nil t)
        (should (equal "New" (aref (tabulated-list-get-entry) 0)))
        (should (eq gnosis-db gnosis-dashboard--database))
        (gnosis-test-dashboard--assert-marks nil)))))

(provide 'gnosis-test-campaign-dashboard)
;;; gnosis-test-campaign-dashboard.el ends here
