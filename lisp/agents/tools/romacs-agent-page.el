;;; romacs-agent-page.el --- Size agent replies on the wire -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:

;; Paged tools answer as much as fits in one MCP reply.  The size is that of
;; the whole reply as sent, so a page is halved until it fits.

;;; Code:

(require 'romacs-mcp)

(defun romacs-agent-page-fits-p (reply)
  "Whether REPLY fits, allowing for what colleagues may add."
  (let* ((message (plist-get romacs-mcp--active :message))
         (id (or (nth 1 romacs-mcp--polling) (and message (gethash "id" message)) :null))
         (wire (romacs-mcp--wire (romacs-agent-rpc-result id (romacs-mcp--result reply nil t)) t)))
    (and (cdr wire) (< (string-bytes (car wire)) (- romacs-mcp--output-limit 8192)))))

(defun romacs-agent-page-fit (size build)
  "Call BUILD with up to SIZE units until this request's whole reply fits,
and what `romacs-agent-colleagues-add' may add to it."
  (let ((reply (funcall build size)))
    (while (not (romacs-agent-page-fits-p reply))
      (when (<= size 1) (user-error "A single record exceeds the MCP output limit even at minimum size"))
      (setq size (/ size 2) reply (funcall build size)))
    reply))

(provide 'romacs-agent-page)
