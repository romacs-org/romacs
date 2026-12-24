;;; romacs-agent-board-gallery-tests.el --- Every entry keeps its line whole  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'cl-lib)
(let ((load-path (cons (file-name-directory (or load-file-name buffer-file-name)) load-path)))
  (require 'romacs-agent-board-gallery))

(defmacro romacs-agent-board-gallery-tests--with (&rest body)
  "BODY on a board of every entry of the gallery, `draw' drawing it
WIDTH columns wide."
  (declare (indent 0))
  `(let* ((romacs-agent--sessions (make-hash-table :test #'equal))
          (romacs-agent--children (make-hash-table :test #'equal))
          (romacs-agent--summaries (make-hash-table :test #'equal))
          (romacs-agent-watch--watches (make-hash-table :test #'equal))
          (romacs-agent--restored nil)
          (romacs-agent-event-functions nil)
          (romacs-agent-board-finished-limit nil))
     (romacs-agent-board-gallery-fill)
     (with-temp-buffer
       (romacs-agent-board-mode)
       (cl-flet ((draw (width) (romacs-agent-board--render (current-buffer) width)))
         ,@body))))

(defun romacs-agent-board-gallery-tests--lines (row)
  "The lines ROW is drawn in, but the blank one over a heading."
  (split-string (string-trim-left (substring-no-properties (funcall romacs-list-line-function row romacs-list-drawn-width)) "\n") "\n"))

;; Defects: entries of unlike heights, whose box jumps in size as point
;; moves; a title of two lines breaks its row; a long tool's name takes
;; the place of the time; a line runs past the drawer; no title, no words.
(ert-deftest romacs-agent-board-gallery-keeps-every-line-whole ()
  (romacs-agent-board-gallery-tests--with
    (dolist (settled '(nil t))
      (setq romacs-agent-board--settled settled)
      (dolist (width '(36 55 120))
        (dolist (glyphs '(t nil))
          (let ((romacs-agent-glyphs glyphs))
            (draw width)
            (dolist (row (romacs-list-shown-rows))
              (let ((lines (romacs-agent-board-gallery-tests--lines row)) (thread (eq (plist-get row :kind) 'thread))
                    (heading (romacs-agent-board--heading-p row)))
                (ert-info ((format "%s at %d: %S" (plist-get row :id) width lines))
                  (should (= (length lines) (if heading 1 2)))
                  (dolist (line lines) (should (<= (string-width line) width)))
                  (when thread
                    ;; Words, then room, then when; under it, words.
                    (should (string-match-p "[[:alnum:]]" (cadr lines)))
                    (should (string-match-p "[[:alpha:]].*  +\\(?:now\\|[0-9]+[smhd]\\)\\'" (car lines)))))))))))))

;; Defect: moving stopped on headings, a box of another size between threads.
(ert-deftest romacs-agent-board-gallery-moves-from-thread-to-thread ()
  (romacs-agent-board-gallery-tests--with
    (draw 55)
    (let ((threads (cl-loop for row in (romacs-list-shown-rows)
                            when (eq (plist-get row :kind) 'thread) collect (plist-get row :id))))
      (romacs-list-goto (car threads))
      (should (equal threads (cl-loop repeat (length threads)
                                      collect (plist-get (romacs-list-row) :id) do (romacs-list-next)))))))

;; Defect: scrolled by lines, the window started in the middle of an entry.
(ert-deftest romacs-agent-board-gallery-scrolls-by-whole-entries ()
  (romacs-agent-board-gallery-tests--with
    (save-window-excursion
      (switch-to-buffer (current-buffer))
      (draw 55)
      (goto-char (point-min))
      ;; Batch shows no text: a window here is of twenty lines.
      (cl-letf (((symbol-function 'pos-visible-in-window-p)
                 (lambda (at &rest _) (<= (count-lines (window-start) at) 20))))
        (dolist (step '(1 -1))
          (dotimes (_ (length (romacs-list-shown-rows)))
            (romacs-list-next step)
            (romacs-list-show-whole)
            (let ((start (window-start)))
              ;; On an entry's first words, past the blank line over a heading.
              (should (string-blank-p (buffer-substring (car (romacs-list-row-bounds start)) start)))
              (should-not (eq (char-after start) ?\n))
              (should (<= start (point)))
              (should (pos-visible-in-window-p (1- (cdr (romacs-list-row-bounds)))))))
          ;; It did scroll, and shows the first heading again once back.
          (should (if (= step 1) (> (window-start) (point-min))
                    (<= (window-start) (car (romacs-list-row-bounds (romacs-list--find '(section . needs))))))))))))

;; Defects: a window too short for a heading and its first thread cut that
;; thread; on a folded project point was on the blank line over it, which
;; the window started after, and the next draw scrolled back to show it.
(ert-deftest romacs-agent-board-gallery-shows-the-entry-in-the-shortest-window ()
  (romacs-agent-board-gallery-tests--with
    (save-window-excursion
      (switch-to-buffer (current-buffer))
      (draw 55)
      (cl-letf (((symbol-function 'pos-visible-in-window-p)
                 (lambda (at &rest _) (<= (count-lines (window-start) at) 3))))
        (setq romacs-agent-board--folds
              (cl-loop for row in (romacs-list-shown-rows) for n from 0
                       when (and (eq (plist-get row :kind) 'section) (cl-evenp n)) collect (cons (plist-get row :section) 'closed)))
        (draw 55)
        (goto-char (point-min))
        (dotimes (_ (length (romacs-list-shown-rows)))
          (romacs-list-next)
          (romacs-list-show-whole)
          (should (<= (window-start) (point)))
          (let ((shown (list (point) (window-start))))
            (draw 55)
            (should (equal shown (list (point) (window-start)))))
          (should (pos-visible-in-window-p (1- (cdr (romacs-list-row-bounds))))))))))

;; Defect: shown again by RET, not TAB, a project at the bottom had its
;; first thread cut.
(ert-deftest romacs-agent-board-gallery-ret-unfolds-in-sight ()
  (romacs-agent-board-gallery-tests--with
    (save-window-excursion
      (switch-to-buffer (current-buffer))
      (draw 55)
      (let ((last (car (last (seq-filter (lambda (row) (eq (plist-get row :kind) 'section)) (romacs-list-shown-rows))))))
        (setq romacs-agent-board--folds (list (cons (plist-get last :section) 'closed)))
        (draw 55)
        (cl-letf (((symbol-function 'pos-visible-in-window-p)
                   (lambda (at &rest _) (<= (count-lines (window-start) at) 20))))
          (romacs-list-goto (plist-get last :id))
          (set-window-start nil (save-excursion (forward-line -18) (point)) t)
          (romacs-agent-board-open)
          (should (eq (plist-get (romacs-list-row) :kind) 'thread))
          (should (pos-visible-in-window-p (1- (cdr (romacs-list-row-bounds))))))))))

;; Defect: the counts of a folded project ran past a narrow drawer.
(ert-deftest romacs-agent-board-gallery-folded-headings-fit ()
  (romacs-agent-board-gallery-tests--with
    (draw 32)
    (setq romacs-agent-board--folds
          (cl-loop for row in (romacs-list-shown-rows)
                   when (eq (plist-get row :kind) 'section) collect (cons (plist-get row :section) 'closed)))
    (draw 32)
    (dolist (row (romacs-list-shown-rows))
      (let ((lines (romacs-agent-board-gallery-tests--lines row)))
        ;; A box of the size a thread has.
        (should (= (length lines) 2))
        (dolist (line lines) (ert-info (line) (should (<= (string-width line) 32))))))))

;; Defect: the keys under the list changed places at each press of n.
(ert-deftest romacs-agent-board-gallery-footer-keeps-its-places ()
  (romacs-agent-board-gallery-tests--with
    (draw 55)
    (setq romacs-agent-board--folds
          (cl-loop for row in (romacs-list-shown-rows) for n from 0
                   when (and (eq (plist-get row :kind) 'section) (cl-evenp n)) collect (cons (plist-get row :section) 'closed)))
    (draw 55)
    (romacs-list-goto (plist-get (car (romacs-list-shown-rows)) :id))
    (dolist (row (romacs-list-shown-rows))
      (when (romacs-agent-board--stop-p row)
        (romacs-list-goto (plist-get row :id))
        (let ((footer (substring-no-properties (romacs-agent-board--footer))))
          (should (string-match-p "\\` RET \\(?:open\\|show\\)  \\(?:s settle\\|        \\)  " footer))
          ;; What only some rows have comes between.
          (unless (or (plist-get row :worker-asks) (memq (plist-get row :key) '(approval question)))
            (should (string-prefix-p ". project" (substring footer 21)))))))))

