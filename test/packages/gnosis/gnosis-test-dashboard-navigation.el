;;; gnosis-test-dashboard-navigation.el --- Collection identity tests -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.
;; Author: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Exercise retained collection membership and identity through native bindings.

;;; Code:

(require 'gnosis-test-dashboard-owner)

(defun gnosis-test-dashboard-navigation--node (id title &optional target)
  "Write and index a disposable node ID with TITLE, optionally linking TARGET."
  (let ((file (expand-file-name (concat id ".org") gnosis-nodes-dir)))
    (make-directory gnosis-nodes-dir t)
    (with-temp-file file
      (insert (format ":PROPERTIES:\n:ID: %s\n:END:\n#+title: %s\n#+filetags: :tag:\nNeedle\n"
                      id title))
      (when target (insert (format "[[id:%s][Target]]\n" target))))
    (gnosis-nodes--update-file file nil)))

(ert-deftest gnosis-dashboard-navigation-stale-tag-ret ()
  "Stale tag RET cannot adopt the successor database before a later deletion."
  (gnosis-test-dashboard-owner--with-databases
    (gnosis-dashboard-output-tags '("tag"))
    (let ((before (gnosis-test-dashboard-owner--view))
          (a (gnosis-test-dashboard-owner--snapshot original-db))
          (b (gnosis-test-dashboard-owner--snapshot successor-db)))
      (setq gnosis-db successor-db gnosis-dir successor-dir)
      (should-error (call-interactively (local-key-binding (kbd "RET")))
                    :type 'user-error)
      (should (equal before (gnosis-test-dashboard-owner--view)))
      (should (equal a (gnosis-test-dashboard-owner--snapshot original-db)))
      (should (equal b (gnosis-test-dashboard-owner--snapshot successor-db)))
      ;; A deliberate refresh, unlike stale RET, may adopt the new authority.
      (call-interactively (local-key-binding (kbd "g")))
      (gnosis-dashboard--goto-id "tag")
      (call-interactively (local-key-binding (kbd "RET")))
      (should (eq gnosis-dashboard--database successor-db))
      (should (string-match-p "Successor" (buffer-string)))
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
        (call-interactively (local-key-binding (kbd "d"))))
      (should-not (gnosis-sqlite-select successor-db "SELECT id FROM themata WHERE id=42"))
      (should (equal a (gnosis-test-dashboard-owner--snapshot original-db))))))

(ert-deftest gnosis-dashboard-navigation-stale-filters-and-history ()
  "Filters, row navigation and Back refuse stale IDs before any lookup or input."
  (gnosis-test-dashboard-owner--with-databases
    (let ((gnosis-nodes-dir (expand-file-name "nodes/" original-dir)))
      (gnosis-test-dashboard-navigation--node "n1" "One" "n2")
      (gnosis-test-dashboard-navigation--node "n2" "Two")
      (dolist (case '((tags gnosis-dashboard-filter-tags)
                      (tags gnosis-dashboard-tags-back)
                      (themata gnosis-dashboard-filter-themata)
                      (themata gnosis-dashboard-filter-themata-by-reviews)
                      (themata gnosis-dashboard-themata-back)
                      (nodes gnosis-dashboard-nodes-show-links)
                      (nodes gnosis-dashboard-nodes-show-backlinks)
                      (nodes gnosis-dashboard-nodes-show-themata-links)
                      (nodes gnosis-dashboard-nodes-visit)
                      (nodes gnosis-dashboard-nodes-filter-by-title)
                      (nodes gnosis-dashboard-nodes-filter-by-content)
                      (nodes gnosis-dashboard-nodes-filter-by-tag)
                      (nodes gnosis-dashboard-nodes-back)))
        (setq gnosis-db original-db gnosis-dir original-dir)
        (pcase (car case)
          ('tags (gnosis-dashboard-output-tags))
          ('themata (gnosis-dashboard-output-themata '(42 43)))
          ('nodes (gnosis-dashboard-output-nodes)))
        (gnosis-dashboard--push-current-view)
        (let ((before (gnosis-test-dashboard-owner--view))
              (history (copy-tree gnosis-dashboard--history))
              (current-prefix-arg '(4))
              prompted)
          (setq gnosis-db successor-db gnosis-dir successor-dir)
          (cl-letf (((symbol-function 'read-string)
                     (lambda (&rest _) (setq prompted t) "tag"))
                    ((symbol-function 'read-number)
                     (lambda (&rest _) (setq prompted t) 0))
                    ((symbol-function 'completing-read)
                     (lambda (&rest _) (setq prompted t) "tag")))
            (ert-info ((format "%S" case))
              (should-error (call-interactively (cadr case)) :type 'user-error)))
          (should-not prompted)
          (should (equal before (gnosis-test-dashboard-owner--view)))
          (should (equal history gnosis-dashboard--history)))))))

(ert-deftest gnosis-dashboard-navigation-filter-prompt-replacement ()
  "Replacing a connection or rendering during filter input retires the request."
  (gnosis-test-dashboard-owner--with-databases
    (let ((gnosis-nodes-dir (expand-file-name "nodes/" original-dir)))
      (gnosis-test-dashboard-navigation--node "n1" "Needle")
      (pcase-dolist (`(,change . ,case)
                     '((database tags gnosis-dashboard-filter-tags)
                       (render themata gnosis-dashboard-filter-themata)
                       (database themata gnosis-dashboard-filter-themata-by-reviews)
                       (render nodes gnosis-dashboard-nodes-filter-by-title)
                       (database nodes gnosis-dashboard-nodes-filter-by-content)
                       (render nodes gnosis-dashboard-nodes-filter-by-tag)))
        (setq gnosis-db original-db gnosis-dir original-dir)
        (pcase (car case)
          ('tags (gnosis-dashboard-output-tags))
          ('themata (gnosis-dashboard-output-themata '(42 43)))
          ('nodes (gnosis-dashboard-output-nodes)))
        (let ((current-prefix-arg '(4)) after)
          (cl-labels ((replace-view ()
                        (if (eq change 'database)
                            (setq gnosis-db successor-db gnosis-dir successor-dir)
                          (gnosis-dashboard-output-tags '("TAG")))
                        (setq after (gnosis-test-dashboard-owner--view))))
            (cl-letf (((symbol-function 'read-string)
                       (lambda (&rest _) (replace-view) "tag"))
                      ((symbol-function 'read-number)
                       (lambda (&rest _) (replace-view) 0))
                      ((symbol-function 'completing-read)
                       (lambda (&rest _) (replace-view) "tag")))
              (ert-info ((format "%S %S" change case))
                (should-error (call-interactively (cadr case)) :type 'user-error))))
          (should after)
          (should (equal after (gnosis-test-dashboard-owner--view))))))))

(ert-deftest gnosis-dashboard-navigation-cold-nodes ()
  "A genuinely closed database opens before a node view captures its owner."
  (gnosis-test-with-db
    (let ((gnosis-nodes-dir (expand-file-name "nodes/" gnosis-dir))
          (gnosis-dashboard-buffer-name " *gnosis-cold-nodes*"))
      (gnosis-test-dashboard-navigation--node "n1" "One")
      (gnosis-sqlite-close gnosis-db)
      (setq gnosis-db nil)
      (unwind-protect
          (save-window-excursion
            (call-interactively #'gnosis-dashboard-output-nodes)
            (should (equal '("n1") gnosis-dashboard-nodes-current-ids))
            (should (eq gnosis-db gnosis-dashboard--database))
            ;; Actual study commands, not faked downstream dispatch.  With no
            ;; themata, review/practice take their ordinary empty-topic path.
            (call-interactively (local-key-binding (kbd "r")))
            (call-interactively (local-key-binding (kbd "p")))
            (call-interactively (local-key-binding (kbd "S")))
            (should (eq major-mode 'gnosis-study-mode)))
        (when-let* ((buffer (get-buffer gnosis-dashboard-buffer-name)))
          (kill-buffer buffer))
        (when-let* ((buffer (get-buffer "*Gnosis Study*")))
          (kill-buffer buffer))))))

(ert-deftest gnosis-dashboard-navigation-bulk-link-distinct-nodes ()
  "Every duplicate and literal disambiguation title links to its exact ID."
  (gnosis-test-dashboard-owner--with-databases
    (let ((gnosis-nodes-dir (expand-file-name "nodes/" gnosis-dir)))
      (gnosis-test-dashboard-navigation--node "n1" "Same")
      (gnosis-test-dashboard-navigation--node "n2" "Same")
      (gnosis-test-dashboard-navigation--node "n3" "Same — n1.org")
      (dolist (node '("n1" "n2" "n3"))
        (gnosis-update 'themata '(= keimenon "Original") '(= id 42))
        (gnosis-sqlite-execute gnosis-db "DELETE FROM thema_links WHERE source=42")
        (gnosis-dashboard-output-themata '(42 43))
        (gnosis-dashboard--goto-id 42)
        (call-interactively (local-key-binding (kbd "m")))
        (let ((candidates (gnosis-study-topic-candidates))
              (gnosis-completing-read-function #'completing-read))
          (should (= 3 (length (delete-dups (mapcar #'car candidates)))))
          (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "Original"))
                    ((symbol-function 'completing-read)
                     (lambda (_prompt offered &rest _)
                       (let ((label (car (rassoc node candidates))))
                         (should (member label (all-completions "" offered)))
                         label)))
                    ((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
            (call-interactively (local-key-binding (kbd "b")))))
        (should (equal (format "[[id:%s][Original]]" node)
                       (gnosis-get 'keimenon 'themata '(= id 42))))
        (should (equal (list (list 42 node))
                       (gnosis-select '[source dest] 'thema-links)))
        (should (equal "Unrelated" (gnosis-get 'keimenon 'themata '(= id 43))))))
    (gnosis-dashboard-output-themata '(42))
    (call-interactively (local-key-binding (kbd "m")))
    (let ((before (gnosis-test-dashboard-owner--snapshot original-db))
          (view (gnosis-test-dashboard-owner--view)))
      (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "Original"))
                ((symbol-function 'completing-read) (lambda (&rest _) (signal 'quit nil))))
        (should (eq 'quit (condition-case nil
                              (call-interactively (local-key-binding (kbd "b")))
                            (quit 'quit)))))
      (should (equal view (gnosis-test-dashboard-owner--view)))
      (should (equal before (gnosis-test-dashboard-owner--snapshot original-db))))))

(ert-deftest gnosis-dashboard-navigation-unmark-idempotent ()
  "The u key only removes marks; m toggles; both move to the next row."
  (gnosis-test-dashboard-owner--with-databases
    (gnosis-dashboard-output-themata '(42 43))
    (goto-char (point-min))
    (pcase-dolist (`(,key . ,marked) '(("u") ("m" 42) ("m") ("M" 42 43) ("u" 43) ("u" 43)))
      (ert-info ((format "%s then %S" key marked))
        (gnosis-dashboard--goto-id 42)
        (call-interactively (local-key-binding (kbd key)))
        (should (equal marked gnosis-dashboard--selected-ids))
        (should (= (if (equal key "M") 42 43) (tabulated-list-get-id)))))
    (gnosis-dashboard--goto-id 42)
    (should-not (seq-some (lambda (ov) (overlay-get ov 'gnosis-mark))
                          (overlays-at (point))))))

(ert-deftest gnosis-dashboard-navigation-delete-tag-membership ()
  "Filtering or going back after a delete never brings the tag back."
  (gnosis-test-dashboard-owner--with-databases
    (gnosis-dashboard-output-tags '("tag" "TAG"))
    (let ((case-fold-search nil)) (gnosis-dashboard-filter-tags "^tag$"))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
      (call-interactively (local-key-binding (kbd "d"))))
    (should-not gnosis-dashboard-tags-current)
    (should-not tabulated-list-entries)
    (call-interactively (local-key-binding (kbd "q")))
    (should (equal '("TAG") gnosis-dashboard-tags-current))
    (should (equal '("TAG") (mapcar #'car tabulated-list-entries)))
    (gnosis-dashboard-filter-tags "tag")
    (should (equal '("TAG") gnosis-dashboard-tags-current))))

(ert-deftest gnosis-dashboard-navigation-global-search ()
  "A global search opens the current database and drops the old one's history."
  (gnosis-test-dashboard-owner--with-databases
    (gnosis-dashboard-output-themata '(42 43))
    (gnosis-dashboard-filter-themata "Original")
    (setq gnosis-db successor-db gnosis-dir successor-dir)
    (gnosis-dashboard-search-thema "Successor")
    (should (equal '(42) gnosis-dashboard-themata-current-ids))
    (should (eq gnosis-dashboard--database successor-db))
    (should-not gnosis-dashboard--history)
    ;; Cards or a tag given outright need no view of their own.
    (with-temp-buffer (gnosis-dashboard-filter-themata "Successor" '(42)))
    (with-temp-buffer (gnosis-dashboard-tag-view-themata "tag"))
    (should (eq gnosis-dashboard--database successor-db))))

(ert-deftest gnosis-dashboard-navigation-history-owner ()
  "Back checks both current authority and the retained history's producer."
  (gnosis-test-dashboard-owner--with-databases
    (gnosis-dashboard-output-tags '("tag"))
    (call-interactively (local-key-binding (kbd "RET")))
    (let ((history gnosis-dashboard--history))
      (setq gnosis-db successor-db gnosis-dir successor-dir)
      (call-interactively (local-key-binding (kbd "g")))
      (should-not gnosis-dashboard--history)
      ;; Even a retained older snapshot cannot be restored into fresh B rows.
      (setq gnosis-dashboard--history history)
      (let ((before (gnosis-test-dashboard-owner--view)))
        (should-error (call-interactively (local-key-binding (kbd "q")))
                      :type 'user-error)
        (should (equal before (gnosis-test-dashboard-owner--view)))
        (should (eq history gnosis-dashboard--history))))))

(defun gnosis-test-dashboard-navigation--snapshot ()
  "Return rendered contents, membership, point, marks and navigation history."
  (list (gnosis-test-dashboard-owner--view) (point)
        (copy-tree tabulated-list-entries)
        (copy-sequence gnosis-dashboard-nodes-current-ids)
        (copy-tree gnosis-dashboard--history)))

(defun gnosis-test-dashboard-navigation--results (map key query)
  "Run the node command on KEY of MAP, answering QUERY."
  (let ((command (lookup-key map (kbd key))))
    (cl-letf (((symbol-function 'read-string) (lambda (&rest _) query))
              ((symbol-function 'completing-read) (lambda (&rest _) query)))
      ;; An "s" argument is not read through `read-string' in batch.
      (if (memq command '(gnosis-dashboard-nodes-search-by-title
                          gnosis-dashboard-nodes-search-by-content))
          (funcall command query)
        (call-interactively command)))))

(ert-deftest gnosis-dashboard-navigation-node-results ()
  "Each node command shows its nodes, and Back returns to the row before.
Finding nothing leaves the view, its marks and its history alone."
  (gnosis-test-dashboard-owner--with-databases
    (let ((gnosis-nodes-dir (expand-file-name "nodes/" gnosis-dir))
          (rows `((,gnosis-dashboard-nodes-mode-map "f" "n1" ("n2") "n2")
                  (,gnosis-dashboard-nodes-mode-map "b" "n2" ("n1") "n3")
                  (,gnosis-dashboard-nodes-mode-map "t" "n2" (42) "n3")
                  (,gnosis-dashboard-nodes-mode-map "i" "n1" ("n3") "n3")
                  (,gnosis-dashboard-nodes-mode-map "d" "n1" ("n2") "n3")
                  (,gnosis-dashboard-nodes-search-map "C-t" "n1" ("n2") "n3" "Two")
                  (,gnosis-dashboard-nodes-filter-map "C-t" "n1" ("n2") "n3" "Two")
                  (,gnosis-dashboard-nodes-search-map "c" "n1" ("n1" "n2" "n3") "n3" "Needle")
                  (,gnosis-dashboard-nodes-filter-map "c" "n1" ("n1") "n3" "Needle")
                  (,gnosis-dashboard-nodes-search-map "t" "n1" ("n1" "n2" "n3") "n3" "tag")
                  (,gnosis-dashboard-nodes-filter-map "t" "n1" ("n1") "n3" "tag"))))
      (gnosis-test-dashboard-navigation--node "n1" "One" "n2")
      (gnosis-test-dashboard-navigation--node "n2" "Two")
      (gnosis-test-dashboard-navigation--node "n3" "Isolated")
      (gnosis--insert-into 'thema-links '([42 "n2"]))
      (pcase-dolist (`(,map ,key ,from ,expected ,_ ,query) rows)
        (ert-info ((format "%s %s" (lookup-key map (kbd key)) key))
          ;; A filter searches the nodes shown, a search all of them.
          (if (and (eq map gnosis-dashboard-nodes-filter-map) (not (equal query "Two")))
              (gnosis-dashboard-output-nodes '("n1"))
            (gnosis-dashboard-output-nodes))
          (setq gnosis-dashboard--history nil)
          (gnosis-dashboard--goto-id from)
          (gnosis-test-dashboard-navigation--results map key query)
          (should (equal expected
                         (sort (mapcar #'car tabulated-list-entries)
                               (lambda (a b) (string< (format "%s" a) (format "%s" b))))))
          (call-interactively (key-binding (kbd "q")))
          (should (equal from (tabulated-list-get-id)))
          (should-not gnosis-dashboard--history)))
      ;; Now every node is linked, the only linked card suspended.
      (gnosis-test-dashboard-navigation--node "n3" "Isolated" "n1")
      (gnosis-toggle-suspend-themata '(42) 1 t)
      (pcase-dolist (`(,map ,key ,_ ,_ ,from ,query) rows)
        (ert-info ((format "nothing for %s" (lookup-key map (kbd key))))
          (gnosis-dashboard-output-nodes)
          (gnosis-dashboard--goto-id from)
          (call-interactively (key-binding (kbd "m")))
          (gnosis-dashboard--goto-id from)
          (gnosis-dashboard--push-current-view)
          (let ((before (gnosis-test-dashboard-navigation--snapshot)))
            (gnosis-test-dashboard-navigation--results map key (and query "Missing %s"))
            (should (equal before (gnosis-test-dashboard-navigation--snapshot)))))))))

(provide 'gnosis-test-dashboard-navigation)
;;; gnosis-test-dashboard-navigation.el ends here
