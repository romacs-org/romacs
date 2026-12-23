;;; gnosis-test-links.el --- Link mutation tests -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Free Software Foundation, Inc.

;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Link reports, the dashboard's paged count and failed maintenance, on
;; isolated SQLite databases.

;;; Code:

(require 'seq)
(require 'gnosis-test-helpers)
(require 'gnosis-links)
(require 'gnosis-dashboard)

(ert-deftest gnosis-test-links-late-failure-restores-every-link ()
  "Maintenance failing at its last step restores what it already deleted."
  (dolist (case '((gnosis-links-cleanup "DELETE ON node_links")
                  (gnosis-links-sync "INSERT ON thema_links")))
    (ert-info ((format "%S" case))
      (gnosis-test-with-db
        (let ((source (gnosis-test--add-basic-thema "See [[id:here][Node]]" "Answer")))
          (dolist (node '("here" "stale"))
            (gnosis--insert-into 'nodes `([,node "node.org" "Node" 0 nil "0" "hash"])))
          (gnosis--insert-into 'thema-links `([,source "orphan"] [,source "stale"]))
          (gnosis--insert-into 'node-links '(["here" "gone"] [nil "here"]))
          (gnosis-sqlite-execute
           gnosis-db (concat "CREATE TRIGGER refuse BEFORE " (cadr case)
                             " BEGIN SELECT RAISE(ABORT, 'forced failure'); END"))
          (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
            (should-error (funcall (car case)) :type 'sqlite-error))
          (should (equal (gnosis-select '[source dest] 'thema-links)
                         `((,source "orphan") (,source "stale"))))
          (should (equal (gnosis-select '[source dest] 'node-links)
                         '(("here" "gone") (nil "here")))))))))

(ert-deftest gnosis-test-links-queries-stay-linear ()
  "Link queries keep their order without searching a whole collection per link."
  (let* ((themata (append '((1 "[[id:question]]") (2 nil) (3 "Unlinked"))
                          (cl-loop for id from 4 to 200 collect (list id "[[id:valid]]"))))
         (extras '((1 "[[id:context]] [[id:question]]") (2 nil)))
         (links (append '((1 "stale-z") (2 "empty-a") (1 "question") (1 "stale-a")
                          (2 "empty-b") (1 "context") (99 "stale-z") (999 "absent"))
                        (cl-loop for id from 181 to 200 collect (list id "valid"))))
         (nodes (append '("valid" "context") (mapcar #'number-to-string (number-sequence 1 200))))
         (snapshot (copy-tree (list themata extras links)))
         (extract (symbol-function 'gnosis-extract-id-links))
         (extracts 0) searched)
    (cl-letf* (((symbol-function 'gnosis-select)
                (lambda (columns table &rest _)
                  (pcase table
                    ('themata themata) ('extras extras) ('nodes nodes)
                    ('thema-links (if (eq columns 'dest) (mapcar #'cadr links) links)))))
               ((symbol-function 'gnosis-extract-id-links)
                (lambda (&rest args) (cl-incf extracts) (apply extract args))))
      (dolist (search '(cl-find cl-set-difference cl-remove-duplicates))
        (let ((original (symbol-function search)))
          (cl-letf (((symbol-function search)
                     (lambda (&rest args)
                       (when (cl-some (lambda (arg) (and (consp arg) (nthcdr 20 arg))) args)
                         (setq searched search))
                       (apply original args))))
            (setq extracts 0)
            (should (equal (gnosis--stale-links)
                           '((1 "stale-z") (2 "empty-a") (1 "stale-a") (2 "empty-b")
                             (99 "stale-z") (999 "absent"))))
            ;; Text and context, once for each of the 24 linked sources.
            (should (<= extracts 48))
            (should (equal (gnosis--orphaned-link-dests)
                           '("empty-a" "question" "stale-a" "empty-b" "stale-z" "absent"))))))
      (should-not searched)
      (should (equal (list themata extras links) snapshot)))))

(defmacro gnosis-test-links--with-audit (&rest body)
  "Run BODY in a dashboard whose timers wait in CALLBACKS.
There, (step) runs the next one."
  (declare (indent 0) (debug t))
  `(with-temp-buffer
     (gnosis-dashboard-mode)
     (setq gnosis-dashboard--database gnosis-db)
     (let (callbacks)
       (cl-letf (((symbol-function 'run-with-timer)
                  (lambda (_delay _repeat fn &rest args) (push (cons fn args) callbacks) nil)))
         (cl-flet ((step () (let ((call (pop callbacks))) (apply (car call) (cdr call)))))
           (gnosis-dashboard--compute-link-issues)
           ,@body)))))

(ert-deftest gnosis-test-links-report-and-badge-count-every-issue ()
  "The report and the dashboard count the same issues and change no link.
SQL NULL stays distinct from the ID \"nil\"."
  ;; Text, context, indexed rows, node links and the five counts: orphaned,
  ;; stale, missing, node links without a destination, without a source.
  (dolist (case '(("[[id:nil]]" nil ((1 nil)) nil (1 1 1 0 0))
                  ("[[id:nil]]" nil nil nil (0 0 1 0 0))
                  ("[[id:nil]]" nil ((1 "nil")) nil (1 0 0 0 0))
                  ("[[id:nil]]" nil ((1 nil) (1 nil) (1 "nil")) nil (2 2 0 0 0))
                  ("No links" nil ((1 nil) (1 "nil")) nil (2 2 0 0 0))
                  ("[[id:nil]]" nil ((2 nil)) nil (1 1 1 0 0))
                  ("[[id:node]]" "[[id:journal]]" ((1 "node") (1 "journal"))
                   (("node" "journal")) (0 0 0 0 0))
                  ("[[id:node]] [[id:gone]] [[id:node]]" "[[id:journal]] [[id:gone]]"
                   ((1 "node") (1 "orphan") (nil "orphan") (nil nil) (nil nil))
                   (("node" "gone") ("node" "journal") (nil "gone") (nil "node")
                    (nil "journal"))
                   (2 4 2 2 3))))
    (ert-info ((format "%S" case))
      (pcase-let ((`(,text ,context ,links ,node-links ,counts) case))
        (gnosis-test-with-db
          (gnosis-test--add-basic-thema text "Answer" nil context 1)
          (gnosis-test--add-basic-thema "No links" "Answer" nil nil 2)
          (gnosis--insert-into 'nodes '(["node" "file" "Node" 0 nil nil nil]))
          (gnosis--insert-into 'journal '(["journal" "file" "Journal" 0 nil nil nil]))
          (dolist (row links) (gnosis--insert-into 'thema-links (list (vconcat row))))
          (dolist (row node-links) (gnosis--insert-into 'node-links (list (vconcat row))))
          (let ((before (gnosis-select '* 'thema-links)) summary)
            (cl-letf (((symbol-function 'y-or-n-p) #'ignore)
                      ((symbol-function 'message)
                       (lambda (format &rest args) (setq summary (apply #'format format args)))))
              (gnosis-links-check))
            (should (equal counts (mapcar #'string-to-number
                                          (split-string summary "[^0-9]+" t))))
            (gnosis-test-links--with-audit
              (while callbacks
                (should-not gnosis-dashboard--link-issues)
                (step))
              (should (= gnosis-dashboard--link-issues (apply #'+ counts))))
            (should (equal (gnosis-select '* 'thema-links) before))))))))

(ert-deftest gnosis-test-links-report-names-each-issue ()
  "The full report lists every broken link under its own heading."
  (gnosis-test-with-db
    (gnosis-test--add-basic-thema "[[id:node]]" "Answer" nil nil 1)
    (dolist (node '("node" "stale"))
      (gnosis--insert-into 'nodes `([,node "file" ,(upcase node) 0 nil nil nil])))
    (gnosis--insert-into 'thema-links '([1 "orphan"] [1 "stale"]))
    (gnosis--insert-into 'node-links '(["node" "gone"] [nil "stale"]))
    (let (shown sections)
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t))
                ((symbol-function 'pop-to-buffer) (lambda (buffer &rest _) (setq shown buffer))))
        (gnosis-links-check))
      (unwind-protect
          (with-current-buffer shown
            (goto-char (point-min))
            (while (re-search-forward "^  source: \\(\\S-+\\).*\n    dest: \\(\\S-+\\)" nil t)
              (push (list (match-string 1) (match-string 2)) sections)))
        (kill-buffer shown))
      (should (equal (nreverse sections)
                     '(("1" "orphan") ("1" "orphan") ("1" "stale") ("1" "node")
                       ("node" "gone") ("nil" "stale")))))))

(defun gnosis-test-links--add-missing (count)
  "Insert COUNT themata, each with one missing link."
  (gnosis-sqlite-with-transaction gnosis-db
    (dolist (ids (seq-partition (number-sequence 1 count) 100))
      (gnosis--insert-into
       'themata (mapcar (lambda (id) (vector id "basic" "[[id:missing]]" '("") '("Answer") nil))
                        ids))
      (gnosis--insert-into 'extras (mapcar (lambda (id) (vector id "" "")) ids)))))

(ert-deftest gnosis-test-links-badge-reads-in-bounded-pages ()
  "The dashboard count yields between pages and publishes only the whole."
  (gnosis-test-with-db
    (gnosis-test-links--add-missing 600)
    (let ((select (symbol-function 'gnosis-sqlite-select)) (read 0))
      (cl-letf (((symbol-function 'gnosis-sqlite-select)
                 (lambda (&rest args)
                   (let ((rows (apply select args)))
                     (cl-incf read (length rows))
                     rows))))
        (gnosis-test-links--with-audit
          (while callbacks
            (should-not gnosis-dashboard--link-issues)
            (setq read 0)
            (step)
            ;; A page, and two checks of the three-part revision.
            (should (<= read (+ 256 6))))
          (should (= gnosis-dashboard--link-issues 600)))))))

(ert-deftest gnosis-test-links-badge-restarts-after-a-write ()
  "A write anywhere during a count discards what was already read."
  (dolist (case '((local between) (other between) (local last-page)))
    (ert-info ((format "%S" case))
      (gnosis-test-with-db
        (gnosis-test-links--add-missing 300)
        (let ((other (gnosis-sqlite-open gnosis-test--db-file))
              (page (symbol-function 'gnosis--link-audit-page))
              (pages 0) written)
          (cl-flet ((write ()
                      (setq written t)
                      (gnosis-sqlite-execute (if (eq (car case) 'local) gnosis-db other)
                                             "UPDATE themata SET keimenon = ? WHERE id = 1"
                                             '("No links"))))
            (unwind-protect
                (cl-letf (((symbol-function 'gnosis--link-audit-page)
                           (lambda (&rest args)
                             (cl-incf pages)
                             (let ((done (apply page args)))
                               (when (and done (not written)) (write))
                               done))))
                  (gnosis-test-links--with-audit
                    (while callbacks
                      (step)
                      ;; Nodes, journal, links and the first page of text.
                      (when (and (eq (cadr case) 'between) (= pages 4) (not written))
                        (write))
                      (should-not (eql gnosis-dashboard--link-issues 300)))
                    (should written)
                    (should (= gnosis-dashboard--link-issues 299))))
              (gnosis-sqlite-close other))))))))

(ert-deftest gnosis-test-dashboard-link-audit-rejects-retired-owners ()
  "Queued pages cannot publish or schedule after their view owner retires."
  (gnosis-test-with-db
    (gnosis-test--add-basic-thema "[[id:missing]]" "Answer")
    (dolist (retire '(cancel mode refresh database kill))
      (let ((buffer (generate-new-buffer " *link audit owner*")) callbacks)
        (unwind-protect
            (with-current-buffer buffer
              (gnosis-dashboard-mode)
              (setq gnosis-dashboard--database gnosis-db)
              (cl-letf (((symbol-function 'run-with-timer)
                         (lambda (_delay _repeat fn &rest args)
                           (push (cons fn args) callbacks) nil)))
                (gnosis-dashboard--compute-link-issues)
                (let ((old (pop callbacks)))
                  (should old)
                  (pcase retire
                    ('cancel (gnosis-dashboard--cancel-load))
                    ('mode (fundamental-mode))
                    ('refresh (gnosis-dashboard--compute-link-issues))
                    ('database (setq gnosis-dashboard--database 'successor))
                    ('kill (kill-buffer buffer)))
                  (let ((successor callbacks))
                    (with-temp-buffer (apply (car old) (cdr old)))
                    (should (eq callbacks successor)))
                  (when (buffer-live-p buffer)
                    (should-not gnosis-dashboard--link-issues)))
                ;; Refresh owns an independent complete result.
                (when (eq retire 'refresh)
                  (while callbacks
                    (let ((call (pop callbacks))) (apply (car call) (cdr call))))
                  (should (= gnosis-dashboard--link-issues 1)))))
          (when (buffer-live-p buffer) (kill-buffer buffer)))))))

(provide 'gnosis-test-links)
;;; gnosis-test-links.el ends here
