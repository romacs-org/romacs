;;; romacs-agent-library-tests.el --- Library MCP workflows -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Code:

(require 'ert)
(require 'romacs-agent-test-state)
(require 'library-ui-tests)
(require 'cl-lib)
(require 'library)
(require 'romacs-agent-tools)
(require 'romacs-agent-rows)

;; Exercise registration before chat loads even if another suite loaded chat first.
(let ((features (remq 'romacs-agent-rows features)))
  (load "romacs-agent-operations" nil t))

(defun romacs-agent-library-tests--request (&rest pairs)
  "Invoke the registered tool with argument PAIRS, including schema validation."
  (let* ((tool (alist-get "library" (romacs-mcp--available-tools) nil nil #'equal))
         (args (apply #'romacs-mcp--object pairs)))
    (should tool)
    (romacs-mcp--arguments (plist-get tool :schema) args)
    (funcall (plist-get tool :handler) args)))

(defun romacs-agent-library-tests--answer (&rest pairs)
  "Read the MCP result of PAIRS as a client does."
  (let ((value (apply #'romacs-agent-library-tests--request pairs)))
    (when (eq (car-safe value) 'romacs-mcp--deferred)
      (let (done)
        (unwind-protect
            (progn
              (dotimes (_ 100) (unless done (setq done (funcall (cadr value)))))
              (should done))
          (when (nth 3 value) (funcall (nth 3 value))))
        (setq value (car done))))
    (json-parse-string (gethash "text" (aref (gethash "content" (romacs-mcp--result value nil t)) 0)))))

(defmacro romacs-agent-library-tests--catalog (&rest body)
  "Run BODY with a private catalog."
  (declare (indent 0))
  `(let* ((dir (make-temp-file "agent-library" t))
          (library-database (expand-file-name "library.sqlite" dir))
          (library--connection nil))
     (unwind-protect (progn ,@body)
       (when library--connection (sqlite-close (cdr library--connection)))
       (delete-directory dir t))))

(ert-deftest romacs-agent-library-help-keeps-the-query-language ()
  (let* ((tools (romacs-mcp--tool-list))
         (help (gethash "description" (seq-find (lambda (tool) (equal (gethash "name" tool) "library")) tools))))
    (dolist (term '("type:book" "tag:" "year:>" "year:2015.." "is:" "in:" "negates" "document_read" "film"))
      (should (string-search term help)))))

(ert-deftest romacs-agent-library-add-still-accepts-own-types-and-untitled-items ()
  (library-ui-tests--with (library-ui-tests--books 2)
    (library-ui-tests--keys "a demo:zine RET Zine RET zine RET")
    (should (eq (plist-get (library-item "demo:zine") :type) 'zine))
    (library-ui-tests--keys "a local.pdf RET RET RET")
    (should (library-item (expand-file-name "local.pdf")))
    (library-ui-tests--keys "a demo:blank RET RET RET")
    (should (equal (plist-get (library-item "demo:blank") :title) ""))
    (let* ((prompts 0)
           (minibuffer-setup-hook (cons (lambda () (cl-incf prompts)) minibuffer-setup-hook))
           (err (should-error (library-ui-tests--keys "a RET") :type 'user-error)))
      (should (= prompts 1))
      (should-not (string-search "full" (error-message-string err))))))

(ert-deftest romacs-agent-library-tag-refreshes-a-filtered-screen-after-empty-macro-answers ()
  (library-ui-tests--with (library-ui-tests--books 2 :tags '("topic"))
    (library-ui-tests--keys "/ tag:topic RET")
    (let ((person (should-error (library-ui-tests--keys "t RET RET") :type 'user-error))
          (agent (should-error (romacs-agent-library-tests--answer "action" "tag" "id" "demo:book-002")
                               :type 'user-error)))
      (should (string-prefix-p (error-message-string person) (error-message-string agent))))
    (should (equal (library-ui-tests--result-count) '(2)))
    (romacs-agent-library-tests--answer "action" "tag" "id" "demo:book-002" "remove" ["topic"])
    (library-ui-tests--settle)
    (should (equal (library-ui-tests--result-count) '(1)))
    (should (equal (library-ui-tests--selected) "Book 001"))
    (romacs-agent-library-tests--answer "action" "add" "path" "Gray Atlas" "title" "Atlas" "tags" ["topic"])
    (library-ui-tests--settle)
    (should (equal (library-ui-tests--result-count) '(2)))
    (should (equal (library-ui-tests--selected) "Book 001"))))

(ert-deftest romacs-agent-library-home-path-and-type-case-find-the-same-item ()
  (romacs-agent-library-tests--catalog
    (let* ((short "~/Shelf/kidney.pdf") (full (expand-file-name short))
           (book (romacs-agent-library-tests--answer
                  "action" "add" "path" full "title" "Kidney" "type" "Paper"))
           (tagged (romacs-agent-library-tests--answer "action" "tag" "id" short "add" ["study"]))
           (again (romacs-agent-library-tests--answer "action" "add" "path" short "title" "Another"))
           (all (romacs-agent-library-tests--answer "action" "search"))
           (found (romacs-agent-library-tests--answer "action" "search" "query" "type:paper tag:study")))
      (should (equal (gethash "id" book) (gethash "id" tagged)))
      (should (equal full (gethash "path" again)))
      (should (= (gethash "count" all) 1))
      (should (= (gethash "count" found) 1))
      (should (equal (gethash "id" book) (gethash "id" (aref (gethash "items" found) 0)))))))

(ert-deftest romacs-agent-library-add-prefers-the-exact-path-in-an-old-catalog ()
  (romacs-agent-library-tests--catalog
    (let* ((short "~/Shelf/") (full (expand-file-name short)))
      ;; A literal home path predates expansion on add.
      (library--write-entry (library-scan-entry (list short "Old") '(nil)))
      (let* ((old (library-id short))
             (again (romacs-agent-library-tests--answer "action" "add" "path" full "title" "New")))
        (should (equal old (gethash "id" again)))
        (should (equal old (library-id full)))
        ;; Some catalogs already have both spellings.
        (library--write-entry (library-scan-entry (list full "Second") '(nil)))
        (should-not (equal old (library-id full)))
        (should (equal old (library-id short)))
        (romacs-agent-library-tests--answer "action" "add" "path" short "title" "Again" "tags" ["old"])
        (romacs-agent-library-tests--answer "action" "tag" "id" full "add" ["new"])
        (should (equal (library-own-tags old) '("old")))
        (should (equal (library-own-tags (library-id full)) '("new")))))))

(ert-deftest romacs-agent-library-a-file-and-a-folder-of-one-name-are-two-items ()
  (romacs-agent-library-tests--catalog
    (let* ((file "/Shelf/Atlas") (folder "/Shelf/Atlas/") (old (library-add file "Old file"))
           (new (romacs-agent-library-tests--answer "action" "add" "path" folder "title" "Course" "tags" ["new"])))
      (should-not (equal old (gethash "id" new)))
      (should-not (library-own-tags old))
      (library-add "/Shelf/Course/" "Course")
      (dolist (call '(("get" "id") ("open" "id") ("tag" "id" "add" ["x"]) ("add" "path" "title" "Again")))
        (let ((err (should-error (apply #'romacs-agent-library-tests--answer
                                        "action" (car call) (cadr call) "/Shelf/Course" (cddr call))
                                 :type 'user-error)))
          (should (string-search "/Shelf/Course/" (error-message-string err)))))
      (should-not (library-own-tags (library-id "/Shelf/Course/")))
      (should-not (library-item "/Shelf/Course")))))

(ert-deftest romacs-agent-library-own-tag-the-folder-also-gives-can-be-given-up ()
  (romacs-agent-library-tests--catalog
    (let* ((library-subjects '(("anatomy"))) (id (library-add "demo:one" "Anatomy" :tags '("anatomy"))))
      (should (equal (library-own-tags id) '("anatomy")))
      (let ((item (romacs-agent-library-tests--answer "action" "tag" "id" id "remove" ["anatomy"])))
        (should (equal (gethash "tags" item) ["anatomy"])))
      (should-not (library-own-tags id))
      (should-error (romacs-agent-library-tests--answer "action" "tag" "id" id "remove" ["anatomy"]) :type 'user-error)
      (dolist (tags '([" "] ["study" " "]))
        (should-error (romacs-agent-library-tests--answer "action" "tag" "id" id "add" tags) :type 'user-error))
      (should-not (library-own-tags id)))))

(ert-deftest romacs-agent-library-refused-folder-tag-leaves-personal-tags-alone ()
  (romacs-agent-library-tests--catalog
    (let* ((library-subjects '(("anatomy")))
           (id (library-add "demo:one" "Anatomy" :tags '("review"))))
      (should-error (romacs-agent-library-tests--answer
                     "action" "tag" "id" id "add" ["focus"] "remove" ["review" "anatomy"])
                    :type 'user-error)
      (should (equal (library-own-tags id) '("review"))))))

(ert-deftest romacs-agent-library-catalog ()
  "Add and retag a book, then retrieve the hit from a partly unknown query."
  (romacs-agent-library-tests--catalog
    (let ((err (should-error (romacs-agent-library-tests--answer
                              "action" "tag" "id" "/missing.pdf" "add" ["old"]) :type 'user-error)))
      (should (string-search "Use add" (error-message-string err))))
    (should-error (romacs-agent-library-tests--answer "action" "add" "path" "  " "title" "Blank") :type 'user-error)
    (should-error (romacs-agent-library-tests--answer
                   "action" "add" "path" "New" "title" "New" "tags" ["old" " "]) :type 'user-error)
    (should-not (library-item "New"))
    (let* ((book (romacs-agent-library-tests--answer
                  "action" "add" "path" "Gray Atlas" "title" "Title"
                  "type" "book" "tags" ["old"] "author" "Smith" "year" 2014))
           (id (gethash "id" book))
           (after (romacs-agent-library-tests--answer
                   "action" "tag" "id" id "add" ["focus"] "remove" ["old"]))
           (page (romacs-agent-library-tests--answer
                  "action" "search" "query" "smith type:book year:2010..2015 tag:focus tag:unknown"))
           (hit (aref (gethash "items" page) 0))
           (read (romacs-agent-library-tests--answer "action" "get" "id" (gethash "path" hit))))
      (should (equal "Gray Atlas" (gethash "path" book)))
      (should (equal ["old"] (gethash "tags" book)))
      (should (equal ["focus"] (gethash "tags" after)))
      (should (equal ["tag:unknown"] (gethash "unknown" page)))
      (should (equal id (gethash "id" hit)))
      (should (equal id (gethash "id" read)))
      (should (equal ["focus"] (gethash "tags" read))))))

(ert-deftest romacs-agent-library-a-running-search-says-it-advances ()
  (romacs-agent-library-tests--catalog
    (dotimes (i 9) (library-add (format "item%d" i) "Twin"))
    (should (plist-get (library-search-page (library-search nil 9)) :progress))))

(ert-deftest romacs-agent-library-search-resumes-after-sparse-slice ()
  "No early EOF on an empty slice, and no skipped hit on the next page."
  (romacs-agent-library-tests--catalog
    (dolist (limit '(0 51))
      (should-error (romacs-agent-library-tests--request "action" "search" "limit" limit) :type 'user-error))
    (library-add "first" "Absent")
    (let* ((id (library-add "a" "Found" :type 'book :place '((page . 7))))
           (_ (library-add "b" "Found" :type 'book))
           (library--stretch 1) (library--budget 0)
           (page (romacs-agent-library-tests--answer "action" "search" "query" "found" "limit" 1))
           (item (aref (gethash "items" page) 0))
           (next (romacs-agent-library-tests--answer
                  "action" "search" "query" "found" "cursor" (gethash "next" page))))
      (should (equal "a" (gethash "path" item)))
      (should (equal id (gethash "id" item)))
      (should (equal "p. 7" (gethash "place" item)))
      (let ((entry (romacs-agent-library-tests--answer "action" "get" "id" id)))
        (should (string-search (concat "library:" id "::page=7") (gethash "link" entry))))
      (should (string-search (concat "[[library:" id) (gethash "link" item)))
      (should (equal "b" (gethash "path" (aref (gethash "items" next) 0))))
      (should-not (gethash "next" next)))))

(ert-deftest romacs-agent-library-wire-cut ()
  "Resume after the last delivered item when the whole query fit one page."
  (romacs-agent-library-tests--catalog
    ;; A synchronous reader can omit both the initial limit and :count.
    (let ((operations (copy-sequence operations)) (romacs-mcp--output-limit 10500))
      (eval '(defun shelf-list (&optional limit)
               "List titles."
               (declare (operation library (limit integer) :reads t))
               (list :items (make-vector (or limit 20) (make-string 600 ?x)))) t)
      (let ((page (romacs-agent-library-tests--answer "action" "list")))
        (should (< 0 (length (gethash "items" page)) 20))))
    (let ((title (make-string 600 ?x)))
      (dotimes (i 20) (library-add (format "item%02d" i) title :type 'paper)))
    (let* ((romacs-mcp--output-limit 10500)
           (one (romacs-agent-library-tests--answer "action" "search" "limit" 20))
           (n (gethash "count" one)))
      (should (< 0 n 20))
      (should (gethash "next" one))
      (let ((two (romacs-agent-library-tests--answer "action" "search" "cursor" (gethash "next" one))))
        (should (equal (format "item%02d" n) (gethash "path" (aref (gethash "items" two) 0))))))))

(ert-deftest romacs-agent-library-a-name-cannot-claim-the-current-buffer ()
  (romacs-agent-library-tests--catalog
    (let* ((default-directory (file-name-as-directory dir)) (id (library-add "Gray Atlas" "Atlas")) told)
      ;; A missing file and a file beside this buffer are both unrelated.
      (dolist (beside '(nil t))
        (when beside (with-temp-file "Gray Atlas" (insert "Week 1\nWeek 2\n")))
        (let ((agent (should-error (romacs-agent-library-tests--answer "action" "open" "id" id))))
          (setq told nil)
          (library-open id nil (lambda (&rest result) (setq told result)))
          (should-not (car told))
          (should (string-prefix-p (cadr told) (error-message-string agent)))
          (should (string-search "open(id, fields?)" (error-message-string agent)))))
      (should-not library--item)
      (should-not (plist-get (library-item id) :opened))
      ;; The same file is a valid target when the saved place names it.
      (let* ((file (expand-file-name "Gray Atlas"))
             (week (library-add "seminar:week-2" "Week 2" :place `((filename . ,file) (position . 8)))))
        (save-window-excursion
          (unwind-protect
              (progn
                (romacs-agent-library-tests--answer "action" "open" "id" week)
                (should (eq (window-buffer) (get-file-buffer file)))
                (should (= (window-point) 8))
                (romacs-agent-library-tests--answer "action" "open" "id" week "fields" "position=3")
                (should (= (window-point) 3))
                (should (equal (car (buffer-local-value 'library--item (window-buffer))) week)))
            (when-let* ((buffer (get-file-buffer file))) (kill-buffer buffer))))))))

(defun romacs-agent-library-tests--finish-open ()
  "Deliver the worker callback outside the agent's guarded poll."
  (with-timeout (90 (ert-fail "Library open did not finish"))
    (while (not (library--request-done library--awaited))
      (isolate-poll)
      (sit-for 0.01))))

(ert-deftest romacs-agent-library-file-vanishing-after-probe-is-not-tracked ()
  (romacs-agent-library-tests--catalog
    (let ((isolate-boot 'source) (file (expand-file-name "gone.txt" dir)) told)
      (with-temp-file file (insert "Here"))
      (let ((id (library-add file "Gone")))
        (library-open id nil (lambda (&rest result) (setq told result))
                      (lambda () (delete-file file) t))
        (romacs-agent-library-tests--finish-open)
        (should-not (file-exists-p file))
        (should (and (null (car told)) (stringp (cadr told))))
        (should-not library--item)
        (should-not (plist-get (library-item id) :opened))))))

(ert-deftest romacs-agent-library-manual-and-url-reach-their-viewers ()
  (romacs-agent-library-tests--catalog
    (save-window-excursion
      (dolist (item '(("info:(x)Top" ((handler . Info-bookmark-jump) (info-node . "Top"))) ("https://example.org/a" nil)))
        (with-temp-buffer
          (let* ((buffer (current-buffer)) seen (viewer (lambda (_) (setq seen t) (set-buffer buffer)))
                 (id (library-add (car item) "Item" :place (cadr item))) shown)
            (cl-letf (((symbol-function 'Info-bookmark-jump) viewer)
                      ((symbol-function 'romacs-browser-bookmark-jump) viewer))
              (library-open id nil (lambda (opened _) (setq shown opened))))
            (should seen)
            (should (eq shown buffer))))))))

(ert-deftest romacs-agent-library-late-open-may-ask-only-for-a-person ()
  (romacs-agent-library-tests--catalog
    (let ((isolate-boot 'source) (file (expand-file-name "book.txt" dir)) (prompts 0) shown)
      (with-temp-file file (insert "A sample"))
      (let ((buffer (find-file-noselect file)) (id (library-add file "Test")))
        (unwind-protect
            (save-window-excursion
              (with-current-buffer buffer (goto-char (point-max)) (insert " with edits"))
              (with-temp-file file (insert "An external update on disk"))
              (set-file-times file (- (float-time) 60))
              (cl-letf (((symbol-function 'yes-or-no-p)
                         (lambda (&rest _) (if inhibit-interaction (signal 'inhibited-interaction nil) (cl-incf prompts) nil))))
                (let ((reply (romacs-agent-library-tests--request "action" "open" "id" id "fields" "position=1")))
                  (should-not (library--request-done library--awaited))
                  (romacs-agent-library-tests--finish-open)
                  (should (zerop prompts))
                  (should-error (funcall (cadr reply)) :type 'user-error)
                  (should (equal (with-current-buffer buffer (buffer-string)) "A sample with edits")))
                (library-open id "position=1" (lambda (opened _) (setq shown opened)))
                (romacs-agent-library-tests--finish-open)
                (should (> prompts 0))
                (should (eq shown buffer))))
          (with-current-buffer buffer (set-buffer-modified-p nil))
          (kill-buffer buffer))))))

(ert-deftest romacs-agent-library-cancel-owned-probe ()
  "A dropped MCP request cannot leave a late open or cancel another caller's."
  (romacs-agent-library-tests--catalog
    (let ((id (library-add "a" "Book")) pending cancelled)
      (cl-letf (((symbol-function 'library-open)
                 (lambda (_id _fields then) (setq pending then)))
                ((symbol-function 'library-open-cancel)
                 (lambda (then) (setq cancelled then))))
        (let ((request (romacs-agent-library-tests--request "action" "open" "id" id)))
          (should pending)
          (should-not (funcall (cadr request)))
          (funcall (nth 3 request))
          (should (eq pending cancelled)))
        (let ((request (romacs-agent-library-tests--request "action" "open" "id" id)))
          (funcall pending nil "Probe failed")
          (let ((message (error-message-string (should-error (funcall (cadr request)) :type 'user-error))))
            (should (string-search "Probe failed" message))
            (should (= 2 (length (split-string message (regexp-quote "open(id, fields?)")))))))))))

(ert-deftest romacs-agent-library-rows-hide-cursor ()
  "Chat shows the search terms and result titles without the resume key."
  (let* ((romacs-agent-rows (make-hash-table :test #'equal))
         (_ (load "romacs-agent-rows" nil t))
         (input (romacs-mcp--object "action" "search" "query" "type:book"
                                   "cursor" ["file" "key" "file"]))
         (output (json-serialize (romacs-mcp--object
                                  "items" (vector (romacs-mcp--object "title" "Anatomy"))
                                  "next" ["file" "key" "file"])))
         (texts (romacs-agent-rows-texts "mcp__romacs__library" input output))
         (body (romacs-agent-rows-details "library" input output)))
    (should (string-search "type:book" (plist-get texts :row)))
    (should (string-search "1" (plist-get texts :ended)))
    (should (string-search "Anatomy" body))
    (puthash "query" "" input)
    (puthash "id" "Atlas" input)
    (should (string-search "Atlas" (plist-get (romacs-agent-rows-texts "library" input output) :row)))
    (should-not (string-search "·  ·" (romacs-agent-operations--row "library" input output)))
    (should-not (string-search "file" (concat (plist-get texts :row)
                                             (plist-get texts :ended) body)))))

(provide 'romacs-agent-library-tests)
;;; romacs-agent-library-tests.el ends here
