;;; romacs-mail-search-field.el --- The field over a list of threads  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Over the rows of each list of threads is a field with what the list is of,
;; its query and the filter that narrows it, where Mail's home has its own to
;; search with.  It is the head of the list (`romacs-list-rows-frame'): no row,
;; and nothing counts, pages, marks or selects it.  It scrolls off with the
;; rows; the header line then says what the list is of.
;;
;; A search or a filter is typed over the field, which keeps its text under
;; that.  What is typed stands where it will when it is taken: a filter after
;; the query it narrows (`romacs-mail-search-field-lead').

;;; Code:

(require 'romacs-key-hint)
(require 'romacs-mail-view)
(require 'romacs-list-rows)
(require 'romacs-mail-find)
(require 'romacs-mail-look)
(require 'romacs-mail-search-typing)
(require 'romacs-page)
(require 'romacs-pane-header)
(require 'romacs-working)

(defun romacs-mail-search-field-lead (base)
  "What stands before a filter in this list's field: BASE, the query it narrows,
muted but for its keys and cut to a third of the list."
  (concat (romacs-mail-truncate-width (romacs-mail-find-coloured base 'romacs-ui-muted)
                                      (max 8 (/ (romacs-list-columns (current-buffer)) 3)))
          (propertize " / " 'face 'romacs-ui-accent)))

(defun romacs-mail-search-field-draw (base filter count keymap)
  "Have the field over this list say BASE, its query, and FILTER, what that is
narrowed by, or nil, and COUNT, how many threads it has, where there is room for
it: at the right, as while it is typed in.  KEYMAP has what the mouse does
there."
  (let* ((line (concat (romacs-ui-field-mark) (and filter (romacs-mail-search-field-lead base)) (romacs-mail-find-coloured (or filter base))))
         (count (romacs-mail-find-count-fitting count (- (romacs-page-field-columns) (string-width line) 3))))
    (romacs-list-rows-frame
     'head (propertize (romacs-page-field-over
                        (concat line (and (not (string-empty-p count))
                                          (romacs-ui-field-at-right (propertize count 'face 'romacs-ui-muted) 0))
                                "\n"))
                       'keymap keymap 'pointer 'hand 'help-echo "Edit this search"))))

(defun romacs-mail-search-field-none ()
  "What a list without rows says, from its field's left edge on."
  (romacs-ui-block (propertize "No matching threads." 'face 'romacs-mail-muted)
                   :id 'none :pad (list (romacs-ui-space 'l) 0 0 0)))

(defun romacs-mail-search-field--named-p (base width)
  "Whether the name this list's tab has says BASE and is whole beside a header
line of WIDTH columns: what is about it has 48% of these, its icons and the
mode's name among them (`embedded_name_budget' in pane_header/cut.rs)."
  (let* ((of (if (buffer-live-p romacs-pane-header-tab-buffer) romacs-pane-header-tab-buffer (current-buffer)))
         (name (buffer-name of)))
    (and (string-search (concat ": " base "*") name)
         (<= (string-width name) romacs-pane-header-name-width)
         (<= (+ (string-width name) 7 2 (string-width (buffer-local-value 'mode-name of))) (/ (* 48 width) 100)))))

(defun romacs-mail-search-field--above (icon base filter badge-face p-str b-str avail)
  "Build search header-line lead (ICON, BASE, FILTER, P-STR, B-STR) in AVAIL.
It is no larger than the keys beside it: it comes and goes as the list
scrolls, and a header line that grew with it would move the rows.
Nothing is said without BASE and FILTER."
  (let* ((face '(bold romacs-mail-subject)) (icon (if (or filter (not (string-empty-p base))) icon ""))
         (icon-str (if (or (string-empty-p icon) (and filter (< avail 9))) " " (concat " " icon " ")))
         (lead-avail (max 0 (- avail (string-width icon-str))))
         (min-badge (if filter (min lead-avail 8) 0))
         (suffix (cond ((<= (+ (string-width p-str) (string-width b-str)) (- lead-avail min-badge))
                        (concat p-str b-str))
                       ((<= (string-width p-str) (- lead-avail min-badge)) p-str)
                       (t "")))
         (rem (max 0 (- lead-avail (string-width suffix))))
         (base-room (if filter (max 0 (min (/ rem 2) (- rem min-badge))) rem))
         (base-fit (if (> base-room 0) (romacs-mail-truncate-width base base-room) ""))
         (badge (if filter (romacs-mail-find-compact-filter filter (- rem (string-width base-fit)) (or badge-face face)) "")))
    (concat icon-str (propertize base-fit 'face face)
            (replace-regexp-in-string "\\` +" (if (string-empty-p base-fit) "" " ") badge) suffix)))

(defun romacs-mail-search-field-header (base filter pending asked busy commands)
  "The header line of a list of BASE's threads: the keys of COMMANDS, first
things first, and, where its field is out of sight, what that says, less a BASE
that the buffer's name beside it has.  FILTER is
what narrows them, or nil, PENDING if it does not yet; the first command is
then to clear it.  ASKED says that threads are still to come, and
BUSY that the daemon works."
  (let* ((window (if (eq (window-buffer) (current-buffer)) (selected-window) (get-buffer-window)))
         ;; From side to side of the window, past the page, and as large as the list.
         (width (if window (/ (+ (window-body-width window t) (window-measure-room window)) (default-font-width)) (frame-width)))
         (base (if (romacs-mail-search-field--named-p base width) "" base))
         (keep (if filter (take 1 commands) (last commands)))
         (reserved (string-width (romacs-key-hints keep 'romacs-mail-muted width)))
         (more (if asked (propertize " ..." 'face 'romacs-mail-count) "")) (mark (if busy (concat " " (romacs-working-mark 4)) ""))
         (lead (if (and window (romacs-list-rows-headed-p window)) (concat more mark)
                 (romacs-mail-search-field--above (romacs-mail-icon 'search 'romacs-mail-section) base filter (and pending 'romacs-mail-count)
                                               more mark (max 0 (- width reserved 4)))))
         (room (- width (string-width lead) 4))
         (hints (romacs-mail-view-hints commands room filter)))
    (romacs-key-hint-escape-percent
     (cond ((string-empty-p hints) lead) ((string-blank-p lead) (concat " " hints))
           (t (concat lead (propertize " · " 'face 'romacs-mail-muted) hints))))))

(provide 'romacs-mail-search-field)
;;; romacs-mail-search-field.el ends here
