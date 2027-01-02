;;; romacs-agent-rpc.el --- Compatibility aliases for `romacs-rpc'  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Thin compatibility shim forwarding `romacs-agent-rpc-*' and
;; `romacs-agent--uuid' to `romacs-rpc'.

;;; Code:

(require 'gv)
(require 'romacs-rpc)

(defvaralias 'romacs-agent-rpc-message-limit 'romacs-rpc-message-limit)
(defvaralias 'romacs-agent-rpc-queue-limit 'romacs-rpc-queue-limit)

(defalias 'romacs-agent-rpc-make #'romacs-rpc-make)
(defalias 'romacs-agent-rpc-p #'romacs-rpc-p)
(defalias 'romacs-agent-rpc-process #'romacs-rpc-process)
(defalias 'romacs-agent-rpc-data #'romacs-rpc-data)
(gv-define-setter romacs-agent-rpc-process (value rpc)
  `(setf (romacs-rpc-process ,rpc) ,value))
(gv-define-setter romacs-agent-rpc-data (value rpc)
  `(setf (romacs-rpc-data ,rpc) ,value))
(defalias 'romacs-agent-rpc-live-p #'romacs-rpc-live-p)
(defalias 'romacs-agent-rpc-lines #'romacs-rpc-lines)
(defalias 'romacs-agent-rpc-parse #'romacs-rpc-parse)
(defalias 'romacs-agent--uuid #'romacs-rpc-uuid)
(defalias 'romacs-agent-rpc-object #'romacs-rpc-object)
(defalias 'romacs-agent-rpc-result #'romacs-rpc-result)
(defalias 'romacs-agent-rpc-error #'romacs-rpc-error)
(defalias 'romacs-agent-rpc-notification #'romacs-rpc-notification)
(defalias 'romacs-agent-rpc-request #'romacs-rpc-request)
(defalias 'romacs-agent-rpc-encode #'romacs-rpc-encode)
(defalias 'romacs-agent-rpc-send #'romacs-rpc-send)
(defalias 'romacs-agent-rpc-close #'romacs-rpc-close)

(provide 'romacs-agent-rpc)
;;; romacs-agent-rpc.el ends here
