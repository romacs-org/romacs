;;; romacs-rpc-tests.el --- ERT tests for romacs-rpc and its agent shim  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Unit tests for `romacs-rpc' framing, JSON-RPC 2.0 envelopes, UTF-8
;; parsing, UUID v4 generation, and `romacs-agent-rpc' compatibility
;; aliases (including `setf' and `defvaralias' dynamic bindings).

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-rpc)
(require 'romacs-agent-rpc)

(ert-deftest romacs-rpc-envelopes-and-parse-roundtrip ()
  "JSON-RPC 2.0 envelopes encode to NDJSON lines and parse back cleanly."
  (let* ((params (romacs-rpc-object "text" "Ελλάδα" "flag" :false))
         (req (romacs-rpc-request 42 "echo" params))
         (note (romacs-rpc-notification "tick" (romacs-rpc-object "n" 1)))
         (ok (romacs-rpc-result 42 (romacs-rpc-object "ok" t)))
         (extra (romacs-rpc-object "detail" "missing"))
         (err (romacs-rpc-error nil -32602 "invalid" "Bad params" extra)))
    (dolist (msg (list req note ok err))
      (let ((line (romacs-rpc-encode msg)))
        (should (string-suffix-p "\n" line))
        (should (hash-table-p (romacs-rpc-parse (substring line 0 -1))))))
    (let ((parsed (romacs-rpc-parse (substring (romacs-rpc-encode req) 0 -1))))
      (should (equal (gethash "jsonrpc" parsed) "2.0"))
      (should (eql (gethash "id" parsed) 42))
      (should (equal (gethash "method" parsed) "echo"))
      (should (equal (gethash "text" (gethash "params" parsed)) "Ελλάδα"))
      (should (eq (gethash "flag" (gethash "params" parsed)) :false)))
    (should-not (gethash "id" note))
    (should (eq (gethash "id" err) :null))
    (should (eq (gethash "data" (gethash "error" err)) extra))
    (should (equal (gethash "kind" extra) "invalid"))
    (should (equal (gethash "detail" extra) "missing"))
    (let ((err-default (romacs-rpc-error 7 -32000 "busy" "Busy")))
      (should (eql (gethash "id" err-default) 7))
      (should (equal (gethash "kind" (gethash "data" (gethash "error" err-default))) "busy")))
    (should-not (romacs-rpc-parse "not json"))
    (should-not (romacs-rpc-parse "[1,2,3]"))
    (should-not (romacs-rpc-parse "\"scalar\""))))

(ert-deftest romacs-rpc-lines-and-process-lifecycle ()
  "Line filtering drops empties, flags overflow, and enforces send limits."
  (should (equal (romacs-rpc-lines nil (list "" "a" "" "b")) '("a" "b")))
  (should (eq (romacs-rpc-lines nil (list "a" 'over "b")) 'over))
  (let* ((proc (make-pipe-process :name "romacs-rpc-test" :buffer nil :noquery t :sentinel #'ignore))
         (rpc (romacs-rpc-make proc 'owner-state)))
    (unwind-protect
        (progn
          (should (romacs-rpc-p rpc))
          (should (eq (romacs-rpc-process rpc) proc))
          (should (eq (romacs-rpc-data rpc) 'owner-state))
          (should (romacs-rpc-live-p rpc))
          (let ((romacs-rpc-message-limit 32))
            (should-error (romacs-rpc-send rpc (romacs-rpc-object "payload" (make-string 64 ?x)))))
          (romacs-rpc-close rpc)
          (should-not (romacs-rpc-live-p rpc)))
      (when (process-live-p proc)
        (delete-process proc)))))

(ert-deftest romacs-rpc-uuid-format-and-distinctness ()
  "UUIDs match RFC 4122 version 4 variant 1 and are not repeated."
  (let ((a (romacs-rpc-uuid))
        (b (romacs-rpc-uuid))
        (pattern "\\`[0-9a-f]\\{8\\}-[0-9a-f]\\{4\\}-4[0-9a-f]\\{3\\}-[89ab][0-9a-f]\\{3\\}-[0-9a-f]\\{12\\}\\'"))
    (should (string-match-p pattern a))
    (should (string-match-p pattern b))
    (should-not (equal a b))))

(ert-deftest romacs-rpc-agent-shim-interoperates ()
  "`romacs-agent-rpc' aliases, `setf' places, and `defvaralias' bindings match `romacs-rpc'."
  (let ((rpc (romacs-agent-rpc-make nil 'initial)))
    (should (romacs-rpc-p rpc))
    (should (romacs-agent-rpc-p rpc))
    (should (eq (romacs-rpc-data rpc) 'initial))
    (should (eq (romacs-agent-rpc-data rpc) 'initial))
    (setf (romacs-agent-rpc-data rpc) 'changed)
    (should (eq (romacs-rpc-data rpc) 'changed))
    (setf (romacs-agent-rpc-process rpc) 'fake-proc)
    (should (eq (romacs-rpc-process rpc) 'fake-proc)))
  (let ((romacs-agent-rpc-message-limit 16)
        (romacs-agent-rpc-queue-limit 64))
    (should (eql romacs-rpc-message-limit 16))
    (should (eql romacs-rpc-queue-limit 64))
    (should-error (romacs-rpc-send (romacs-rpc-make nil) (romacs-agent-rpc-object "k" "0123456789abcdef"))))
  (should (string-match-p
           "\\`[0-9a-f]\\{8\\}-[0-9a-f]\\{4\\}-4[0-9a-f]\\{3\\}-[89ab][0-9a-f]\\{3\\}-[0-9a-f]\\{12\\}\\'"
           (romacs-agent--uuid)))
  (let ((reply (romacs-agent-rpc-result 9 "ok")))
    (should (equal (romacs-agent-rpc-encode reply) (romacs-rpc-encode reply)))))

(provide 'romacs-rpc-tests)
;;; romacs-rpc-tests.el ends here
