;;; romacs-agent-markdown-tests.el --- Replies rendered as Markdown -*- lexical-binding: t; -*-
(require 'ert)
(require 'romacs-mcp)
(require 'romacs-test-socket)

(let ((romacs-mcp-call-function romacs-mcp-call-function)
      (romacs-mcp-tools (copy-alist romacs-mcp-tools)))
  (require 'romacs-agent))
(require 'romacs-agent-ui)

(defmacro romacs-agent-markdown-tests--with-chat (var &rest body)
  "BODY in a chat of a session VAR, its directory temporary."
  (declare (indent 1))
  `(let* ((dir (make-temp-file "romacs-agent-markdown" t))
          (,var (romacs-agent--make :id "11111111-2222-4333-8444-777777777777" :harness 'claude :state 'idle
                                    :title "chat" :dir dir :tools (make-hash-table :test #'equal))))
     (unwind-protect
         (with-temp-buffer
           (romacs-agent-chat-mode)
           (setq romacs-agent-ui--session ,var)
           ,@body)
       (delete-directory dir t))))

(defun romacs-agent-markdown-tests--stream (session text &optional chunk)
  "Draw TEXT as message m1's deltas of CHUNK characters, not yet ended."
  (let ((at 0) (seq 0) (chunk (or chunk 5)))
    (while (< at (length text))
      (romacs-agent-ui--draw session (list :type 'delta :text (substring text at (min (length text) (+ at chunk)))
                                           :message "m1" :seq (cl-incf seq))
                             (current-buffer))
      (setq at (+ at chunk)))))

(defun romacs-agent-markdown-tests--face (needle)
  (save-excursion
    (goto-char (point-min))
    (search-forward needle)
    (get-text-property (match-beginning 0) 'face)))

(defconst romacs-agent-markdown-tests--reply
  "## Plan\n\nRun `make` then **check**.\n\n```sh\nmake check\n```\n\n- one\n- two\n")

(ert-deftest romacs-agent-markdown-table-grid-keeps-cell-faces ()
  (let ((grid (car (romacs-markdown-table-grid "| Name | Cost |\n|---|---|\n| `ls` | **low** |\n" 40))))
    (should (equal (substring-no-properties grid) "Name   Cost\nls     low\n"))
    (let ((name (string-match "Name" grid)) (code (string-match "ls " grid)) (low (string-match "low" grid)))
      (should (memq 'romacs-markdown-table-header (ensure-list (get-text-property name 'face grid))))
      (should (memq 'romacs-markdown-code (ensure-list (get-text-property code 'face grid))))
      (should (memq 'romacs-markdown-strong (ensure-list (get-text-property low 'face grid)))))
    (should-not (romacs-markdown-table-grid "no table here" 40))))

;; A fallback font's emoji or dash is not as wide as its columns.
(ert-deftest romacs-agent-markdown-table-grid-holds-columns-after-uneven-glyphs ()
  (let* ((grid (car (romacs-markdown-table-grid "| K | Right | Left |\n|---|--:|---|\n| a | — | ✅ |\n| b | ❌ | — |\n" 40)))
         (stops (lambda (line)
                  (let ((at 0) (found nil))
                    (while (setq at (text-property-not-all at (length line) 'display nil line))
                      (let ((end (next-single-property-change at 'display line (length line))))
                        (should (string-blank-p (substring line at end)))
                        (push (plist-get (cdr (get-text-property at 'display line)) :align-to) found)
                        (setq at end)))
                    (nreverse found)))))
    (should (equal (mapcar stops (split-string grid "\n" t))
                   ;; Left starts at 13 and ends at 17, where a ruled row's blanks end too:
                   ;; any wider and its last cell would wrap.
                   '(nil ((13 . width) (17 . width)) ((13 . width)))))))

(provide 'romacs-agent-markdown-tests)
;;; romacs-agent-markdown-tests.el ends here