;; Defect: kept from the draw before, a row still names the one project shown.
(ert-deftest romacs-agent-board-gallery-settled-names-projects-only-among-others ()
  (romacs-agent-board-gallery-tests--with
    (setq romacs-agent-board--settled t)
    (draw 80)
    (romacs-list-goto "settled")
    (let ((project (romacs-agent-board--project-of (romacs-list-row))))
      (cl-flet ((named () (let ((bounds (romacs-list-row-bounds)))
                            (string-search (cadr project) (buffer-substring (car bounds) (cdr bounds))))))
        (should (named))
        (setq romacs-agent-board--project project)
        (romacs-agent-board--render (current-buffer) 80 t)
        (romacs-list-goto "settled")
        (should-not (named))))))

;; Defect: `%' is a construct of the mode line, which showed none.
(ert-deftest romacs-agent-board-gallery-bands-show-a-percent-sign ()
  (romacs-agent-board-gallery-tests--with
    (setq romacs-agent-board--words '("40%"))
    (draw 55)
    (romacs-list-goto "percent")
    (should (string-search "/ 40%% " header-line-format))
    (should (string-suffix-p " 71%%" (string-trim-right (romacs-agent-board--footer))))))

(provide 'romacs-agent-board-gallery-tests)
;;; romacs-agent-board-gallery-tests.el ends here
