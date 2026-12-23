;;; agent-store-unloaded.el --- scaling probe  -*- lexical-binding: t -*-

;; Sixteen loaded sessions, their work and views, over N recorded ones that
;; are not loaded: finished children, as a delegating lead leaves them.  An
;; event, a board drawn, a service reader and its poll, and a page of the
;; task list read none of the N once the index has them (setup's look).
;; A scan or a listing of the store per question adds over 100k
;; instructions a session.
(scaling-probe agent-store-unloaded :n 400 :slope 1000
  :setup (progn
           (scaling--agent)
           (require 'romacs-agent-service)
           (require 'romacs-agent-tools)
           (mapc #'clrhash (list romacs-agent--sessions romacs-agent--children romacs-agent--summaries))
           (let ((root (file-name-as-directory (make-temp-file "romacs-scale-store-" t))))
             (cl-flet ((record (id parent settled)
                         (let ((dir (expand-file-name id root)))
                           (make-directory dir t)
                           (romacs-agent--write-json
                            (expand-file-name "manifest.json" dir)
                            (romacs-mcp--object "id" id "harness" "claude" "provider" "claude" "cwd" "/work/p" "title" id
                                                "seenSeq" 2 "settledSeq" (or settled :null)
                                                "options" (romacs-mcp--object "parent" (or parent :null))))
                           (romacs-agent--write-json
                            (expand-file-name "status.json" dir)
                            (romacs-mcp--object "harness" "claude" "hostRun" "r1" "state" "idle" "seq" 2 "doneSeq" 2
                                                "updated" 1700000000.0))
                           (romacs-agent--write-json (expand-file-name "host.json" dir)
                                                     (romacs-mcp--object "ring" t "hostRun" "r1"))
                           dir)))
               (record "lead" nil -1)
               (dotimes (i n) (record (format "%08x-stored" i) "lead" nil))
               (dotimes (i 16)
                 (let ((id (format "%08x-loaded" i)))
                   (puthash id (romacs-agent--make :id id :dir (record id nil nil) :harness 'claude :provider "claude"
                                                   :cwd "/work/p" :title id :state 'idle :last-time (+ 1.8e9 i))
                            romacs-agent--sessions))))
             (cl-letf (((symbol-function 'romacs-agent--state-root) (lambda () root)))
               (romacs-agent-index-unloaded "none"))
             (list root (scaling--agent-board))))
  :body (pcase-let ((`(,root ,board) it)
                    (list (romacs-mcp--object "all" t "limit" 20)))
          (cl-letf (((symbol-function 'romacs-agent--state-root) (lambda () root))
                    ((symbol-function 'romacs-mcp-check-instance) #'ignore)
                    ((symbol-function 'romacs-agent-tools--caller) #'ignore))
            (dotimes (i 8)
              (let ((session (gethash (format "%08x-loaded" i) romacs-agent--sessions)))
                (setf (romacs-agent-title session) (format "event %d" i))
                (romacs-agent--summary-stale (romacs-agent-id session))
                (romacs-agent-ui--flush-rows (list session)))
              (with-current-buffer board
                (setq romacs-agent-board--listing nil)
                (romacs-agent-board--render board 120))
              (romacs-agent-index-since (cdr (romacs-agent-index-since nil)))
              (unless (= 20 (length (gethash "tasks" (romacs-agent-tools--list list)))) (error "A short page"))))))
