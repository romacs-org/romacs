;;; romacs-agent-library-tests.el --- Library MCP workflows -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-rows)
(require 'romacs-agent-tools)
(require 'romacs-agent-rows)

(defun romacs-agent-library-tests--request (&rest pairs)
  "Invoke the registered tool with argument PAIRS, including schema validation."
  (let* ((tool (alist-get "library" romacs-mcp-tools nil nil #'equal))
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
  "Run BODY against a small catalog with one sparse slice."
  (declare (indent 0))
  `(let* ((features (cons 'library features))
          (item '(:id "a" :path "/a.pdf" :title "A" :type book :tags ("a")))
          (rows (romacs-rows-source
                 (lambda (_view anchor _n _land)
                   (pcase anchor
                     ('first '(:rows nil :last ("x" "/x") :more t))
                     ('(after nil "x" "/x") '(:rows (("/a.pdf" "a")) :last ("a" "/a.pdf") :more t))
                     ('(after "/a.pdf" "a" "/a.pdf") '(:rows (("/b.pdf" "b"))))))
                 :key (lambda (row &rest _) (reverse row)))))
     (cl-letf (((symbol-function 'library-query) (lambda (text) (list :text text)))
               ((symbol-function 'library-rows)
                (lambda (q) (should (equal "type:book" (plist-get q :text))) rows))
               ((symbol-function 'library-row-item)
                (lambda (row) (list :path (car row) :id (cadr row) :title (cadr row) :type 'book)))
               ((symbol-function 'library-item) (lambda (_id) item))
               ((symbol-function 'library-id) (lambda (&rest _) (ert-fail "Unexpected identify")))
               ((symbol-function 'library-link) (lambda (&rest _) (ert-fail "Unexpected citation")))
               ((symbol-function 'library-place-text) (lambda (_item) "p. 7")))
       ,@body)))

(ert-deftest romacs-agent-library-search-resumes-after-sparse-slice ()
  "No early EOF on a slice with no hits, and no skipped hit on the next page."
  (romacs-agent-library-tests--catalog
    (let* ((page (romacs-agent-library-tests--answer
                  "action" "search" "query" "type:book" "limit" 1))
           (item (aref (gethash "items" page) 0))
           (next (romacs-agent-library-tests--answer
                  "action" "search" "query" "type:book" "cursor" (gethash "next" page))))
      (should (equal "/a.pdf" (gethash "path" item)))
      (should (equal "a" (gethash "id" item)))
      (should (equal "p. 7" (gethash "place" item)))
      (should (string-search "[[library:a" (gethash "link" item)))
      (should (equal "/b.pdf" (gethash "path" (aref (gethash "items" next) 0))))
      (should-not (gethash "next" next)))))

(ert-deftest romacs-agent-library-cancel-owned-probe ()
  "A dropped MCP request cannot leave a late open or cancel another caller's."
  (romacs-agent-library-tests--catalog
    (let (pending cancelled)
      (cl-letf (((symbol-function 'library-open)
                 (lambda (_id _fields then) (setq pending then)))
                ((symbol-function 'library-open-cancel)
                 (lambda (then) (setq cancelled then))))
        (let ((request (romacs-agent-library-tests--request "action" "open" "id" "a")))
          (should pending)
          (should-not (funcall (cadr request)))
          (funcall (nth 3 request))
          (should (eq pending cancelled)))))))

(ert-deftest romacs-agent-library-rows-hide-cursor ()
  "Chat shows the search terms and result titles without the resume key."
  (let* ((input (romacs-mcp--object "action" "search" "query" "type:book"
                                   "cursor" ["file" "key" "file"]))
         (output (json-serialize (romacs-mcp--object
                                  "items" (vector (romacs-mcp--object "title" "Anatomy"))
                                  "next" ["file" "key" "file"])))
         (texts (romacs-agent-rows-texts "mcp__romacs__library" input output))
         (body (romacs-agent-rows-details "library" input output)))
    (should (string-search "type:book" (plist-get texts :row)))
    (should (string-search "1" (plist-get texts :ended)))
    (should (string-search "Anatomy" body))
    (should-not (string-search "file" (concat (plist-get texts :row)
                                             (plist-get texts :ended) body)))))

(provide 'romacs-agent-library-tests)
;;; romacs-agent-library-tests.el ends here
