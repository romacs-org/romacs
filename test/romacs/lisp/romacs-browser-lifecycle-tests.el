;;; romacs-browser-lifecycle-tests.el --- Page and helper lifetimes  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-browser)
(require 'romacs-browser-adblock)
(require 'romacs-browser-lifecycle)

(ert-deftest romacs-browser-lifecycle-overlapping-installers ()
  "A short installer's unwind cannot abandon the other or erase its win."
  (let* ((begin (romacs-browser--world-step 'begin nil nil))
         (one (cdr begin))
         (two (cons nil 2))
         (winner (cons 7 "first"))
         (later (cons 8 "second")))
    (should (equal begin '(create nil . 1)))
    (dolist (pending (list nil one two))
      (should (equal (romacs-browser--world-step 'begin nil pending t) '(refuse))))
    (should (equal (romacs-browser--world-step 'begin nil one) '(join . 2)))
    (should (equal (romacs-browser--world-step 'unwind two two) '(decrement . 1)))
    (should (equal (romacs-browser--world-step 'unwind one one) '(remove . 0)))
    (dolist (pending (list one two))
      (should (equal (romacs-browser--world-step 'installed pending pending nil winner)
                     '(publish 7 . "first")))
      (should-not (car pending)))
    (should (equal (romacs-browser--world-step 'installed winner winner nil later)
                   '(reuse 7 . "first")))
    (should (equal (romacs-browser--world-step 'unwind winner winner) '(retain)))
    (should (eq (cdr (romacs-browser--world-step 'begin nil winner t)) winner))))

(ert-deftest romacs-browser-lifecycle-forget-fences-even-equal-replacements ()
  "Neither a late result nor retry may touch a different cell with the same data."
  (let ((pending (cons nil 1)) (installed (cons 7 "token")))
    (dolist (current (list nil (cons nil 1)))
      (should (equal (romacs-browser--world-step 'installed pending current nil installed) '(stale)))
      (should (equal (romacs-browser--world-step 'unwind pending current) '(decrement . 0))))
    (dolist (current (list nil (cons 7 "token")))
      (dolist (event '(reply lost))
        (should (equal (romacs-browser--world-step event installed current) '(stale)))))
    (should (equal (romacs-browser--world-step 'lost installed installed t) '(refuse)))
    (should (equal (romacs-browser--world-step 'lost installed installed) '(replace)))
    (should (equal (romacs-browser--world-step 'reply installed installed) '(reuse 7 . "token")))))

(ert-deftest romacs-browser-lifecycle-only-released-owners-reclose ()
  "A never-owned page must survive helper death for its caller to inspect."
  (let ((romacs-browser--buffers (make-hash-table)))
    (romacs-browser-own-page 2 nil)
    (with-temp-buffer (romacs-browser-own-page 3 (current-buffer)))
    (with-temp-buffer
      (romacs-browser-own-page 4 (current-buffer))
      (dolist (page '(1 2 3 4))
        (let ((released (romacs-browser--released-page-p page)))
          (should (equal (romacs-browser--event-plan 'dead released)
                         (if (memq page '(2 3)) '(reclose forget) '(forget))))
          (should (equal (romacs-browser--event-plan 'start-failed released)
                         (and (memq page '(2 3)) '(reclose))))
          (should (equal (romacs-browser--event-plan 'closed released) '(detach forget)))
          (should (equal (romacs-browser--event-plan 'crashed released) '(forget))))))))

(ert-deftest romacs-browser-lifecycle-close-delivers-after-cleanup ()
  "The handler sees cleanup first.  The captured owner still gets its hook."
  (let* ((romacs-browser--buffers (make-hash-table))
         (romacs-browser--worlds (make-hash-table :test #'equal))
         (romacs-browser-page-functions nil)
         (key (cons 1 "read"))
         (seen nil)
         (romacs-browser-event-handlers
          (list (cons 'closed (lambda (page _)
                                (push (list (romacs-browser-page-buffer page)
                                            (gethash key romacs-browser--worlds)) seen))))))
    (with-temp-buffer
      (romacs-browser-own-page 1 (current-buffer))
      (puthash key (cons 7 "old") romacs-browser--worlds)
      (puthash '(2 . "read") (cons 9 "new") romacs-browser--worlds)
      (add-hook 'romacs-browser-page-functions (lambda (&rest _) (push (current-buffer) seen)) nil t)
      (romacs-browser--deliver 1 'closed nil)
      (should (equal seen (list (current-buffer) '(nil nil))))
      (should (equal (gethash '(2 . "read") romacs-browser--worlds) '(9 . "new"))))))

(ert-deftest romacs-browser-lifecycle-configuration-survives-an-older-failure ()
  "Changing options back during a wait gives an equal but newer stamp."
  (let ((first (cons 1 "{}")) (restart (cons 2 "{}")) (changed (cons 2 "{x}")))
    (should (eq (romacs-browser-adblock--config-step 'configure first nil) 'send))
    (should (eq (romacs-browser-adblock--config-step 'configure (cons 1 "{}") first) 'skip))
    (should (eq (romacs-browser-adblock--config-step 'configure restart first) 'send))
    (should (eq (romacs-browser-adblock--config-step 'configure changed restart) 'send))
    (should (eq (romacs-browser-adblock--config-step 'failed restart changed) 'keep))
    (should (eq (romacs-browser-adblock--config-step 'failed restart (cons 2 "{}")) 'keep))
    (should (eq (romacs-browser-adblock--config-step 'failed restart restart) 'rollback))
    (should (eq (romacs-browser-adblock--status-step 'load-finished 1 1) 'defer))
    (should (eq (romacs-browser-adblock--status-step 'dead 1 1) 'clear))
    (should-not (romacs-browser-adblock--status-step 'reply 1 2))))

(ert-deftest romacs-browser-lifecycle-terminal-events-clear-only-page-status ()
  "A retained tab or popup loses its badge, while the helper keeps its options."
  (let* ((stamp (cons 1 "{}"))
         (romacs-browser-adblock--sent stamp)
         (romacs-browser--buffers (make-hash-table))
         (romacs-browser--worlds (make-hash-table :test #'equal))
         (romacs-browser-event-handlers nil)
         (romacs-browser-page-functions nil)
         (stale nil))
    (dolist (event '(dead start-failed crashed closed))
      (with-temp-buffer
        (romacs-browser-own-page 7 (current-buffer))
        (add-hook 'romacs-browser-page-functions #'romacs-browser-adblock--on-event nil t)
        (setq-local romacs-browser-adblock--page-status '(:enabled t :blocked 3))
        (romacs-browser--deliver 7 event nil)
        (unless (equal (romacs-browser-adblock--badge) "")
          (push (cons event (romacs-browser-adblock--badge)) stale))
        (should (eq romacs-browser-adblock--sent stamp))))
    (should-not stale)))

(ert-deftest romacs-browser-lifecycle-badge-rechecks-live-page-after-rpc ()
  "Only a readable, live original page can publish a nonempty reply."
  (with-temp-buffer
    (let ((romacs-browser--dispatching nil)
          (romacs-browser--due nil)
          (replies nil))
      (dolist (outcome '(live dead missing error replacement empty))
        (let ((state '(:dead nil)))
          (setq-local romacs-browser-page 7
                      romacs-browser-adblock--page-status '(:enabled t :blocked 3))
          (cl-letf (((symbol-function 'romacs-browser-call)
                     (lambda (&rest _)
                       (when (memq outcome '(dead missing error))
                         (romacs-browser-adblock--on-event 7 'dead nil))
                       (pcase outcome
                         ('dead (setq state '(:dead t)))
                         ('missing (setq state nil))
                         ('error (setq state 'gone))
                         ('replacement (setq romacs-browser-page 8)))
                       (unless (eq outcome 'empty) '(:enabled t :blocked 4))))
                    ((symbol-function 'romacs-browser-page-state)
                     (lambda (_) (if (eq state 'gone) (error "Page closed") state))))
            (romacs-browser-adblock--on-event 7 'load-finished nil)
            (push (plist-get romacs-browser-adblock--page-status :blocked) replies))))
      (should (equal (reverse replies) '(4 nil nil nil 3 3))))))

(declare-function romacs-browser-reload "romacs-browser-mode" (&optional uncached))

(ert-deftest romacs-browser-reload-with-a-prefix-skips-the-cache ()
  "A plain reload keeps the cache, and one with a prefix argument does not."
  (require 'romacs-browser-mode)
  (let (asked)
    (cl-letf (((symbol-function 'romacs-browser-page-state) (lambda (_page) nil))
              ((symbol-function 'romacs-browser--go) (lambda (page how) (push (list page how) asked))))
      (with-temp-buffer
        (setq-local romacs-browser-page 7)
        (dolist (current-prefix-arg '(nil (4)))
          (call-interactively #'romacs-browser-reload))))
    (should (equal (nreverse asked) '((7 reload) (7 reload-uncached))))))

(provide 'romacs-browser-lifecycle-tests)
;;; romacs-browser-lifecycle-tests.el ends here
