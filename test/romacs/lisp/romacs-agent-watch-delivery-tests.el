;;; romacs-agent-watch-delivery-tests.el --- Watch delivery -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-agent-watch-tests))

(ert-deftest romacs-agent-watch-delivery-bounded ()
  (romacs-agent-watch-tests--with
    (let ((file (expand-file-name "build.log" root)))
      (write-region "start" nil file nil 'silent)
      (romacs-agent-watch-tests--watch "taskId" "lead" "file" file)
      (with-temp-file file
        (dotimes (i 1000) (insert (format "%d line\n" i))))
      (romacs-agent-watch--tick)
      (should (string-match-p "980 omitted" (cdar told)))
      (should (string-match-p "999 line" (cdar told)))
      (with-temp-file file (insert "huge " (make-string 50000 ?界)))
      (romacs-agent-watch--tick)
      (should (string-match-p "1 omitted" (cdar told)))
      (should (string-search file (cdar told)))
      (should (< (string-bytes (cdar told)) 17000)))))

(provide 'romacs-agent-watch-delivery-tests)
