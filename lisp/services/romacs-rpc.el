;;; romacs-rpc.el --- JSON-RPC lines over a socket, never waiting on a peer  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Shared NDJSON / JSON-RPC 2.0 line framing over a socket, used by Romacs
;; services and their clients: one JSON-RPC 2.0 message a line, each at
;; most `romacs-rpc-message-limit' bytes, split by the process layer as it
;; reads (`set-process-framing').  Sending never waits on the peer: what
;; the socket does not take at once waits in its channel, written as the
;; peer reads, and a peer that leaves more than `romacs-rpc-queue-limit'
;; bytes unread is closed (the one overflow signal that cannot be lost).

;;; Code:

(require 'cl-lib)

(defconst romacs-rpc-message-limit (* 1024 1024)
  "The most bytes of one message, its newline left out.")

(defconst romacs-rpc-queue-limit (* 4 1024 1024)
  "The most bytes a connection may hold unsent before it is closed.")

(cl-defstruct (romacs-rpc (:constructor romacs-rpc--make) (:copier nil))
  "One connection: its PROCESS and what its owner keeps (DATA)."
  process data)

(defun romacs-rpc-make (process &optional data)
  "A connection on PROCESS, keeping DATA: PROCESS's output is framed in
lines of at most `romacs-rpc-message-limit' bytes, so its filter
is called with the lines it read (`romacs-rpc-lines')."
  (when (processp process)
    (set-process-framing process 'lines romacs-rpc-message-limit))
  (romacs-rpc--make :process process :data data))

(defun romacs-rpc-live-p (rpc)
  "Non-nil while RPC's process is live."
  (process-live-p (romacs-rpc-process rpc)))

(defun romacs-rpc-lines (_rpc frames)
  "The lines of FRAMES, what RPC's filter was called with, in order, empty
ones dropped; `over' when one was over `romacs-rpc-message-limit'
bytes (the caller closes the peer)."
  (if (memq 'over frames)
      'over
    (delete "" frames)))

(defun romacs-rpc-parse (line)
  "LINE, UTF-8 bytes as read, as a message (a hash table), or nil when it
is no JSON object."
  (let ((message (ignore-errors (json-parse-string (if (multibyte-string-p line) line (decode-coding-string line 'utf-8))
                                                   :object-type 'hash-table
                                                   :null-object :null :false-object :false))))
    (and (hash-table-p message) message)))

(defun romacs-rpc-uuid ()
  "A random version 4 UUID."
  (format "%04x%04x-%04x-4%03x-%04x-%04x%04x%04x"
          (random 65536) (random 65536) (random 65536) (random 4096)
          (logior #x8000 (random 16384)) (random 65536) (random 65536) (random 65536)))

(defun romacs-rpc-object (&rest pairs)
  "A JSON object of PAIRS, keys and values alternating."
  (let ((object (make-hash-table :test #'equal)))
    (while pairs (puthash (pop pairs) (pop pairs) object))
    object))

(defun romacs-rpc-result (id result)
  "A JSON-RPC 2.0 success reply to request ID, carrying RESULT."
  (romacs-rpc-object "jsonrpc" "2.0" "id" id "result" result))

(defun romacs-rpc-error (id code kind message &optional data)
  "An error reply to ID (null when nil): CODE and its KIND (`data.kind'),
MESSAGE, and DATA's fields beside the kind.  DATA, a table, is the reply's
data itself: its \"kind\" is set in place."
  (let ((fields (or data (make-hash-table :test #'equal))))
    (puthash "kind" kind fields)
    (romacs-rpc-object "jsonrpc" "2.0" "id" (or id :null)
                       "error" (romacs-rpc-object "code" code "message" message "data" fields))))

(defun romacs-rpc-notification (method params)
  "A JSON-RPC 2.0 notification of METHOD with PARAMS: it has no id, so
no reply answers it."
  (romacs-rpc-object "jsonrpc" "2.0" "method" method "params" params))

(defun romacs-rpc-request (id method params)
  "A JSON-RPC 2.0 request of METHOD with PARAMS, which its reply answers by ID."
  (romacs-rpc-object "jsonrpc" "2.0" "id" id "method" method "params" params))

(defun romacs-rpc-encode (message)
  "MESSAGE as its line, newline included: UTF-8 bytes."
  (concat (json-serialize message) "\n"))

(defun romacs-rpc-send (rpc message)
  "Send MESSAGE (a hash table) on RPC, never waiting: what the socket does
not take now waits in its channel, behind whatever already does, written
as the peer reads.  A message over the limit signals, never sent broken;
a connection left holding more than `romacs-rpc-queue-limit' bytes
unsent once its socket took what it could is closed.  Non-nil while RPC
is live."
  (let ((line (romacs-rpc-encode message)))
    (when (> (1- (string-bytes line)) romacs-rpc-message-limit)
      (error "RPC message of %d bytes is over the limit" (1- (string-bytes line))))
    (when (romacs-rpc-live-p rpc)
      (romacs-rpc--write rpc line)
      ;; What the peer left unread, this message's rest included.
      (when (and (romacs-rpc-live-p rpc)
                 (> (romacs-process-unsent-bytes (romacs-rpc-process rpc)) romacs-rpc-queue-limit))
        (romacs-rpc-close rpc))
      (romacs-rpc-live-p rpc))))

(defun romacs-rpc--write (rpc line)
  "Hand LINE to RPC's channel, which writes it as the peer reads; a write
that fails closes RPC."
  (condition-case nil
      (romacs-process-send-nowait (romacs-rpc-process rpc) line)
    (error (romacs-rpc-close rpc))))

(defun romacs-rpc-close (rpc)
  "Close RPC, dropping what it held unsent."
  (when (process-live-p (romacs-rpc-process rpc))
    (delete-process (romacs-rpc-process rpc))))

(provide 'romacs-rpc)
;;; romacs-rpc.el ends here
