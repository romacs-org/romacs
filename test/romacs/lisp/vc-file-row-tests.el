;;; vc-file-row-tests.el --- Files' rows in their window  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

(require 'ert)
(require 'cl-lib)
(require 'vc-change)

(defun vc-file-row-tests--drawn (start end)
  "The text between START and END as it is drawn, its `display' applied."
  (let ((column 0) (pieces nil))
    (while (< start end)
      (let* ((next (next-single-property-change start 'display nil end))
             (piece (pcase (get-text-property start 'display)
                      ((and (pred stringp) shown) shown)
                      (`(space :align-to ,to) (make-string (max 0 (- to column)) ?\s))
                      (_ (buffer-substring-no-properties start next)))))
        (setq pieces (cons piece pieces) column (+ column (string-width piece)) start next)))
    (string-join (nreverse pieces))))

(defconst vc-file-row-tests--files
  '((:file "src/a/deeply/nested/module/renamed.py" :old "src/a/deeply/nested/handler.py"
     :status renamed :added 12000 :deleted 34567)
    (:file "src/a/deeply/nested/module/long_handler_implementation.py" :status modified :added 5 :deleted 17)
    (:file "README" :status modified :added 1 :deleted 0)
    (:file "a_scratch_file_of_a_name_long_enough_to_be_cut_in_a_narrow_window.txt" :status untracked))
  "A moved file with big counts, two with small counts, and one without.")

(defun vc-file-row-tests--rows (columns function &optional files)
  "Call FUNCTION with each of FILES, its row as drawn in COLUMNS, start and end."
  (with-temp-buffer
    (vc-change-mode)
    (cl-letf (((symbol-function 'romacs-icons-font-p) (lambda () t)))
      (let* ((files (or files vc-file-row-tests--files)) (inhibit-read-only t)
             (sections (vc-change-insert-files nil files (vc-change-file-rows files columns))))
        (jit-lock-fontify-now)
        (cl-mapc (lambda (section file)
                   (let* ((start (romacs-section-start section)) (end (save-excursion (goto-char start) (pos-eol))))
                     (funcall function file (vc-file-row-tests--drawn start end) start end)))
                 sections files)))))

(ert-deftest vc-file-rows-cut-a-name-that-has-an-ellipsis ()
  "Its own dots are no sign of where the cut is."
  (pcase-dolist (`(,dots ,name ,width ,shown)
                 '(("…" "abcdef…ghijklmnopqrstuvwxyz.el" 15 "abcdef…vwxyz.el")
                   ("..." "a.b.c.d.e.f.g.h.i.j.k.l.m.el" 12 "a.b...l.m.el")))
    (let ((truncate-string-ellipsis dots) row)
      ;; Two columns come before a row, then its icon and status, two each.
      (vc-file-row-tests--rows (+ width 6) (lambda (_file drawn &rest _) (setq row drawn))
                               `((:file ,name :status untracked)))
      (should (equal (substring row 6) shown)))))

(ert-deftest vc-file-rows-picture-control-characters ()
  "A name's line break is drawn as its picture, or its row and all after it break."
  (dolist (columns '(30 90))
    (let ((names '("\nfirst.txt" "mid\ndle\tand\e.txt" "last.txt")) rows shown)
      (vc-file-row-tests--rows
       columns
       (lambda (file row start end) (push (plist-get file :file) shown) (push (list row (marker-position start) end) rows))
       `((:file ,(nth 0 names) :status untracked)
         (:file ,(nth 1 names) :old "o\nld.txt" :status renamed :added 1 :deleted 0)
         (:file ,(nth 2 names) :status modified :added 2 :deleted 3)))
      (setq rows (nreverse rows))
      (should (equal (nreverse shown) names))
      (should (string-search "␊first.txt" (car (nth 0 rows))))
      (should (string-search "+1 −0" (car (nth 1 rows))))
      (should (string-search "last.txt" (car (nth 2 rows))))
      (should (string-search "+2 −3" (car (nth 2 rows))))
      (when (= columns 90)
        (should (string-search "o␊ld.txt → mid␊dle␉and␛.txt" (car (nth 1 rows)))))
      ;; One line a file.
      (should (= (1+ (nth 2 (nth 0 rows))) (nth 1 (nth 1 rows))))
      (should (= (1+ (nth 2 (nth 1 rows))) (nth 1 (nth 2 rows)))))))

(ert-deftest vc-file-rows-tell-a-line-break-from-a-backslash ()
  "Drawn or copied, no control character looks like what a name really says."
  (let ((names '("\nnews" "\\nnews" "dev\\x2ddisk" "\C-?x" "\\177x")) drawn copied)
    (vc-file-row-tests--rows
     90
     (lambda (_file row start end)
       (push (substring row 6) drawn)
       (push (substring (filter-buffer-substring start end) 4) copied))
     (mapcar (lambda (name) (list :file name :status 'untracked)) names))
    (dolist (shown (list drawn copied))
      (should (equal (nreverse shown) '("␊news" "\\nnews" "dev\\x2ddisk" "␡x" "\\177x"))))))

(ert-deftest vc-file-rows-keep-their-counts-in-any-window ()
  "Keep both counts on the row, with the whole bar or none.
A row's own text, and what is copied from it, stay whole."
  (dolist (columns '(26 33 45 60 84 160))
    (let (aligned)
      (vc-file-row-tests--rows
       columns
       (lambda (file row start end)
         (let ((cut (string-search "…" row)) (path (substring-no-properties (vc-file-row-path file)))
               (copied (filter-buffer-substring start (1+ end))) (added (plist-get file :added)))
           ;; A bar's glyph is drawn up to two columns wide.
           (should (<= (+ (string-width row) (cl-count ?■ row)) columns))
           (should (eq (not cut) (and (string-search path row) t)))
           (should (string-search path copied))
           (dolist (name '(display romacs-tiles)) (should-not (text-property-not-all 0 (length copied) name nil copied)))
           (when cut
             (should (memq (cl-count ?■ row) '(0 5)))
             (should (equal (get-text-property (+ start 6) 'help-echo) path)))
           (if (null added) (should (or (not cut) (>= (string-width row) (1- columns))))
             (let ((counts (substring-no-properties (vc-file-row-counts added (plist-get file :deleted)))))
               (should (string-search counts (replace-regexp-in-string " +" " " row)))
               ;; By its column, not by blanks: a font may draw an arrow wider.
               (push (get-text-property (text-property-any start end 'vc-file-part 'pad) 'display) aligned))))))
      (should (eq (car-safe (car aligned)) 'space))
      (should (length= (delete-dups aligned) 1)))))

(ert-deftest vc-file-rows-align-both-counts-and-the-start-of-the-bar ()
  "The two widest counts need not come from the same file."
  (dolist (columns '(50 100))
    (let (starts)
      (vc-file-row-tests--rows
       columns
       (lambda (_file row &rest _)
         (should (<= (+ (string-width row) (cl-count ?■ row)) columns))
         (should (string-match (rx "+" (+ digit) (group (+ space)) "−" (+ digit) " ■") row))
         (push (cons (match-beginning 1) (match-end 0)) starts))
       '((:file "src/one/long-module.el" :status modified :added 123 :deleted 1)
         (:file "src/b.el" :status modified :added 2 :deleted 345)
         (:file "c.el" :status modified :added 2 :deleted 1)))
      (should (length= (delete-dups starts) 1)))))

(ert-deftest vc-file-rows-show-the-split-within-each-file ()
  "A large file in the same commit cannot change another file's split."
  (pcase-dolist (`(,width . ,changes)
                 '((5 (15 1 "++++-") (5 2 "++++-") (6 12 "++---") (2 6 "+----")
                      (26 0 "+++++") (0 26 "-----") (1 99 "+----") (70 58 "+++--")
                      (1 1 "++=--") (1 2 "++---"))
                   (7 (7 7 "+++=---"))
                   (4 (1 1 "++--"))))
    (let ((vc-change-bar-width width))
      (vc-file-row-tests--rows
       100
       (lambda (file row _start end)
         (let ((split (plist-get file :split)))
           (should (string-suffix-p (make-string width ?■) row))
           (should (= (cl-count ?■ row) width))
           (dotimes (i width)
             (should (eq (get-text-property (+ (- end width) i) 'face)
                         (pcase (aref split i)
                           (?+ 'vc-change-added) (?- 'vc-change-removed) (?= 'romacs-ui-muted)))))))
       (cl-loop for (added deleted split) in changes
                collect (list :file (format "file-%d-%d.el" added deleted) :status 'modified
                              :added added :deleted deleted :split split))))))

(ert-deftest vc-file-rows-of-a-moved-file-with-no-room-for-both-names ()
  "Two ellipses and an arrow would push the counts out of the window."
  (vc-file-row-tests--rows
   26 (lambda (file row start _end)
        (should (<= (string-width row) 26))
        (should (string-search "+120000 −120000" row))
        (should-not (string-search "→" row))
        (should (equal (get-text-property (+ start 6) 'help-echo) (substring-no-properties (vc-file-row-path file)))))
   '((:file "src/new_name.txt" :old "src/old_name.txt" :status renamed :added 120000 :deleted 120000))))

(ert-deftest vc-file-rows-of-a-moved-file-keep-its-new-name ()
  "The old name gives way first, and the new one only once no more of that can."
  (let ((old "src/old_name.txt") (new "src/renamed_module_file.txt"))
    (dolist (columns (number-sequence 20 80))
      (vc-file-row-tests--rows
       columns (lambda (_file row &rest _)
                 (ert-info ((format "%d: %s" columns row))
                   (should (<= (string-width row) columns))
                   ;; The icon and status, an old name of four columns, the arrow.
                   (when (>= columns (+ 6 4 3 (length new))) (should (string-suffix-p (concat " → " new) row)))
                   (when (string-search old row) (should (string-search new row)))))
       `((:file ,new :old ,old :status renamed)))))
  ;; Once the new one is cut too, the old one is still told.
  (vc-file-row-tests--rows
   50 (lambda (_file row &rest _) (should (string-match-p "docs/arch\\.md → src/.*…" row)))
   `((:file "src/renamed/a_new_and_rather_long_name_for_it.txt" :old "docs/arch.md" :status renamed))))

(ert-deftest vc-file-rows-in-a-third-of-a-small-frame ()
  "A pane of 19 columns, of which a list leaves the last three."
  (vc-file-row-tests--rows
   16 (lambda (file row &rest _)
        (should (= (cl-count ?… row) 1))
        (if (not (plist-get file :added)) (should (<= (string-width row) 16))
          (should (<= (string-width row) 19))
          (should (string-search " +1010 −100" row))))
   '((:file "file.txt" :status modified :added 1010 :deleted 100)
     (:file "an_untracked_file_of_a_long_name.txt" :status untracked))))

(ert-deftest vc-file-rows-hide-the-whole-bar-when-one-block-would-be-lost ()
  (dolist (width '(5 7))
    (let ((vc-change-bar-width width))
      ;; Six leading cells, the name and gap, the counts and gap, then the bar.
      (let ((fits (+ 6 10 7 (* 2 width))))
        (dolist (columns (list (1- fits) fits (1+ fits)))
          (vc-file-row-tests--rows
           columns (lambda (_file row &rest _)
                     (should (string-search "file.txt  +10 −1" row))
                     (should (= (cl-count ?■ row) (if (< columns fits) 0 width))))
           '((:file "file.txt" :status modified :added 10 :deleted 1))))))))

(ert-deftest vc-file-row-layout-keeps-counts-and-room-for-the-path ()
  (dolist (path '(1 8 23 40 100))
    (dolist (counts '(0 6 8 16))
      (dolist (bar (if (zerop counts) '(0) '(0 5)))
        (let ((whole (+ path (if (zerop counts) 0 2))) visible)
          (dolist (room (number-sequence (+ counts 2) 140))
            (pcase-let* ((`(,column ,shown ,bare) (vc-file-row-layout room path counts bar))
                         (used (+ column counts (if shown (* 2 bar) 0))))
              (ert-info ((format "%S" (list room path counts bar column shown bare)))
                (should (= bare (min path room)))
                (should (<= (min whole 2) column whole))
                (should (<= used room))
                (when (< column whole) (should (= used room)))
                (when visible (should shown))
                (when shown (should (and (> bar 0) (>= column (min whole 24)))))
                (setq visible shown)))))))))

(ert-deftest vc-file-rows-that-fit-align-to-the-longest-path ()
  (let (columns)
    (vc-file-row-tests--rows
     120 (lambda (_file row &rest _)
           (should-not (string-search "…" row))
           (push (string-width (substring row 0 (string-match "\\+1 \\|binary" row))) columns))
     `((:file ,(make-string 80 ?m) :status modified :added 1 :deleted 0)
       (:file "new-file-path.txt" :old "old-file-path.txt" :status renamed :added 1 :deleted 0)
       (:file ,(make-string 74 ?y) :status modified :binary t)))
    (should (equal columns '(88 88 88)))))

(provide 'vc-file-row-tests)
;;; vc-file-row-tests.el ends here
