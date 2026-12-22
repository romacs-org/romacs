;;; agent-index-window.el --- scaling probe  -*- lexical-binding: t -*-

;; Unfiltered board first paint over N unloaded sessions on disk, the first
;; question of the store: its index is read on a worker and answers with the
;; window's rows alone, so main-thread cost stays flat as recorded sessions
;; grow.  Taking the read index over leaves next to nothing a session; a
;; listing or a summary for each would add over 100k.
(scaling-probe agent-index-window :n 400 :slope 1000
  :setup (progn (scaling--agent)
                (require 'romacs-agent-index)
                (let ((root (file-name-as-directory (make-temp-file "romacs-scale-idx-" t))))
                  (clrhash romacs-agent--sessions)
                  (clrhash romacs-agent--children)
                  (clrhash romacs-agent--summaries)
                  (dotimes (i n)
                    (let* ((id (format "%08x-0000-4000-8000-%012x" i i))
                           (dir (expand-file-name id root))
                           (mtime (+ 1700000000.0 (* i 60.0)))
                           (settled (when (< i (/ n 2)) -1))
                           (m (romacs-mcp--object "id" id "harness" "claude" "provider" "claude"
                                                  "cwd" (format "/work/p%d" (mod i 15))
                                                  "title" (format "Session %d" i) "seenSeq" 2)))
                      (make-directory dir t)
                      (when settled (puthash "settledSeq" settled m))
                      (let ((mp (expand-file-name "manifest.json" dir))
                            (sp (expand-file-name "status.json" dir))
                            (hp (expand-file-name "host.json" dir)))
                        (romacs-agent--write-json mp m)
                        (romacs-agent--write-json
                         sp (romacs-mcp--object "harness" "claude" "hostRun" "r1"
                                                "state" "idle" "seq" 2 "doneSeq" 2 "updated" mtime))
                        (romacs-agent--write-json hp (romacs-mcp--object "ring" t "hostRun" "r1"))
                        (set-file-times mp (seconds-to-time mtime))
                        (set-file-times sp (seconds-to-time mtime)))))
                  (list root (scaling--agent-board))))
  :body (pcase-let ((`(,root ,buf) it))
          (let ((romacs-agent-board-window-limit 64)
                (romacs-agent-history--listing nil))
            (cl-letf (((symbol-function 'romacs-agent--state-root) (lambda () root)))
              (with-current-buffer buf
                (setq romacs-agent-board--listing nil)
                (romacs-agent-board--render buf 120))))))
