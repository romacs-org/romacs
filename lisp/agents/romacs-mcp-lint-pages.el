;;; romacs-mcp-lint-pages.el --- Pure lint reply paging -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Size each page for the outer MCP envelope as well as the inner JSON.
;; Split oversized findings at UTF-8 boundaries so clients can reassemble them.

;;; Code:
(defconst romacs-mcp-lint-pages--overhead (+ 1024 512)
  "Reserve the maximum encoded RPC id plus envelope, page fields and cursor.")

(defalias 'romacs-mcp-lint-pages--decode
  (if (coding-system-p 'utf-8)
      (lambda (bytes) (decode-coding-string bytes 'utf-8))
    'string-as-multibyte)
  "Decode UTF-8 JSON bytes even in a bare worker without coding systems.")

(defun romacs-mcp-lint-pages--fragments (bytes budget pages)
  "Prepend UTF-8 finding BYTES to PAGES within BUDGET after two JSON escapes.
Each quote or backslash costs four bytes.  JSON has no raw control bytes."
  (let ((start 0)
        (size (length bytes))
        (step (/ budget 4)))
    (while (< start size)
      (let ((end (min size (+ start step))))
        (while (and (< end size) (= (logand (aref bytes end) #xc0) #x80))
          (setq end (1- end)))
        (push (list :findings [] :truncated :false
                    :fragment (romacs-mcp-lint-pages--decode (substring bytes start end))
                    :moreFragment (if (< end size) t :false))
              pages)
        (setq start end)))
    pages))

(defun romacs-mcp-lint-pages--encode (pages token)
  "Encode reversed PAGES with TOKEN and the next page number."
  (let* ((index (length pages))
         (result (make-vector index nil)))
    (dolist (page pages result)
      (when (< index (length result))
        (setq page (plist-put page :nextCursor (format "%s:%d" token index))))
      (setq index (1- index))
      (aset result index (romacs-mcp-lint-pages--decode (json-serialize page))))))

(defun romacs-mcp-lint-pages--group (pending)
  "Package reversed PENDING findings in report order."
  (list :findings (vconcat (nreverse pending)) :truncated :false))

(defun romacs-mcp-lint-pages (report token wire-limit)
  "Return a vector of decoded JSON pages for lint REPORT under WIRE-LIMIT.
Use the caller's 64-hex TOKEN and next page index for continuation.
Join consecutive fragment strings through moreFragment=false before
parsing the resulting JSON as one finding."
  (let* ((budget (- wire-limit romacs-mcp-lint-pages--overhead))
         (items (plist-get report :findings))
         (used 0) pages pending)
    (when (< budget 16)
      (error "Lint wire limit too small: %d" wire-limit))
    (dotimes (i (length items))
      (let* ((item (aref items i))
             (bytes (json-serialize item))
             (text (romacs-mcp-lint-pages--decode bytes))
             (cost (- (string-bytes (json-serialize text)) 2)))
        (when (and pending (> (+ used 1 cost) budget))
          (push (romacs-mcp-lint-pages--group pending) pages)
          (setq pending nil used 0))
        (if (> cost budget)
            (setq pages (romacs-mcp-lint-pages--fragments bytes budget pages))
          (setq used (+ used (if pending 1 0) cost))
          (push item pending))))
    (when (or pending (null pages))
      (push (romacs-mcp-lint-pages--group pending) pages))
    (romacs-mcp-lint-pages--encode pages token)))

(provide 'romacs-mcp-lint-pages)
;;; romacs-mcp-lint-pages.el ends here
