;;; romacs-mail-search-state-tests.el --- What a mail search is asked, and shows -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'romacs-mail)
(require 'romacs-mail-search-state)
(require 'romacs-mail-view)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-mail-buffer-test-support))

(defun romacs-mail-search-state-tests--after (steps)
  "The state after STEPS, from that of a preview: each (EVENT . ARGUMENTS), or a
query typed.  `next' asks again as the list does.  The daemon has its rows in
its place 4 until (daemon ID PLACE); a PLACE of nil is none."
  (let ((state (romacs-mail-search-state-new)) (daemon 'first) (place 4))
    (cl-flet ((ask (ask) (setq state (romacs-mail-search-state-asking state ask daemon)))
              (land () (setq state (romacs-mail-search-state-landed state daemon place))))
      (dolist (step steps state)
        (pcase step
          ((pred stringp) (ask (list step nil t)))
          ('next (ask (romacs-mail-search-state-next state)))
          (`(ask ,query ,filter . ,live) (ask (list query filter (car live))))
          (`(daemon ,id ,number) (setq daemon id place number))
          ('(landed) (land))
          (`(,event . ,arguments)
           (when (eq event 'answered) (land))
           (setq state (apply (intern (format "romacs-mail-search-state-%s" event)) state arguments))))))))

;; Red when a count, rows or an error stand by a query they are not the answer
;; to, or a list ends up asking for one that nobody wants.
(ert-deftest romacs-mail-search-state-follows-what-is-asked-and-answered ()
  "After STEPS, what is SAID of the query typed, the query whose rows show, the
one asked next, and whether `*' or RET may take those rows for the wanted ones."
  (pcase-dolist
      (`(,steps ,said ,shown ,next ,settled)
       '((("a") "..." nil nil nil)
         (("a" (answered 1 nil)) "1 thread" "a" nil t)
         ;; Some, not how many: asked without a limit, `tag:' and `*' are answered so.
         (("*" (answered nil nil)) "" "*" nil t)
         (("a" (answered 1 nil) "ab") "..." "a" nil nil)
         (("a" (answered 1 nil) "ab" (answered 2 nil)) "2 threads" "ab" nil t)
         ;; Cleared while asked, or typed back: the rows may be replaced by now.
         (("a" (answered 1 nil) "ab" (dropped)) "" "a" nil nil)
         (("a" (answered 1 nil) "ab" (dropped) "a" (answered 1 nil)) "1 thread" "a" nil t)
         ;; Refused while typed: neither the rows nor the count are its own.
         (("a" (answered 1 nil) "a (" (failed "no")) "no" "a" nil nil)
         (("a" (answered 1 nil) "a (" (failed "no") (changed)) "no" "a" nil nil)
         (("a" (answered 1 nil) "a (" (changed) (failed "no")) "no" "a" nil nil)
         (("a" (answered 1 nil) "a (" (failed "no") "a" (answered 1 nil)) "1 thread" "a" nil t)
         ;; Changed mail asks the wanted query again, as it was asked, once.
         (("a" (answered 1 nil) (changed)) "1 thread" "a" ("a" nil t) nil)
         (("a" (changed) (answered 1 nil)) "1 thread" "a" ("a" nil t) nil)
         (("a" (changed) (answered 1 nil) next (answered 2 nil)) "2 threads" "a" nil t)
         ;; The daemon left: the query typed last waits for the next one.
         (("a" (answered 1 nil) "ab" (disconnected "gone")) "gone" "a" nil nil)
         ;; A list's own: a filter refused goes back to what shows, asked again
         ;; where that may be gone, and a refresh that fails changes nothing.
         (((of "a") (ask "a" nil) (answered 3 nil) (ask "a b" "b") (failed "no")) "3 threads" "a" ("a" nil nil) nil)
         (((of "a") (ask "a" nil) (failed "no")) "no" nil nil nil)
         (((of "a") (ask "a b" "b") (failed "no")) "..." nil ("a" nil nil) nil)
         (((of "a") (ask "a b" "b") (failed "no") next (failed "no")) "no" nil nil nil)
         (((of "a") (ask "a b" "b") (failed "no" t)) "no" nil nil nil)
         (((of "a") (ask "a" nil) (answered 3 nil) (ask "a" nil) (failed "no")) "3 threads" "a" nil t)
         ;; Another daemon has not these rows, so they are not all there is to know.
         (((of "a") (ask "a" nil) (answered 3 nil) (daemon second 4) (ask "a" nil) (failed "no")) "3 threads" "a" nil nil)
         ;; Typed so far it said why, then taken: that is over with it.
         (((of "a") (ask "a" nil) (answered 3 nil) (ask "a (" "(" t) (failed "no") (ask "a (" "(") (failed "no"))
          "3 threads" "a" ("a" nil nil) nil)
         ;; Back is to all threads, not the newest that a preview showed.
         (("a" (answered 900 t) (of "a") (ask "a b" "b") (failed "no")) "900 threads" "a" ("a" nil nil) nil)
         (((daemon first nil) "a" (answered 900 t) (of "a") (ask "a b" "b") (failed "no")) "900 threads" "a" ("a" nil nil) nil)
         ;; Not drawn, it waits for the next change.
         (("a" (landed) (interrupted)) "..." nil nil nil)
         (("a" (landed) (interrupted) (changed)) "..." nil ("a" nil t) nil)
         (("a" (answered 1 nil) "a" (landed) (interrupted)) "1 thread" "a" nil t)
         (((of "a") (ask "a" nil) (answered 3 nil) (ask "a b" "b") (disconnected "gone")) "..." "a" nil nil)))
    (let ((state (romacs-mail-search-state-tests--after steps)))
      (should (equal (list steps (romacs-mail-search-state-says state) (car (romacs-mail-search-state-shown state))
                           (romacs-mail-search-state-next state) (and (romacs-mail-search-state-settled-p state) t))
                     (list steps said shown next settled)))))
  ;; What waits for a daemon is what was typed last, as it was asked.
  (should (equal (romacs-mail-search-state-wanted
                  (romacs-mail-search-state-tests--after '("a" (answered 1 nil) "ab" (disconnected "gone"))))
                 '("ab" nil t))))

;; Red when a key acts on another query's thread, or no longer on the list's own.
(ert-deftest romacs-mail-search-state-knows-whose-rows-show-and-are-kept ()
  "After STEPS, whether the rows may be ACTED on, and which the list READs, if
any, from the daemon there is then: (QUERY DAEMON . PLACE), or (QUERY)."
  (pcase-dolist
      (`(,steps ,acted ,read)
       '((("a") nil nil)
         (("a" (answered 1 nil)) t ("a" first . 4))
         (("a" (answered 1 nil) "ab") nil nil)
         (("a" (answered 1 nil) "ab" (disconnected "gone")) nil nil)
         (("a" (answered 1 nil) "ab" (failed "no")) nil nil)
         ;; Its answer is in, and its rows are read to be drawn.
         (("a" (answered 1 nil) "ab" (landed)) nil ("ab" first . 4))
         ;; Some of them may be: they are not a's any more.
         (("a" (answered 1 nil) "ab" (landed) (interrupted) (wanting ("a" nil t))) nil nil)
         ;; Its own query again takes nothing away.
         (("a" (answered 1 nil) (changed) next) t ("a" first . 4))
         (("a" (answered 1 nil) (changed) next (failed "no")) t ("a" first . 4))
         (("a" (answered 1 nil) (changed) next (landed) (interrupted)) t ("a" first . 4))
         ;; Back where it was: what shows is right, what is kept may be the other's.
         (("a" (answered 1 nil) "ab" "a") t nil)
         (("a" (answered 1 nil) (of "a") (ask "a b" "b") (failed "no")) t nil)
         (("a" (answered 1 nil) "ab" "a" (answered 1 nil)) t ("a" first . 4))
         ;; Another daemon has other rows there, and a's elsewhere or, by chance,
         ;; there too; the list reads them once it is drawn for them.
         (("a" (answered 1 nil) (daemon second 5) "a") t nil)
         (("a" (answered 1 nil) (daemon second 5) "a" (landed)) t ("a" second . 5))
         (("a" (answered 1 nil) (daemon second 5) "a" (landed) (interrupted)) t nil)
         (("a" (answered 1 nil) (daemon second 4) "a" (landed) (interrupted)) t nil)
         (("a" (answered 1 nil) (daemon second 5) "a" (landed) (interrupted) "a" (answered 1 nil)) t ("a" second . 5))
         ;; What it does not keep no other query takes away.
         (((daemon first nil) "a" (answered 1 nil) "ab" "a") t ("a"))
         (((daemon first nil) "a" (answered 1 nil) (daemon second nil)) t ("a"))
         ;; Gone, and not asked again yet: another may have come.
         (("a" (answered 1 nil) (daemon second 4)) t nil)))
    (let ((state (romacs-mail-search-state-tests--after steps))
          (daemon (if (seq-find (lambda (step) (eq (car-safe (cdr-safe step)) 'second)) steps) 'second 'first)))
      (should (equal (list steps (null (romacs-mail-search-state-refuses state))
                           (seq-filter (lambda (rows) (romacs-mail-search-state-readable-p state rows daemon))
                                       (cl-loop for query in '("a" "ab" "a b")
                                                nconc (mapcar (lambda (place) (cons query place))
                                                              '(nil (first . 4) (second . 4) (second . 5))))))
                     (list steps acted (and read (list read))))))))

(ert-deftest romacs-mail-search-state-adopts-only-the-rows-of-the-query-taken ()
  "Of a search or, with a FILTER, of a list of `b' narrowed to that."
  (pcase-dolist (`(,steps ,query ,adopted ,filter)
                 '((("a" (answered 1 nil)) "a" t)
                   (("a") "a" nil)
                   (("a" (answered 1 nil)) "ab" nil)
                   (("a" (answered 1 nil) "ab") "a" nil)
                   (("a" (answered 1 nil) "ab" (dropped)) "a" nil)
                   (("a" (answered 1 nil) (changed)) "a" nil)
                   (("a" (answered 1 nil) "a (" (failed "no")) "a (" nil)
                   (((of "b") (ask "b a" "a" t) (answered 1 nil)) "b a" t "a")
                   (((of "b") (ask "b a" "a" t) (answered 1 nil)) "b" nil)))
    (let* ((base (if filter "b" query))
           (state (romacs-mail-search-state-adopted (romacs-mail-search-state-tests--after steps) query base filter)))
      (should (equal (list steps (and state (list (romacs-mail-search-state-base state) (romacs-mail-search-state-shown state))))
                     (list steps (and adopted (list base (list query filter nil)))))))))

;; Red when each key's search is worked through before the last one's.
(ert-deftest romacs-mail-search-of-the-last-key-gives-up-that-before ()
  (romacs-mail-test-buffers--excursion
    (let* ((conn (romacs-mail--conn-make :hello (romacs-agent-rpc-object "capabilities" ["search" "cancel"])))
           (romacs-mail--conn conn) (romacs-mail--reconnect-delay 0.25) (romacs-mail--was-connected nil)
           (sent nil) (shown nil))
      (cl-letf (((symbol-function 'romacs-mail--socket-live-p) #'always)
                ((symbol-function 'romacs-agent-rpc-send)
                 (lambda (_rpc request)
                   (push (list (gethash "id" request) (gethash "method" request) (gethash "id" (gethash "params" request))) sent))))
        (romacs-mail--ready conn)
        (cl-flet ((ask (key) (romacs-mail-view-request "search" (romacs-agent-rpc-object) (lambda (&rest _) (push key shown))))
                  (answered (id) (romacs-mail--receive conn (romacs-agent-rpc-object "id" id "result" (romacs-agent-rpc-object)))))
          (setq sent nil)
          (with-temp-buffer
            (ask 'k) (ask 'ka)
            (should (equal (mapcar #'cadr sent) '("search" "cancel" "search")))
            (pcase-let ((`((,last "search" ,_) (,_ "cancel" ,cancelled) (,first "search" ,_)) sent))
              (should (equal cancelled first))
              (answered first)
              (should-not shown)
              (answered last)
              (should (equal shown '(ka))))
            ;; That one was answered: there is nothing to give up.
            (setq sent nil)
            (ask 'kaf)
            (should (equal (mapcar #'cadr sent) '("search"))))
          ;; The daemon can give up nothing else.
          (setq sent nil)
          (with-temp-buffer
            (dotimes (_ 2) (romacs-mail-view-request "tree" (romacs-agent-rpc-object) #'ignore)))
          (should (equal (mapcar #'cadr sent) '("tree" "tree")))
          ;; Nor is another view's.
          (setq sent nil)
          (with-temp-buffer (ask 'other))
          (should (equal (mapcar #'cadr sent) '("search"))))))))

(provide 'romacs-mail-search-state-tests)
;;; romacs-mail-search-state-tests.el ends here
