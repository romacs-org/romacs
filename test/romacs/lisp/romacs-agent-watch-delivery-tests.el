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

(ert-deftest romacs-agent-watch-delivery-retry ()
  (dolist (action '(retry stop replace))
    (romacs-agent-watch-tests--with
      (cl-labels ((register (prompt)
                    (romacs-agent-watch-tests--watch "taskId" "child" "interval" "once"
                                                      "everySeconds" 600 "maxTicks" 1 "prompt" prompt)))
        (register "original")
        (cl-letf (((symbol-function 'romacs-agent-tools--tell)
                   (lambda (&rest _)
                     (pcase action
                       ('stop (romacs-agent-watch-stop child))
                       ('replace (register "new")))
                     (user-error "Cannot resume"))))
          (romacs-agent-watch-tests--due "child"))
        (if (eq action 'stop)
            (should-not (romacs-agent-watch-tests--intervals "child"))
          (should (eql 0 (plist-get (car (romacs-agent-watch-tests--intervals "child")) :ticks)))
          (romacs-agent-watch-tests--due "child")
          (should (string-suffix-p (if (eq action 'retry) "original" "new") (cdar told)))
          (should-not (romacs-agent-watch-tests--intervals "child")))))))

(ert-deftest romacs-agent-watch-delivery-keys ()
  (romacs-agent-watch-tests--with
    (let ((file (expand-file-name "notes" root)))
      (write-region "- [ ] A\n- [ ] B\n" nil file nil 'silent)
      (let ((reply (romacs-agent-watch-tests--watch "taskId" "lead" "file" file)))
        (should (string-search "duplicate" (gethash "next" reply))))
      (write-region "  - ID1 answer\n  - ID2 question\n" nil file t 'silent)
      (romacs-agent-watch--tick)
      (should (string-search "ID1 answer" (cdar told)))
      (should (string-search "ID2 question" (cdar told))))))

(ert-deftest romacs-agent-watch-delivery-missing ()
  (romacs-agent-watch-tests--with
    (let ((file (expand-file-name "notes" root)))
      (write-region "A old" nil file nil 'silent)
      (romacs-agent-watch-tests--watch "taskId" "lead" "file" file)
      (delete-file file)
      (romacs-agent-watch--tick)
      (write-region "A old\nB new" nil file nil 'silent)
      (romacs-agent-watch--tick)
      (should (string-search "B new" (cdar told)))
      (should-not (string-search "A old" (cdar told)))
      (write-region "" nil file nil 'silent)
      (romacs-agent-watch--tick)
      (write-region "A old" nil file nil 'silent)
      (romacs-agent-watch--tick)
      (should (string-search "A old" (cdar told))))))

(ert-deftest romacs-agent-watch-delivery-resume ()
  (let ((tell (symbol-function 'romacs-agent-tools--tell)))
    (dolist (action '(stop replace))
      (romacs-agent-watch-tests--with
        (cl-labels ((register (prompt)
                      (romacs-agent-watch-tests--watch "taskId" "child" "interval" "once"
                                                        "everySeconds" 600 "maxTicks" 1 "prompt" prompt)))
          (register "old")
          (cl-letf (((symbol-function 'romacs-agent-tools--tell) tell)
                    ((symbol-function 'romacs-agent--continue)
                     (lambda (s &rest _) (if (eq action 'stop) (romacs-agent-watch-stop s) (register "new"))))
                    ((symbol-function 'romacs-agent-send-later)
                     (lambda (_ text &rest _) (push text told) (romacs-agent-item text))))
            (romacs-agent-watch-tests--due "child"))
          (should-not told)
          (when (eq action 'replace)
            (romacs-agent-watch-tests--due "child")
            (should (string-suffix-p "new" (cdar told)))))))))

(ert-deftest romacs-agent-watch-delivery-from-a-deleted-folder ()
  ;; The buffer current as the tool or its timer runs may be in a folder
  ;; since deleted: systemd is asked all the same.
  (let ((ask (symbol-function 'romacs-agent-watch--output)))
    (romacs-agent-watch-tests--with
      (let* ((gone (file-name-as-directory (expand-file-name "gone" root)))
             (systemctl (expand-file-name "systemctl" root))
             (exec-path (cons root exec-path))
             (says (lambda (state)
                     (write-region (format "#!/bin/sh\nprintf 'Id=check.service\\nActiveState=%s\\n'\n" state)
                                   nil systemctl nil 'silent)
                     (set-file-modes systemctl #o700)))
             (settle (lambda (done)
                       (with-timeout (10 (ert-fail "systemctl was not heard"))
                         (while (not (funcall done)) (accept-process-output nil 0.05))))))
        (make-directory gone)
        (with-temp-buffer
          (setq default-directory gone)
          (delete-directory gone)
          (cl-letf (((symbol-function 'romacs-agent-watch--output) ask))
            (funcall says "active")
            (let ((poll (nth 1 (romacs-agent-watch--watch
                                (romacs-mcp--object "taskId" "child" "unit" "check")))))
              (funcall settle (lambda () (funcall poll))))
            (should (gethash "child" romacs-agent-watch--watches))
            (funcall says "inactive")
            (romacs-agent-watch--tick)
            (funcall settle (lambda () told))
            (should (string-search "Unit check.service ended" (cdar told)))))))))

(provide 'romacs-agent-watch-delivery-tests)
