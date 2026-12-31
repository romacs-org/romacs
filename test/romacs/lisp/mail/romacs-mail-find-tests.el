;;; romacs-mail-find-tests.el --- Mail query completion tests -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'romacs-mail-find)
(require 'romacs-complete)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-mail-buffer-test-support))

(ert-deftest romacs-mail-find-completes-address-group-members ()
  "An address replaces just the member at point, keeping the group and its key."
  (romacs-mail-test-buffers--excursion
    (pcase-dolist (`(,query ,request ,expected)
                   '(("from:(an|n or bob) tag:x" ("from" "an") "from:(ax@example.org or bob) tag:x")
                     ("to:(dev OR (an|n and kim))" ("to" "an") "to:(dev OR (<ax@lab> and kim))")
                     ("from:(\"An|n\"\"bob\")" ("from" "An") "from:(\"ax@example.org\" \"bob\")")
                     ("to:(dev OR |)" ("to" "") "to:(dev OR <ax@lab>)")
                     ("-From:((bob) and not \"Ann (Ex|ample)\")" ("from" "Ann (Ex") "-From:((bob) and not \"ax@example.org\")")
                     ("from:(ann or| bob)" nil nil)
                     ("to:(ann) fr|" nil "to:(ann) from:")))
      (with-temp-buffer
        (let* ((at (string-search "|" query)) (before (substring query 0 at)) (after (substring query (1+ at)))
               (table (romacs-mail-find--table)) (asked nil)
               (completion-styles '(romacs-mail-find--style)))
          (cl-letf (((symbol-function 'romacs-mail-request)
                     (lambda (_ params answer)
                       (setq asked (list (gethash "field" params) (gethash "text" params)))
                       (let* ((address (if (equal (car asked) "to") "ax@lab" "ax@example.org"))
                              (person (romacs-agent-rpc-object "name" "Ann (Example)" "address" address)))
                         (funcall answer (romacs-agent-rpc-object "addresses" (vector person)) nil)))))
            (all-completions before table)
            (let* ((all (completion-all-completions (concat before after) table nil at))
                   (end (cdr (completion-boundaries before table nil after)))
                   (result (and all (concat (substring before 0 (cdr all)) (car all) (substring after end)))))
              (should (equal (list query asked result) (list query request expected)))
              (when request
                (let* ((meta (completion-metadata before table nil))
                       (rows (funcall (completion-metadata-get meta 'affixation-function) (list (car all)))))
                  (should (string-prefix-p "Ann (Example)" (cadar rows))))))))))))

(ert-deftest romacs-mail-find-keeps-the-terms-beside-it ()
  "Inserting an address must not join it to the next name or operator, in a
group or outside of one."
  (romacs-mail-test-buffers--excursion
    (pcase-dolist (`(,query ,key ,typed ,address ,expected)
                   '(("from:(\"An|n\"or bob)" "from" "An" "ax@example.test" "from:(\"ax@example.test\"or bob)")
                     ("to:(dev or\"An|n\")" "to" "An" "ax@lab" "to:(dev or\"<ax@lab>\")")
                     ("to:(dev or\"An|n\")" "to" "An" "\"a x\"@lab" "to:(dev or\"<\\\"a x\\\"@lab>\")")
                     ("from:(\"An|n\"\"bob\")" "from" "An" "ax@example.test" "from:(\"ax@example.test\" \"bob\")")
                     ("to:(\"Ann Example Name|\" or bob)" "to" "Ann Example Name" "a@b.c" "to:(\"a@b.c\" or bob)")
                     ("from:(ann o|r bob)" "from" "o" "oscar@example.org" "from:(ann or bob)")
                     ("to:(ann an|d bob)" "to" "an" "andrew@example.org" "to:(ann and bob)")
                     ("-From:((nO|t ann) or bob)" "from" "nO" "noa@example.org" "-From:((nOt ann) or bob)")
                     ("from:(ann o|r" "from" "o" "oscar@example.org" "from:(ann or")
                     ("from:(|test or bob)" "from" "" "ax@example.test" "from:(test or bob)")
                     ("from:(ann or |bob)" "from" "" "ax@example.test" "from:(ann or bob)")
                     ("from:(\"An|n\"test\"bob\")" "from" "An" "ax@example.test" "from:(\"ax@example.test\" test\"bob\")")
                     ("from:(\"An|n\"\" bob\")" "from" "An" "ax@example.test" "from:(\"Ann\"\" bob\")")
                     ("from:\"An|n\"or to:nobody" "from" "An" "ax@example.test" "from:\"ax@example.test\"or to:nobody")
                     ;; Point is before the quotes: they are of the term all the same.
                     ("from:|\"Ann\"or to:nobody" "from" "" "ax@example.test" "from:\"ax@example.test\"or to:nobody")
                     ("from:|\"Ann\"\"bob\"" "from" "" "ax@example.test" "from:\"ax@example.test\" \"bob\"")
                     ("from:(|\"Ann\"or bob)" "from" "" "ax@example.test" "from:(\"Ann\"or bob)")
                     ("-To:\"An|n\"or bob" "to" "An" "ax@lab" "-To:\"<ax@lab>\"or bob")
                     ("from:\"An|n\"\"bob\"" "from" "An" "ax@example.test" "from:\"ax@example.test\" \"bob\"")
                     ("from:An|n\"bob\"" "from" "An" "\"a x\"@lab" "from:\"<\\\"a x\\\"@lab>\" \"bob\"")
                     ("tag:x |to:bob" "to" "bob" "bob@example.test" "tag:x to:bob")
                     ("from:An| to:bob" "from" "An" "ax@example.test" "from:ax@example.test to:bob")))
      (with-temp-buffer
        (let ((minibuffer-completion-table (romacs-mail-find--table))
              (minibuffer-completion-predicate nil)
              (completion-styles '(romacs-mail-find--style)))
          (setq romacs-mail-find--people (make-hash-table :test #'equal))
          (puthash (cons key typed) (vector (romacs-agent-rpc-object "name" "Ann" "address" address))
                   romacs-mail-find--people)
          (insert query)
          (search-backward "|")
          (delete-char 1)
          (romacs-complete--update)
          (romacs-complete-insert)
          (should (equal (buffer-string) expected)))))))

;; Red when a term typed whole is offered still: the box with it is over the
;; first thread found, and taking it changes nothing.
(ert-deftest romacs-mail-find-offers-nothing-for-a-finished-term ()
  (romacs-mail-test-buffers--excursion
    (cl-letf (((symbol-function 'romacs-mail-known-tags) (lambda () '("inbox" "sent" "sent-old"))))
      (pcase-dolist (`(,query . ,offered)
                     '(("tag:inbo|" "tag:inbox") ("tag:inbox|") ("-tag:in|box") ("tag:inbox| or tag:x")
                       ("tag:sent|" "tag:sent" "tag:sent-old") ("tag:sent-old|")
                       ("from:ax@example.org|") ("from:(ax@example.org| or bob)") ("from:Ann|" "from:ax@example.org")
                       ;; What closes a term starts none: field names come after a blank or a parenthesis that opens.
                       ("(tag:inbox) and (harbor)|") ("from:(ann or bob)|") ("((tag:x)|)") ("\"two words\"|") ("tag:\"inbox\"|") ("subject:\"a)\"|")
                       ("(harbor) f|" "from:" "folder:") ("(f|" "from:" "folder:") ("(harbor)f|" "from:" "folder:")))
        (with-temp-buffer
          (let ((minibuffer-completion-table (romacs-mail-find--table)) (minibuffer-completion-predicate nil)
                (completion-styles '(romacs-mail-find--style)))
            (cl-letf (((symbol-function 'romacs-mail-request)
                       (lambda (_ _ answer)
                         (funcall answer (romacs-agent-rpc-object
                                          "addresses" (vector (romacs-agent-rpc-object "name" "Ann" "address" "ax@example.org")))
                                  nil))))
              (insert query)
              (search-backward "|")
              (delete-char 1)
              ;; The second time people are there.
              (dotimes (_ 2) (romacs-complete--update) (setq romacs-complete--input nil))
              (should (equal (cons query (append romacs-complete--candidates nil)) (cons query offered))))))))))

;; Red when a key that is offered is not in the colour it has once typed, or what it
;; takes stands elsewhere as others come into view.
(ert-deftest romacs-mail-find-offers-keys-as-they-are-typed ()
  (cl-flet ((rows (keys) (romacs-mail-find--rows keys nil "")))
    (let ((all (rows (mapcar #'car romacs-mail-find--keywords))))
      (dolist (row all) (should (eq (get-text-property 0 'face (car row)) 'romacs-ui-accent)))
      (should (equal (rows '("from:" "to:")) (take 2 all))))))

(ert-deftest romacs-mail-find-term-completion-trailing-space ()
  "Completing a finished mail term at EOL adds a space; prefixes, closing
delimiters, and mid-query terms do not."
  (romacs-mail-test-buffers--excursion
    (cl-letf (((symbol-function 'romacs-mail-known-tags) (lambda () '("my tag" "inbox"))))
      (pcase-dolist (`(,query ,people ,expected-text ,expected-point)
                     '(("from:|" (("from" "" "Ann" "ax@example.org")) "from:ax@example.org " 21)
                       ("fr|" nil "from:" 6)
                       ("tag:\"x\"fr|" nil "tag:\"x\"from:" 13)
                       ("tag:\"my|" nil "tag:\"my tag\" " 14)
                       ("from:(ann or bo|b)" (("from" "bo" "Bob" "bob@example.org")) "from:(ann or bob@example.org)" 29)
                       ("from:(ali| or bob)" (("from" "ali" "Alice" "alice@example.org")) "from:(alice@example.org or bob)" 24)
                       ("from:An| to:bob" (("from" "An" "Ann" "ax@example.test")) "from:ax@example.test to:bob" 21)))
        (with-temp-buffer
          (let ((minibuffer-completion-table (romacs-mail-find--table))
                (minibuffer-completion-predicate nil)
                (completion-styles '(romacs-mail-find--style)))
            (setq romacs-mail-find--people (make-hash-table :test #'equal))
            (pcase-dolist (`(,key ,typed ,name ,addr) people)
              (puthash (cons key typed) (vector (romacs-agent-rpc-object "name" name "address" addr))
                       romacs-mail-find--people))
            (insert query)
            (search-backward "|")
            (delete-char 1)
            (romacs-complete--update)
            (romacs-complete-insert)
            (ert-info (query)
              (should (equal (buffer-string) expected-text))
              (should (= (point) expected-point)))))))))

(ert-deftest romacs-mail-find-prefix-ret-drills-down-and-compose-has-no-space ()
  "RET on prompt submits typed text; <down> RET on a prefix stays open;
Compose recipient completion adds no trailing space."
  (romacs-mail-test-buffers--excursion
    (require 'romacs-mail-address)
    (let ((people (make-hash-table :test #'equal)))
      (puthash (cons "from" "An")
               (vector (romacs-agent-rpc-object "name" "Ann" "address" "ax@example.org"))
               people)
      (cl-letf (((symbol-function 'frame-creation-function) #'romacs--create-frame))
        (unwind-protect
            (progn
              (romacs-complete-mode 1)
              (let ((executing-kbd-macro t) (unread-command-events (listify-key-sequence "fr\r")))
                (should (equal (romacs-mail-find-read-query "Find: ") "fr")))
              (minibuffer-with-setup-hook (lambda () (setq romacs-mail-find--people people))
                (let ((executing-kbd-macro t)
                      (unread-command-events (listify-key-sequence (vconcat "fr" [down ?\r] "An" [down ?\r]))))
                  (should (equal (romacs-mail-find-read-query "Find: ") "from:ax@example.org")))))
          (romacs-complete-mode -1))))
    (with-temp-buffer
      (let* ((names (make-hash-table :test #'equal))
             (minibuffer-completion-table (romacs-mail-address--table names))
             (minibuffer-completion-predicate nil)
             (completion-styles '(romacs-mail-find--style)))
        (setq romacs-mail-find--people (make-hash-table :test #'equal))
        (puthash (cons nil "An") (vector (romacs-agent-rpc-object "name" "Ann" "address" "ax@example.org"))
                 romacs-mail-find--people)
        (insert "An")
        (romacs-complete--update)
        (romacs-complete-insert)
        (should (equal (buffer-string) "ax@example.org"))))))

(provide 'romacs-mail-find-tests)
;;; romacs-mail-find-tests.el ends here
