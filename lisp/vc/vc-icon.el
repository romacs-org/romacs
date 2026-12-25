;;; vc-icon.el --- The icons of the version control views  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Every view here takes its icons from `vc-icon', so that all show them,
;; and as what, by the same options: a glyph, the role's Unicode symbol
;; where the font is missing or unwanted, or its ASCII character; none
;; with `romacs-icons-mode' off or without `vc' in `romacs-icons-surfaces'.

;;; Code:

(require 'romacs-icons-roles)

(defun vc-icon (role &optional face)
  "The icon of ROLE, or nil, in FACE; nil while the vc views show none."
  (and role romacs-icons-mode (memq 'vc romacs-icons-surfaces) (romacs-icon role face)))

(defun vc-icon-space (role &optional face)
  "The icon of ROLE in FACE (`vc-icon') and a space, or the empty string."
  (if-let* ((icon (vc-icon role face))) (concat icon " ") ""))

(provide 'vc-icon)
;;; vc-icon.el ends here
