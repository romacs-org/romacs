;;; romacs-agent-reap-race-tests.el --- Sleep admission -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(let ((load-path (cons (file-name-directory load-file-name) load-path)))
  (require 'romacs-agent-reap-tests)
  (require 'romacs-agent-marks-reap-tests))

(ert-deftest romacs-agent-reap-race-loaded ()
  (let ((stop (symbol-function 'romacs-agent-stop))
        (make (symbol-function 'romacs-mcp-private-temporary)))
    (dolist (change '(busy relaunch competing))
      (romacs-agent-reap-tests--with
        (let ((calls 0) nested)
          (cl-letf (((symbol-function 'romacs-agent-stop) stop)
                    ((symbol-function 'romacs-agent--stop-harness) (lambda (&rest _) (cl-incf calls)))
                    ((symbol-function 'romacs-mcp-private-temporary)
                     (lambda (path)
                       (prog1 (funcall make path)
                         (unless nested
                           (setq nested t)
                           (pcase change
                             ('busy (setf (romacs-agent-state review) 'running))
                             ('relaunch (setf (romacs-agent-connection review) (romacs-agent-connection lane)))
                             ('competing (romacs-agent-tools--reap-settled review))))))))
            (romacs-agent-tools--reap-settled review)
            (should (= calls (if (eq change 'competing) 1 0)))
            (should (eq (romacs-agent-stopped review) (eq change 'competing)))))))))

(ert-deftest romacs-agent-reap-race-unloaded ()
  (dolist (change '(busy relaunch competing))
    (romacs-agent-marks-reap-tests--with
      (let* ((id romacs-agent-marks-reap-tests--b)
             (pid (process-id (car (push (romacs-agent-marks-reap-tests--host id) children))))
             (dir (romacs-agent-marks-reap-tests--dir id :unit "romacs-agent-test-b" :pid pid
                                                      :settled romacs-agent--inactive-settlement))
             (make (symbol-function 'romacs-mcp-private-temporary)) nested)
        (cl-letf (((symbol-function 'romacs-mcp-private-temporary)
                   (lambda (path)
                     (prog1 (funcall make path)
                       (unless nested
                         (setq nested t)
                         (pcase change
                           ('busy (romacs-agent-marks-reap-tests--status dir :state "running"))
                           ('relaunch
                            (dolist (name '("host.json" "status.json"))
                              (let* ((file (expand-file-name name dir)) (obj (romacs-agent--read-json file)))
                                (puthash "hostRun" "new" obj)
                                (romacs-agent--write-json file obj))))
                           ('competing (romacs-agent-tools--reap-host id))))))))
          (romacs-agent-tools--reap-host id)
          (should (= (length systemctl) (if (eq change 'competing) 1 0)))
          (should (eq (romacs-agent-marks-reap-tests--reaped-p dir) (eq change 'competing))))))))

(provide 'romacs-agent-reap-race-tests)
