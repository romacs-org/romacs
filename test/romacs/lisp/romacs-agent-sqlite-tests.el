;;; romacs-agent-sqlite-tests.el --- Tests for legacy sessions.sqlite adapter -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Verifies `romacs-agent-sqlite' read-only isolation, the `defvaralias'
;; cache-isolation seam for `romacs-agent-store--db' / `--id-sets', and
;; legacy `events', `queued', and `commands' reads.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-agent-test-state)
(require 'romacs-agent-sqlite)
(require 'romacs-agent-store)
(require 'romacs-agent-events)

(defun romacs-agent-sqlite-tests--seed (file)
  "Seed a legacy `sessions.sqlite' at FILE with events, queued, and commands."
  (make-directory (file-name-directory file) t)
  (let ((db (sqlite-open file)))
    (unwind-protect
        (progn
          (sqlite-execute db "create table imported (session text primary key, at real) without rowid")
          (sqlite-execute db "create table events (session text not null, seq integer not null, t real, kind text, record text not null)")
          (sqlite-execute db "create index events_seq on events (session, seq)")
          (sqlite-execute db "create index events_kind on events (session, kind, seq)")
          (sqlite-execute db "create table queued (session text not null, id text not null, position real not null, item text not null, primary key (session, id))")
          (sqlite-execute db "create table commands (key text primary key, digest text not null, outcome text not null, at real not null)")
          (sqlite-execute db "insert into imported values ('s1', 1.0)")
          (sqlite-execute db "insert into events values ('s1', 1, 10.0, 'note', '{\"seq\":1,\"t\":10.0,\"note\":{\"type\":\"run\",\"harness\":\"claude\"}}')")
          (sqlite-execute db "insert into events values ('s1', 2, 11.0, 'in', '{\"seq\":2,\"t\":11.0,\"in\":{\"romacsRequest\":1,\"romacsQueued\":\"q1\"}}')")
          (sqlite-execute db "insert into events values ('s1', 3, 12.0, 'out', '{\"seq\":3,\"t\":12.0,\"out\":{\"type\":\"result\",\"result\":\"ok\"}}')")
          (sqlite-execute db "insert into queued values ('s1', 'q2', 1.0, '{\"text\":\"later\",\"images\":[],\"messages\":[],\"own\":null,\"user\":true}')")
          (sqlite-execute db "insert into commands values ('peer c1', 'd1', '{\"state\":\"applied\"}', 200.0)")
          (sqlite-execute db "insert into commands values ('peer c0', 'd0', '{\"state\":\"old\"}', 50.0)"))
      (sqlite-close db))))

(defmacro romacs-agent-sqlite-tests--with (&rest body)
  "Run BODY with an isolated state root and fresh SQLite caches."
  (declare (indent 0))
  `(let* ((root (file-name-as-directory (make-temp-file "romacs-sqlite-" t)))
          (process-environment (cons (concat "XDG_STATE_HOME=" root) process-environment))
          (romacs-agent-store--db nil)
          (romacs-agent-store--id-sets nil))
     (unwind-protect (progn ,@body)
       (when (cdr romacs-agent-store--db)
         (ignore-errors (sqlite-close (cdr romacs-agent-store--db))))
       (delete-directory root t))))

(ert-deftest romacs-agent-sqlite-read-only-and-error-semantics ()
  "Adapter opens read-only, returns nil when absent/empty, signals on corrupt."
  (skip-unless (sqlite-available-p))
  (romacs-agent-sqlite-tests--with
    (should-not (romacs-agent-sqlite-exists-p))
    (should-not (romacs-agent-sqlite-open))
    (should-not (romacs-agent-sqlite-imported-p "s1"))
    (should-not (romacs-agent-sqlite-queued-rows "s1"))
    (should-not (romacs-agent-sqlite-commands-rows 0.0))
    (let ((file (romacs-agent-sqlite-file)))
      ;; Empty DB with no legacy tables returns nil cleanly.
      (make-directory (file-name-directory file) t)
      (sqlite-close (sqlite-open file))
      (should (romacs-agent-sqlite-exists-p))
      (should-not (romacs-agent-sqlite-imported-p "s1"))
      (should-not (romacs-agent-sqlite-queued-rows "s1"))
      (should-not (romacs-agent-sqlite-commands-rows 0.0))
      ;; Seeded DB opens read-only and rejects writes.
      (romacs-agent-sqlite-tests--seed file)
      (let ((db (romacs-agent-sqlite-open)))
        (should db)
        (should (eq db (romacs-agent-store--open)))
        (should-error (sqlite-execute db "insert into imported values ('s2', 2.0)")))
      ;; Corrupt file signals `romacs-agent-store-unread' once replaced.
      (when (cdr romacs-agent-store--db)
        (sqlite-close (cdr romacs-agent-store--db))
        (setq romacs-agent-store--db nil romacs-agent-store--id-sets nil))
      (write-region "corrupt-sqlite-bytes" nil file nil 'silent)
      (should-error (romacs-agent-sqlite-ids-in 'imported)
                    :type 'romacs-agent-store-unread))))

(ert-deftest romacs-agent-sqlite-store-alias-isolation-seam ()
  "Let-binding `romacs-agent-store--db' and `--id-sets' isolates adapter state."
  (skip-unless (sqlite-available-p))
  (let ((romacs-agent-sqlite--db '(outer . sentinel))
        (romacs-agent-sqlite--id-sets '((imported . (v0 . nil)))))
    (romacs-agent-sqlite-tests--with
      (should-not romacs-agent-sqlite--db)
      (should-not romacs-agent-sqlite--id-sets)
      (romacs-agent-sqlite-tests--seed (romacs-agent-sqlite-file))
      (let ((db (romacs-agent-sqlite-open)))
        (should (eq (cdr romacs-agent-store--db) db))
        (should (eq (cdr romacs-agent-sqlite--db) db))
        (should (romacs-agent-sqlite-imported-p "s1"))
        (should (assq 'imported romacs-agent-store--id-sets))
        (should (eq (romacs-agent-events--db) db))
        (should (equal (romacs-agent-store--version) (romacs-agent-sqlite-version)))
        (should (equal (romacs-agent-store--file) (romacs-agent-sqlite-file)))))
    (should (equal romacs-agent-sqlite--db '(outer . sentinel)))
    (should (equal romacs-agent-sqlite--id-sets '((imported . (v0 . nil)))))))

(ert-deftest romacs-agent-sqlite-legacy-events-queued-and-commands-reads ()
  "Adapter reads legacy `events', `queued', and `commands' tables accurately."
  (skip-unless (sqlite-available-p))
  (romacs-agent-sqlite-tests--with
    (romacs-agent-sqlite-tests--seed (romacs-agent-sqlite-file))
    (should (romacs-agent-sqlite-imported-p "s1"))
    (should-not (romacs-agent-sqlite-imported-p "other"))
    (should (= (romacs-agent-sqlite-events-end "s1") 4))
    (should (equal (romacs-agent-sqlite-events-ends '("s1" "other")) '(("s1" . 4))))
    (should (= (romacs-agent-sqlite-last-prompt "s1") 2))
    (should (romacs-agent-sqlite-has-seq-p "s1" 2))
    (should-not (romacs-agent-sqlite-has-seq-p "s1" 99))
    (should (= (romacs-agent-sqlite-turns "s1") 1))
    (should (= (length (romacs-agent-sqlite-collect-events "s1" 1 4)) 3))
    (should (equal (gethash "harness" (romacs-agent-sqlite-last-note "s1" "run" 4)) "claude"))
    (should (= (romacs-agent-sqlite-note-seq "s1" "run" 4) 1))
    (should (equal (romacs-agent-sqlite-queued-inputs "s1" '("q1" "missing")) '(t "q1")))
    (should (equal (mapcar #'car (romacs-agent-sqlite-queued-rows "s1")) '("q2")))
    (should (equal (mapcar #'car (romacs-agent-sqlite-commands-rows 100.0)) '("peer c1")))
    (let* ((romacs-agent-events--page 2)
           (pager (romacs-agent-sqlite-open-pager "s1" 4))
           (page1 (funcall (car pager) 0))
           (page2 (funcall (car pager) (cdr page1))))
      (unwind-protect
          (progn
            (should (= (length (car page1)) 2))
            (should (consp (cdr page1)))
            (should (= (length (car page2)) 1))
            (should-not (cdr page2)))
        (funcall (cdr pager))))))

(provide 'romacs-agent-sqlite-tests)
;;; romacs-agent-sqlite-tests.el ends here
