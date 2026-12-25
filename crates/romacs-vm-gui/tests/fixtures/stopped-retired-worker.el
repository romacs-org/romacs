;;; stopped-retired-worker.el --- A retired worker that does not run -*- lexical-binding: t; -*-

;; Write an idle worker's pid to the file `worker', stop it and retire it
;; with a job it cannot take (support/stopped_worker.rs).

(defun stopped-worker-wait (what done)
  "Pump until DONE returns non-nil, or fail naming WHAT."
  (let ((end (+ (float-time) 60)))
    (while (not (funcall done))
      (when (> (float-time) end) (error "Never happened: %s" what))
      (romacs--isolate-pump 0.02))))

(defun stopped-worker-p (pid)
  "Whether process PID is stopped, as /proc says."
  (with-temp-buffer
    (insert-file-contents (format "/proc/%d/stat" pid))
    (goto-char (point-min))
    (and (re-search-forward ") T " nil t) t)))

;; Only the session's end is to kill it, not its deadline.
(setq isolate-boot 'source isolate-pool-size 1 isolate-zygotes nil isolate-kill-timeout 600)
(let ((idle (isolate-warm '(isolate))))
  (stopped-worker-wait "the worker is prepared and idle"
                       (lambda () (and (romacs--isolate-get idle :hello)
                                       (null (romacs--isolate-get idle :pending)))))
  (let ((pid (romacs--isolate-pid (romacs--isolate-id idle))))
    ;; First, so that a failure after the stop leaves none behind.
    (write-region (number-to-string pid) nil "worker" nil 'silent)
    (unless (eql 0 (call-process "kill" nil nil nil "-STOP" (number-to-string pid)))
      (error "The worker was gone before it was stopped"))
    (stopped-worker-wait "the worker stops" (lambda () (stopped-worker-p pid)))
    (isolate-spawn 'list :require '(ring))
    (unless (and (eq (romacs--isolate-get idle :state) 'retired) (stopped-worker-p pid))
      (error "The job did not retire the stopped worker"))))
