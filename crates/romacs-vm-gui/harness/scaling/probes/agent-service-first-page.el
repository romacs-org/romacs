;;; agent-service-first-page.el --- scaling probe  -*- lexical-binding: t -*-

;; The first reader of the service's list, over N unloaded sessions on
;; disk: the list knows each by its outline (some 11k instructions) and
;; makes the rows of one page alone.  A row for each would add over 300k.
(scaling-probe agent-service-first-page :n 400 :slope 20000
  :setup (progn (scaling--agent) (require 'romacs-agent-service)
                (let ((root (file-name-as-directory (make-temp-file "romacs-scale-first-" t))))
                  (clrhash romacs-agent--sessions)
                  (clrhash romacs-agent--children)
                  (clrhash romacs-agent--summaries)
                  (dotimes (i n)
                    (let* ((id (format "%08x-0000-4000-8000-%012x" i i)) (dir (expand-file-name id root)))
                      (make-directory dir t)
                      (romacs-agent--write-json
                       (expand-file-name "manifest.json" dir)
                       (romacs-mcp--object "id" id "harness" "claude" "provider" "claude" "cwd" (format "/work/p%d" (mod i 15))
                                           "title" (format "Session %d" i) "seenSeq" 2))))
                  (cl-letf (((symbol-function 'romacs-agent--state-root) (lambda () root)))
                    (romacs-agent-index-outline))
                  root))
  :body (let ((romacs-agent-service--list (romacs-agent-service--list-make)))
          (cl-letf (((symbol-function 'romacs-agent--state-root) (lambda () it)))
            (romacs-agent-service--begin romacs-agent-service--list)
            ;; No time: one row, whatever the machine's load.
            (let ((page (romacs-agent-service--rows-page
                         romacs-agent-service--list (romacs-agent-service--every-id romacs-agent-service--list) -1)))
              (unless (and (= (length (car page)) 1) (= (length (nth 1 page)) (1- n)))
                (error "Expected one row of %d" n))))))
