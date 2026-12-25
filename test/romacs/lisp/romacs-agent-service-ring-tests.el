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

(defvar romacs-agent-service-ring-tests--at nil
  "Where the session read is kept (:dir).")

(defun romacs-agent-service-ring-tests--ops ()
  "Callbacks for a live Claude session."
  (list :unit-budget 1000000 :live-peer-p (lambda (_) t) :epoch (lambda (_) 1)
        :adapter (lambda (_) "claude")
        :bounded (lambda (events _) (romacs-agent-service--bounded events))
        :token (lambda (_ _) "tok")))

(defun romacs-agent-service-ring-tests--with (records last fn &optional journal turn-seq)
  "Call FN with a function that reads a page (UPTO COUNT), or what follows
a seq (UPTO COUNT AFTER), the reply given, of a session at seq LAST whose ring holds what the function RECORDS
returns, one turn in its harness's log before that.  JOURNAL is the text
of a journal it kept before it had a ring, TURN-SEQ where what its ring
says it holds begins."
  (let* ((root (make-temp-file "rsv-ring-" t)) (dir (expand-file-name "s1" root))
         (log (expand-file-name "native.jsonl" root)) (turn romacs-agent-service-ring-tests--log)
         (session (romacs-agent--make :id "s1" :dir dir :harness 'claude :provider "claude" :cwd root :seq last))
         (ops (romacs-agent-service-ring-tests--ops)))
    (unwind-protect
        (progn
          (make-directory dir t)
          (when journal (write-region journal nil (expand-file-name "journal.jsonl" dir) nil 'silent))
          (let ((coding-system-for-write 'utf-8-unix)) (write-region turn nil log nil 'silent))
          (cl-letf (((symbol-function 'romacs-agent--live-host-p) (lambda (_) t))
                    ((symbol-function 'romacs-agent--ring-host-p) (lambda (_) t))
                    ((symbol-function 'romacs-agent-history-segment-plan)
                     (lambda (_ &optional _) (list (list :kind 'paged :harness 'claude :paths (list log)))))
                    ((symbol-function 'romacs-agent--request-ring)
                     (romacs-agent-test-ring
                      (lambda (query)
                        (let ((held (funcall records)) (after (or (plist-get query :after) -1))
                              (upto (or (plist-get query :upto) last))
                              ;; Only requests come out of the harness here.
                              (ask-p (lambda (r) (gethash "out" r))))
                          (unless (eq held 'mute)
                            (list :meta (romacs-mcp--object
                                         "ring" t "seq" last "firstSeq" (if held (gethash "seq" (car held)) :null)
                                         "heldSeq" (or turn-seq (if-let* ((turn (seq-remove ask-p held))) (gethash "seq" (car turn)) :null))
                                         "logPath" log "logEnd" (string-bytes turn))
                                  :records (unless (plist-get query :meta-only)
                                             (cl-remove-if-not
                                              (lambda (r) (and (<= (gethash "seq" r) upto)
                                                               ;; Its open requests a host always sends.
                                                               (or (< after (gethash "seq" r)) (funcall ask-p r))))
                                              held)))))))))
            (let ((romacs-agent-service-ring-tests--at (list :dir dir)))
              (funcall fn (lambda (upto count &optional after)
                            (romacs-agent-test-history-read nil ops session upto after 3 count))))))
      (delete-directory root t))))

(defun romacs-agent-service-ring-tests--seqs (reply)
  "The seqs of REPLY's units."
  (mapcar (lambda (unit) (gethash "seq" unit)) (gethash "units" reply)))

(defun romacs-agent-service-ring-tests--texts (reply)
  "Texts from REPLY in page order, including any repeats."
  (should (eq (gethash "reset" reply) :false))
  (cl-loop for unit across (gethash "units" reply)
           append (cl-loop for event across (gethash "events" unit)
                           for text = (gethash "text" event)
                           when (stringp text) collect text)))

(defun romacs-agent-service-ring-tests--check-pages (session meta held)
  "Read SESSION where the ring holds HELD after the cutoff in META."
  (cl-letf (((symbol-function 'romacs-agent--live-host-p) (lambda (_) t))
            ((symbol-function 'romacs-agent--ring-host-p) (lambda (_) t))
            ((symbol-function 'romacs-agent--request-ring)
             (romacs-agent-test-ring
              (lambda (query)
                (list :meta meta :records (unless (plist-get query :meta-only) held))))))
    (cl-flet ((read-page (upto)
                (romacs-agent-test-history-read nil (romacs-agent-service-ring-tests--ops) session upto nil 3 4000)))
      (should (equal (romacs-agent-service-ring-tests--texts (read-page 3)) '("ring 1" "ring 2" "ring 3")))
      (let* ((romacs-agent-history-page '(1 262144 4194304))
             (page (read-page 3))
             (from (gethash "from" page)))
        (should (equal (romacs-agent-service-ring-tests--texts page) '("ring 2" "ring 3")))
        (should (< from 0))
        (setq held nil meta (romacs-mcp--object "ring" t "seq" 3))
        (let ((earlier (read-page (1- from))))
          (should (equal (romacs-agent-service-ring-tests--texts earlier) '("ring 1")))
          (should (eq (gethash "from" earlier) :null)))))))

(ert-deftest romacs-agent-service-ring-across-two-logs ()
  "Read all three prompts once, even when only the ring covers the new file."
  (let* ((root (make-temp-file "rsv-segments-" t))
         (session (romacs-agent--make :id "s1" :dir root :harness 'claude :cwd "/tmp" :seq 3))
         (first (expand-file-name "projects/-tmp/a.jsonl" root))
         (active (expand-file-name "projects/-tmp/b.jsonl" root))
         (records (romacs-agent-service-ring-tests--records 1 3))
         (lines (mapcar (lambda (r) (concat (json-serialize (gethash "in" r)) "\n")) records)))
    (unwind-protect
        (progn
          (make-directory (file-name-directory first) t)
          (romacs-agent--set-segments
           session (mapcar (lambda (id) (list :harness 'claude :config-dir root :id id)) '("a" "b")))
          (dolist (split '(1 2))
            (write-region (apply #'concat (take split lines)) nil first nil 'silent)
            (write-region (apply #'concat (nthcdr split lines)) nil active nil 'silent)
            (romacs-agent-service-ring-tests--check-pages
             session (romacs-mcp--object "ring" t "seq" 3 "firstSeq" 3 "heldSeq" 3 "logPath" active
                                         "logEnd" (if (= split 1) (string-bytes (nth 1 lines)) 0))
             (last records))))
      (delete-directory root t))))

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

(ert-deftest romacs-agent-service-ring-after-a-journal ()
  "A session journaled before it had a ring opens on its ring's last record,
and one its service has not heard all of opens all the same."
  (let ((journal (mapconcat (lambda (record) (concat (json-serialize record) "\n"))
                            (romacs-agent-service-ring-tests--records 1 20) "")))
    (romacs-agent-service-ring-tests--with
     (lambda () (romacs-agent-service-ring-tests--records 24 85)) 85
     (lambda (read)
       (let ((session (romacs-agent--make :id "s1" :dir (plist-get romacs-agent-service-ring-tests--at :dir) :seq 85)))
         (should (= (romacs-agent-service--last-seq session) 85))
         (setf (romacs-agent-seq session) 0)
         (should (= (romacs-agent-service--last-seq session) 20)))
       (should (= 62 (length (cl-remove-if-not #'cl-plusp (romacs-agent-service-ring-tests--seqs (funcall read 85 4000))))))
       ;; Its host gone, the journal is what is read.
       (cl-letf (((symbol-function 'romacs-agent--live-host-p) #'ignore))
         (let* ((session (romacs-agent--make :id "s1" :dir (plist-get romacs-agent-service-ring-tests--at :dir) :seq 4266))
                (last (romacs-agent-service--last-seq session)))
           (should (= last 20))
           (should (equal (romacs-agent-service-ring-tests--seqs (funcall read last 4000)) (number-sequence 1 20)))))
       ;; An open's own seq, behind the ring's first, is never reset.
       (cl-letf (((symbol-function 'romacs-agent-service--last-seq) (lambda (_) 20)))
         (should (eq (gethash "reset" (funcall read 20 4000)) :false))))
     journal)))

(defun romacs-agent-service-ring-tests--ask (seq)
  "A request to the user, unanswered, at SEQ."
  (romacs-mcp--object
   "seq" seq "t" (+ 1794600000.25 seq)
   "out" (romacs-mcp--object
          "type" "control_request" "request_id" "ask-1" "request"
          (romacs-mcp--object "subtype" "can_use_tool" "tool_name" "Bash" "tool_use_id" "t-ask"
                              "input" (romacs-mcp--object "command" "touch asked")))))

(ert-deftest romacs-agent-service-ring-ask-outlives-its-turn ()
  "A request held past its turn says nothing of the records after it: the
session opens on its log's end with it, and what is read back from the
turn, or after the request, is reset."
  (romacs-agent-service-ring-tests--with
   (lambda () (list (romacs-agent-service-ring-tests--ask 36))) 90
   (lambda (read)
     (dolist (count '(4000 20))
       (let ((reply (funcall read 90 count)))
         (should (eq (gethash "reset" reply) :false))
         (should (string-search "reply 1" (json-serialize reply)))))
     (should (eq (gethash "reset" (funcall read 76 4000)) t))
     (should (eq (gethash "reset" (funcall read 90 4000 50)) t))))
  ;; The next turn has begun: that before it is in the log.
  (romacs-agent-service-ring-tests--with
   (lambda () (cons (romacs-agent-service-ring-tests--ask 36) (romacs-agent-service-ring-tests--records 80 90))) 90
   (lambda (read)
     (let ((reply (funcall read 90 20)))
       (should (eq (gethash "reset" reply) :false))
       (should (string-search "reply 1" (json-serialize reply)))
       (should (string-search "ring 90" (json-serialize reply))))
     (should (equal (romacs-agent-service-ring-tests--seqs (funcall read 90 5)) '(86 87 88 89 90)))
     (should (eq (gethash "reset" (funcall read 70 20)) t))
     (should (eq (gethash "reset" (funcall read 90 4000 50)) t)))
   nil 80)
  ;; In a turn that runs, it is all there is.
  (romacs-agent-service-ring-tests--with
   (lambda () (list (romacs-agent-service-ring-tests--ask 90))) 90
   (lambda (read) (should (equal (romacs-agent-service-ring-tests--seqs (funcall read 90 4000 89)) '(90))))
   nil 30))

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
