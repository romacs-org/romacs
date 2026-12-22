;;; romacs-agent-service-ring-tests.el --- History pages of a live ring -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; What a service answers a remote chat's history read with while the
;; session's host holds its records in a ring: many, some, none, or none
;; any more.

;;; Code:

(let ((load-path (cons (file-name-directory load-file-name) load-path)))
  (require 'romacs-agent-test-ring))

(defun romacs-agent-service-ring-tests--records (first last)
  "User records of seqs FIRST to LAST, each saying its own."
  (mapcar (lambda (seq)
            (romacs-mcp--object
             "seq" seq "t" (+ 1794600000.25 seq)
             "in" (romacs-mcp--object "type" "user" "uuid" (format "u-%d" seq) "message"
                                      (romacs-mcp--object "role" "user" "content" (format "ring %d" seq)))))
          (number-sequence first last)))

(defconst romacs-agent-service-ring-tests--log
  "{\"type\":\"user\",\"uuid\":\"u1\",\"timestamp\":\"2026-12-06T10:00:00Z\",\"message\":{\"role\":\"user\",\"content\":\"prompt 1\"}}
{\"type\":\"assistant\",\"uuid\":\"a1\",\"timestamp\":\"2026-12-06T10:00:01Z\",\"message\":{\"id\":\"m1\",\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"reply 1\"}]}}
"
  "A turn as Claude Code's own log holds it.")

(defun romacs-agent-service-ring-tests--with (records last fn)
  "Call FN with a function that reads a page (UPTO COUNT), the reply given,
of a session at seq LAST whose ring holds what the function RECORDS
returns, one turn in its harness's log before that."
  (let* ((root (make-temp-file "rsv-ring-" t)) (dir (expand-file-name "s1" root))
         (log (expand-file-name "native.jsonl" root)) (turn romacs-agent-service-ring-tests--log)
         (session (romacs-agent--make :id "s1" :dir dir :harness 'claude :provider "claude" :cwd root :seq last))
         (ops (list :unit-budget 1000000 :live-peer-p (lambda (_) t) :epoch (lambda (_) 1)
                    :adapter (lambda (_) "claude")
                    :bounded (lambda (events _) (romacs-agent-service--bounded events))
                    :token (lambda (_ _) "tok"))))
    (unwind-protect
        (progn
          (make-directory dir t)
          (let ((coding-system-for-write 'utf-8-unix)) (write-region turn nil log nil 'silent))
          (cl-letf (((symbol-function 'romacs-agent--live-host-p) (lambda (_) t))
                    ((symbol-function 'romacs-agent--ring-host-p) (lambda (_) t))
                    ((symbol-function 'romacs-agent-service--last-seq) (lambda (_) last))
                    ((symbol-function 'romacs-agent-history-segment-plan)
                     (lambda (_ &optional _) (list (list :kind 'paged :harness 'claude :paths (list log)))))
                    ((symbol-function 'romacs-agent--request-ring)
                     (romacs-agent-test-ring
                      (lambda (query)
                        (let ((held (funcall records)) (after (or (plist-get query :after) -1))
                              (upto (or (plist-get query :upto) last)))
                          (unless (eq held 'mute)
                            (list :meta (romacs-mcp--object
                                         "ring" t "seq" last "firstSeq" (if held (gethash "seq" (car held)) :null)
                                         "logPath" log "logEnd" (string-bytes turn))
                                  :records (unless (plist-get query :meta-only)
                                             (cl-remove-if-not (lambda (r) (< after (gethash "seq" r) (1+ upto))) held)))))))))
            (funcall fn (lambda (upto count)
                          (romacs-agent-test-history-read nil ops session upto nil 3 count)))))
      (delete-directory root t))))

(defun romacs-agent-service-ring-tests--seqs (reply)
  "The seqs of REPLY's units."
  (mapcar (lambda (unit) (gethash "seq" unit)) (gethash "units" reply)))

(ert-deftest romacs-agent-service-ring-idle-host-serves-its-logs ()
  "An idle host holds no records: a long session opens on its log's end."
  (romacs-agent-service-ring-tests--with
   #'ignore 9000
   (lambda (read)
     (let ((reply (funcall read 9000 4000)))
       (should (eq (gethash "reset" reply) :false))
       (should (string-search "reply 1" (json-serialize reply)))))))

(ert-deftest romacs-agent-service-ring-page-is-cut-and-read-back ()
  "A page of a long ring is its last records, by count or by bytes, and those
before it follow, down to the log's; but once the turn has ended the
chat is to be drawn afresh, never shown its end twice."
  (let ((held (romacs-agent-service-ring-tests--records 501 600)))
    (romacs-agent-service-ring-tests--with
     (lambda () held) 600
     (lambda (read)
       (let ((reply (funcall read 600 30)))
         (should (equal (romacs-agent-service-ring-tests--seqs reply) (number-sequence 571 600)))
         (should (= (gethash "from" reply) 571))
         (setq reply (funcall read 570 4000))
         (should (equal (cl-remove-if-not #'cl-plusp (romacs-agent-service-ring-tests--seqs reply))
                        (number-sequence 501 570)))
         (should (string-search "reply 1" (json-serialize reply))))
       (let* ((romacs-agent-service--history-bytes 1000) (reply (funcall read 600 4000))
              (seqs (romacs-agent-service-ring-tests--seqs reply)))
         (should (equal seqs (number-sequence (gethash "from" reply) 600)))
         (should (< 501 (gethash "from" reply) 600)))
       (setq held nil)
       (let ((reply (funcall read 570 4000)))
         (should (eq (gethash "reset" reply) t))
         (should (equal (gethash "units" reply) [])))))))

(ert-deftest romacs-agent-service-ring-turn-ends-between-two-asks ()
  "A ring emptied between its meta and its records resets the read."
  (let ((asks 0) (held (romacs-agent-service-ring-tests--records 501 520)))
    (romacs-agent-service-ring-tests--with
     (lambda () (and (= (cl-incf asks) 1) held)) 520
     (lambda (read) (should (eq (gethash "reset" (funcall read 515 4000)) t))))))

(ert-deftest romacs-agent-service-ring-mute-host-is-an-error ()
  "A host that answers nothing fails the read, which is not an empty chat."
  (romacs-agent-service-ring-tests--with
   (lambda () 'mute) 520
   (lambda (read) (should (eq (car-safe (funcall read 520 4000)) 'error)))))

(provide 'romacs-agent-service-ring-tests)
;;; romacs-agent-service-ring-tests.el ends here
