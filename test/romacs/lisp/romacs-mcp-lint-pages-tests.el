;;; romacs-mcp-lint-pages-tests.el --- Lint reply paging -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Check page sizes against the encoded MCP reply and reconstruct findings.

;;; Code:
(require 'ert)
(require 'romacs-mcp)
(require 'romacs-mcp-lint-pages)

(defun romacs-mcp-lint-pages-tests--finding (message)
  (list :rule "unused" :level "warning" :file "α.el" :line 42
        :message message :symbol "β"))

(defun romacs-mcp-lint-pages-tests--roundtrip (findings limit)
  (let* ((romacs-mcp--output-limit limit)
         (id (make-string (- romacs-mcp--id-limit 2) ?x))
         (token (make-string 64 ?a))
         (pages (romacs-mcp-lint-pages
                 (list :findings findings :truncated :false) token limit))
         fragments result)
    (should (vectorp pages))
    (should (> (length pages) 0))
    (dotimes (i (length pages))
      (let* ((text (aref pages i))
             (wire (romacs-mcp--wire
                    (romacs-mcp--object "jsonrpc" "2.0" "id" id
                                        "result" (romacs-mcp--result text nil t)) t))
             (page (json-parse-string text :object-type 'plist)))
        (should (cdr wire))
        (should (<= (string-bytes (car wire)) limit))
        (should (eq (plist-get page :truncated) :false))
        (if (< (1+ i) (length pages))
            (should (equal (plist-get page :nextCursor) (format "%s:%d" token (1+ i))))
          (should-not (plist-member page :nextCursor)))
        (if-let* ((part (plist-get page :fragment)))
            (progn
              (should (equal (plist-get page :findings) []))
              (push part fragments)
              (unless (eq (plist-get page :moreFragment) t)
                (should (eq (plist-get page :moreFragment) :false))
                (push (json-parse-string (apply #'concat (nreverse fragments))
                                         :object-type 'plist) result)
                (setq fragments nil)))
          (should-not fragments)
          (mapc (lambda (item) (push item result)) (plist-get page :findings)))))
    (should-not fragments)
    (should (equal findings (vconcat (nreverse result))))
    pages))

(ert-deftest romacs-mcp-lint-pages-empty ()
  (should (= 1 (length (romacs-mcp-lint-pages-tests--roundtrip [] 2048)))))

(ert-deftest romacs-mcp-lint-pages-boundary ()
  (let* ((item (romacs-mcp-lint-pages-tests--finding (make-string 100 ?a)))
         (items (vector item item))
         (json (decode-coding-string (json-serialize items) 'utf-8))
         (limit (+ romacs-mcp-lint-pages--overhead
                   (- (string-bytes (json-serialize json)) 4))))
    (should (= 1 (length (romacs-mcp-lint-pages-tests--roundtrip items limit))))
    (should (= 2 (length (romacs-mcp-lint-pages-tests--roundtrip items (1- limit)))))
    (should-error (romacs-mcp-lint-pages (list :findings items) (make-string 64 ?a) 1))))

(ert-deftest romacs-mcp-lint-pages-many ()
  (let ((items (make-vector 3000 nil)))
    (dotimes (i (length items))
      (aset items i (list :rule "r" :level "info" :file "📄" :message (number-to-string i))))
    (should (> (length (romacs-mcp-lint-pages-tests--roundtrip
                        items romacs-mcp--output-limit)) 1))))

(ert-deftest romacs-mcp-lint-pages-fragments ()
  (let ((small (romacs-mcp-lint-pages-tests--finding "π"))
        (large (romacs-mcp-lint-pages-tests--finding
                (apply #'concat (make-list 400 "😀漢\n\t\"\\\\\\")))))
    (should (> (length (romacs-mcp-lint-pages-tests--roundtrip
                        (vector small large large small) 2048)) 10))))

(ert-deftest romacs-mcp-lint-pages-fresh-worker ()
  (let* ((item (romacs-mcp-lint-pages-tests--finding (make-string 50000 ?😀)))
         (items (vector item))
         (future (isolate-spawn 'romacs-mcp-lint-pages
                                (list :findings items :truncated :false)
                                (make-string 64 ?a) romacs-mcp--output-limit
                                :require '(romacs-mcp-lint-pages) :fresh t)))
    (should (equal (isolate-await future)
                   (romacs-mcp-lint-pages-tests--roundtrip items romacs-mcp--output-limit)))))

(provide 'romacs-mcp-lint-pages-tests)
;;; romacs-mcp-lint-pages-tests.el ends here
