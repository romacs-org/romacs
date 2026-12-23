;;; romacs-agent-page.el --- Size agent replies on the wire -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'romacs-mcp)

(defun romacs-agent-page-fit (size build &optional reserve)
  "Build a reply with up to SIZE units, reducing it until it fits.
BUILD takes the number of units.  Reserve space for the RPC id and
wrapper around the encoded modern tool result, plus RESERVE bytes."
  (let ((reply (funcall build size)))
    (while (>= (string-bytes (romacs-mcp--encode (romacs-mcp--result reply nil t)))
               (- romacs-mcp--output-limit 1024 (or reserve 0)))
      (when (<= size 1) (user-error "A single record exceeds the MCP output limit even at minimum size"))
      (setq size (/ size 2) reply (funcall build size)))
    reply))

(provide 'romacs-agent-page)
