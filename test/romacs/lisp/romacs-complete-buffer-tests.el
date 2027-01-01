;;; romacs-complete-buffer-tests.el --- Buffer switch candidates -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ert)
(require 'cl-lib)
(require 'romacs-complete)
(require 'romacs-fzf)
(require 'romacs-theme-test-support)

(defun romacs-complete-buffer-tests--contrast (surface faces)
  "Check the actual row remappings FACES on SURFACE."
  (let* ((bg (face-background surface nil t))
         (selected (eq surface 'romacs-complete-current))
         (colour (lambda (face) (face-foreground (or (cadr (assq face faces)) face) nil t)))
         (name (funcall colour (if selected 'romacs-complete-current 'default))))
    (when selected
      (should (>= (romacs-color-contrast bg (face-background 'romacs-layer-glass nil t)) 1.33)))
    (dolist (face '(completions-annotations romacs-ui-muted romacs-complete-multiline))
      (let ((note (funcall colour face)))
        (should (>= (romacs-color-contrast note bg) 4.5))
        (should (<= (romacs-color-contrast note bg)
                    (romacs-color-contrast (funcall colour 'romacs-complete-group-title) bg)))
        (should (< (romacs-color-contrast note bg) (romacs-color-contrast name bg)))
        (dolist (mark '(romacs-complete-match romacs-popup-key))
          (let ((ink (funcall colour mark)))
            (should-not (equal note ink))
            (should (>= (romacs-color-contrast ink bg) 4.5))))))))

(defun romacs-complete-buffer-tests--match ()
  "A match stands out from ordinary text and reads on either list row."
  (let ((ink (face-foreground 'romacs-complete-match nil t)))
    (should-not (romacs-color-alike-p ink (face-foreground 'default nil t)))
    (should (eq (face-attribute 'romacs-complete-match :weight nil t) 'bold))
    (dolist (face '(default romacs-list-row))
      (should (>= (romacs-color-contrast ink (face-background face nil t)) 4.5)))))

(defun romacs-complete-buffer-tests--overlay (row text words &optional least)
  "Each of WORDS in TEXT must keep its own ink under ROW and read on both
grounds, at LEAST, or 4.5:1."
  (dolist (word words)
    (let* ((face (get-text-property (string-search word text) 'face text))
           (plain (face-attributes-as-vector (list face 'default)))
           (selected (face-attributes-as-vector (list row face 'default)))
           (ink (aref plain 9)))
      (ert-info ((format "%s on %s" word row))
        (should (equal (aref selected 9) ink))
        (should (>= (romacs-color-contrast ink (aref selected 10)) (or least 4.5)))
        (should (>= (romacs-color-contrast ink (face-background 'romacs-popup nil t)) (or least 4.5)))))))

(defun romacs-complete-buffer-tests--selected (theme)
  "Each view using the selected row's fill needs readable text in THEME."
  (dolist (face '(calendar-selected romacs-attach-selected romacs-search-selected romacs-complete-current))
    (let ((ink (or (face-foreground face nil t) (face-foreground 'default nil t))))
      (ert-info ((symbol-name face))
        (should (>= (romacs-color-contrast ink (face-background face nil t)) 4.5)))))
  (let ((question '(("Which?" :multi t :options ("First" "Second") :notes (("First" . "Note")))))
        (item (romacs-click-menu--row :kind 'item :enabled t :label "Open" :keys "C-o"))
        (kill (romacs-click-menu--item "Kill" 'ibuffer-do-delete '(kill) nil)))
    (romacs-complete-buffer-tests--overlay
     'romacs-agent-ask-row (romacs-agent-ask-text "Ask" question '((0 "First")))
     '("First" "Second" "1" "Note" "Other" "Send"))
    (let ((text (car (romacs-click-menu--text (list item kill) 60))))
      (romacs-complete-buffer-tests--overlay 'romacs-click-menu-row text '("Open" "C-o"))
      (romacs-complete-buffer-tests--overlay 'romacs-click-menu-row text '("Kill") (romacs-theme-test-danger-least theme))
      (cl-flet ((ink (word) (face-foreground (get-text-property (string-search word text) 'face text) nil t)))
        (should-not (romacs-color-alike-p (ink "Open") (ink "Kill")))))))

(ert-deftest romacs-complete-play-only-the-selected-preview ()
  (save-window-excursion
    (let ((romacs-complete--preview-window (split-window-below))
          (romacs-complete--preview-state nil) (romacs-complete--preview-timer nil)
          (romacs-complete--provider #'romacs-complete-preview-file)
          (romacs-complete--input '("a" . 1)) (romacs-complete--index 0)
          (romacs-complete--candidates ["a.mp3" "b.mp3"])
          (display (generate-new-buffer romacs-complete--preview-buffer)) played)
      (set-window-buffer romacs-complete--preview-window display)
      ;; SMELL(test-stub): record the requested file without launching an audio player.
      (cl-letf (((symbol-function 'romacs-media-preview--start)
                 (lambda (ov) (push (overlay-get ov 'romacs-media-file) played))))
        (unwind-protect
            (progn
              (romacs-complete--preview nil)
              (romacs-complete--preview-draw romacs-complete--preview-state '(media "a.mp3" 80 10))
              (romacs-complete-play-preview)
              (setq romacs-complete--index 1)
              (romacs-complete--preview nil)
              (should-error (romacs-complete-play-preview) :type 'user-error)
              (should (equal played '("a.mp3"))))
          (romacs-complete--preview-stop)
          (kill-buffer display))))))

(ert-deftest romacs-complete-group-contrast ()
  (require 'romacs-agent-ask)
  (require 'romacs-click-menu)
  (mapc #'require '(romacs-theme romacs-popup-view hl-line romacs-list-select
                    calendar-floater romacs-attach-core romacs-search-floater))
  (let* ((enabled custom-enabled-themes)
         (custom-theme-load-path (list (expand-file-name "themes" data-directory)))
         (title (get-text-property 0 'face (romacs-complete--format-group-title "Stored" "Map collection")))
         (counter (with-temp-buffer
                    (let ((romacs-complete--total 8) (romacs-complete--index 0))
                      (get-text-property 2 'face (romacs-complete--count-suffix)))))
         (drawer (with-temp-buffer
                   (romacs-popup-style-bands (current-buffer))
                   (or (cadr (assq 'help-key-binding face-remapping-alist)) 'help-key-binding)))
         (faces (buffer-local-value 'face-remapping-alist (romacs-complete--candidates-buffer)))
         (name (or (cadr (assq 'default faces)) 'default)))
    (unwind-protect
        (dolist (row romacs-theme-bundled)
          (load-theme (car row) t)
          (ert-info ((symbol-name (car row)))
            (should (>= (romacs-color-contrast (face-foreground counter nil t)
                                               (face-background 'romacs-layer-glass nil t)) 4.5))
            (should (>= (romacs-color-contrast (face-foreground drawer nil t)
                                               (face-background 'romacs-popup-drawer-header nil t)) 4.5))
            (romacs-complete-buffer-tests--selected (car row))
            (romacs-complete-buffer-tests--match)
            (romacs-complete-buffer-tests--contrast 'romacs-layer-glass faces)
            (romacs-complete-buffer-tests--contrast 'romacs-complete-current faces))
          (dolist (surface '(romacs-layer-glass romacs-popup))
            (let* ((bg (face-background surface nil t))
                   (label (face-foreground title nil t))
                   (ink (face-foreground name nil t)))
              (ert-info ((format "%s on %s" (car row) surface))
                (should (>= (romacs-color-contrast (face-foreground 'romacs-complete-prompt nil t) bg) 4.5))
                (should (>= (romacs-color-contrast label bg) 4.5))
                (should (< (romacs-color-contrast label bg) (romacs-color-contrast ink bg)))
                (should (eq (face-attribute title :weight nil t) 'bold))
                (should-not (memq (face-attribute title :slant nil t) '(italic oblique)))))))
      (mapc #'disable-theme custom-enabled-themes)
      (mapc #'enable-theme (reverse enabled)))))

(ert-deftest romacs-complete-cut-stays-in-the-row ()
  (let* ((rows '(nil (0 "Air" "" "Standing waves in a column of air")))
         (line (nth 2 (romacs-complete--arrange-candidates rows 1 0 20 nil nil))))
    (should (string-suffix-p " …\n" line))
    (should (<= (string-width (string-trim-right line)) 20))))

(ert-deftest romacs-complete-cuts-words-and-sizes ()
  (cl-flet ((line (note file width)
              (let* ((text (propertize note 'face 'romacs-ui-muted))
                     (rows (list file (list 0 "Air" "" text)))
                     (row (nth 2 (romacs-complete--arrange-candidates rows 1 nil width nil nil))))
                (should (eq (get-text-property (string-search "…" row) 'face row) 'romacs-ui-muted))
                row)))
    (should (equal (line "Call completion-at-point" nil 17) "Air  Call …\n"))
    (should (equal (line "Call completion-at-point" nil 18) "Air  Call complet…\n"))
    (should (equal (line "which definition to visit" nil 16) "Air  which …\n"))
    (should (equal (line "abcdefghijk" nil 13) "Air  abcdefg…\n"))
    (should (equal (line "  12345" 'file 8) "Air  …\n"))))

(ert-deftest romacs-complete-plain-group-heading ()
  (let ((romacs-complete--candidates ["Notes: Air"])
        (romacs-complete--total 1)
        (completion-extra-properties
         (list :group-function (lambda (_ transform) (if transform "Air" "Notes")))))
    (cl-letf (((symbol-function 'romacs-complete--window-width) (lambda () 40)))
      (should (equal (romacs-complete--panel-lines) '("Notes\n" "Air\n"))))))

(ert-deftest romacs-complete-matches-agree-across-result-lists ()
  ;; A group may add matches after the completion style has run.
  (require 'library-ui-results)
  (require 'romacs-search-floater)
  (require 'romacs-mail-find)
  (require 'ecomplete)
  (require 'apropos)
  (let ((ecomplete-database '((mail ("air" 1 1 "air@example.org")))))
    (should (eq (get-text-property 0 'face (ecomplete-get-matches 'mail "air")) 'romacs-complete-match)))
  (should (eq apropos-match-face 'romacs-complete-match))
  (let* ((romacs-complete--candidates ["Notes: Air"])
         (romacs-complete--total 1)
         (completion-extra-properties
          (list :group-function (lambda (_ transform)
                                  (if transform (propertize "Air" 'face 'completions-common-part) "Notes"))))
         (row (cadr (nth 2 (romacs-complete--prepare-rows 0 2))))
         (face (get-text-property 0 'face row))
         (library (library-ui-results--matches "Air" "air")))
    (should (eq (cadr (assq face (romacs-complete--row-faces nil))) 'romacs-complete-match))
    (with-temp-buffer
      (completion-list-mode)
      (should (eq (cadr (assq face face-remapping-alist)) 'romacs-complete-match)))
    (dolist (role (list (get-text-property 0 'face library) 'romacs-search-match))
      (should (eq (face-attribute role :inherit) 'romacs-complete-match)))
    (with-temp-buffer
      (romacs-mail-find-track-row)
      (should (memq 'romacs-complete-match (cdr (assq 'romacs-mail-match face-remapping-alist)))))))

(ert-deftest romacs-complete-sticky-heading-keeps-boundaries ()
  (with-temp-buffer
    (let ((romacs-complete-count 5)
          (completion-extra-properties
           (list :group-function (lambda (s transform)
                                   (if transform (substring s 1) (substring s 0 1))))))
      (dolist (pair (romacs-complete--compute '("" . 0) '("Aone" "Atwo" "Athree" "Bfour" "Bfive" "Bsix") nil nil t))
        (set (car pair) (cdr pair)))
      (cl-letf (((symbol-function 'romacs-complete--window-width) (lambda () 40)))
        (dotimes (i 6)
          (romacs-complete--goto i)
          (let ((lines (romacs-complete--panel-lines)) title)
            (should (= (length lines) 5))
            (when (< i 3)
              (should (equal (car (last lines)) "\n")))
            (should (equal (get-text-property 0 'romacs-complete-index
                                             (nth romacs-complete--current-line lines)) i))
            (dolist (line lines)
              (if-let* ((n (get-text-property 0 'romacs-complete-index line)))
                  (should (equal title (if (< n 3) "A\n" "B\n")))
                (setq title line)))))))))

(ert-deftest romacs-complete-note-column-across-pages ()
  (pcase-dolist (`(,width ,column) '((51 18) (81 26)))
    (with-temp-buffer
      (let ((romacs-complete-count 3)
            (minibuffer-completion-table '("cat" "sparrow" "dog" "red squirrel" "blackbird"
                                           "great spotted woodpecker" "fox" "barn owl" "grey heron"))
            (completion-extra-properties (list :annotation-function (lambda (_) "note"))))
        (cl-letf (((symbol-function 'romacs-complete--window-width) (lambda () width)))
          (romacs-complete--update)
          (dotimes (i romacs-complete--total)
            (romacs-complete--goto i)
            (dolist (line (romacs-complete--panel-lines))
              (let* ((index (get-text-property 0 'romacs-complete-index line))
                     (name (aref romacs-complete--candidates index)))
                (should (= (string-search "note" line) (max column (+ 2 (string-width name)))))))))))))

(ert-deftest romacs-complete-note-column-on-identical-refresh ()
  (with-temp-buffer
    (let ((romacs-complete-count 2)
          (minibuffer-completion-table '("albatross" "ant" "ape" "asp"))
          (completion-extra-properties
           (list :affixation-function
                 (lambda (names)
                   (mapcar (lambda (s) (list s (if (equal s "asp") "long " "") "note")) names)))))
      (cl-letf (((symbol-function 'romacs-complete--window-width) (lambda () 81)))
        (romacs-complete--update)
        (let ((column (string-search "note" (car (romacs-complete--panel-lines)))))
          (romacs-complete--goto 3)
          (should (= column (string-search "note" (cadr (romacs-complete--panel-lines)))))
          (setq romacs-complete--input t) ; As in romacs-complete-refresh.
          (romacs-complete--update)
          (let ((last (cadr (romacs-complete--panel-lines))))
            (should (string-search "long asp" last))
            (should (= column (string-search "note" last)))))))))

(ert-deftest romacs-complete-note-column-after-refresh-and-resize ()
  (with-temp-buffer
    (let ((width 41) (romacs-complete-count 2)
          (minibuffer-completion-table '("air" "ant"))
          (completion-extra-properties
           (list :affixation-function
                 (lambda (names) (mapcar (lambda (s) (list s "* " "note")) names)))))
      (cl-letf (((symbol-function 'romacs-complete--window-width) (lambda () width)))
        (insert "a")
        (romacs-complete--update)
        (should (= (string-search "note" (car (romacs-complete--panel-lines))) 7))
        (setq minibuffer-completion-table '("air" "ant" "arctic goose"))
        (goto-char (point-min))
        (romacs-complete--update)
        (should (= (string-search "note" (car (romacs-complete--panel-lines))) 14))
        (setq width 81)
        (should (= (string-search "note" (car (romacs-complete--panel-lines))) 16))
        (romacs-complete--goto 2)
        (dolist (line (romacs-complete--panel-lines))
          (should (= (string-search "note" line) 16)))))))

(ert-deftest romacs-complete-note-column-stays-until-new-input ()
  (with-temp-buffer
    (let ((romacs-complete-count 2)
          (minibuffer-completion-table '("aardvark" "bat" "considerably-longer" "bar"))
          (completion-extra-properties (list :annotation-function (lambda (_) "note"))))
      (cl-letf (((symbol-function 'romacs-complete--window-width) (lambda () 40)))
        (romacs-complete--update)
        (let ((at (string-search "note" (car (romacs-complete--panel-lines)))))
          (romacs-complete--goto 2)
          (should (= at (string-search "note" (car (romacs-complete--panel-lines)))))
          (romacs-complete--goto 3)
          (let ((lines (romacs-complete--panel-lines)))
            (should (string-search "considerably-longer  note" (car lines)))
            (should (= at (string-search "note" (cadr lines)))))
          (insert "b")
          (romacs-complete--update)
          (should (< (string-search "note" (car (romacs-complete--panel-lines))) at)))))))

(defun romacs-complete-tests--bounded (compute clamp count)
  "Check COMPUTE takes at most COUNT steps and a second pass stays put."
  (let ((calls 0))
    (cl-letf (((symbol-function 'romacs-complete--in-view)
               (lambda (&rest args)
                 (when (> (cl-incf calls) count) (ert-fail "Scroll passed a screen"))
                 (apply clamp args))))
      (let ((top (funcall compute count)))
        (setq calls 0)
        (should (= (funcall compute count) top))
        top))))

(defun romacs-complete-tests--screens (exercise)
  (with-temp-buffer
    (let ((romacs-complete--total 20)
          (romacs-complete--candidates (make-vector 20 "item"))
          (compute (symbol-function 'romacs-complete--compute-scroll))
          (clamp (symbol-function 'romacs-complete--in-view)))
      (cl-letf (((symbol-function 'romacs-complete--window-width) (lambda () 40))
                ((symbol-function 'romacs-complete--rows) (lambda () romacs-complete-count))
                ((symbol-function 'romacs-complete--compute-scroll)
                 (apply-partially #'romacs-complete-tests--bounded compute clamp)))
        (dolist (untitled '("A" "B" "H" nil ungrouped))
          (let* ((groups ["A" "A" "B" "B" "B" "C" "D" "D" "E" "E" "E" "E" "F" "G" "G" "H" "H" "H" "H" "H"])
                 (romacs-complete--titles (unless (eq untitled 'ungrouped)
                                            (cl-substitute nil untitled groups :test #'equal)))
                 (completion-extra-properties
                  (and romacs-complete--titles (list :group-function (lambda (s transform) (and transform s))))))
            (dolist (romacs-complete-count (number-sequence 1 12))
              (funcall exercise))))))))

(ert-deftest romacs-complete-wheel-reaches-both-ends ()
  (romacs-complete-tests--screens
   (lambda ()
     (dolist (step '(1 2 3))
       (dolist (delta (list step (- step)))
         (romacs-complete--goto (if (> delta 0) 18 1))
         (should (= (length (romacs-complete--panel-lines)) romacs-complete-count))
         (romacs-complete--goto (if (> delta 0) 0 19))
         (romacs-complete--panel-lines)
         (romacs-complete-tests--roll delta))))))

(ert-deftest romacs-complete-steps-stay-on-screen ()
  (romacs-complete-tests--screens
   (lambda ()
     (let (visible)
       (dolist (i (append (number-sequence 0 19) (number-sequence 19 0 -1)))
         (romacs-complete--goto i)
         (let* ((lines (romacs-complete--panel-lines))
                (ids (delq nil (mapcar (lambda (s) (get-text-property 0 'romacs-complete-index s)) lines))))
           (when (memq i visible) (should (equal ids visible)))
           (should (eq i (get-text-property 0 'romacs-complete-index (nth romacs-complete--current-line lines))))
           (setq visible ids)))))))

(ert-deftest romacs-complete-pages-leave-no-gaps ()
  (romacs-complete-tests--screens
   (lambda ()
     (dolist (direction '(1 -1))
       (let ((edge (if (> direction 0) 19 0)) seen done)
         (romacs-complete--goto (- 19 edge))
         (while (not done)
           (let* ((lines (romacs-complete--panel-lines))
                  (ids (delq nil (mapcar (lambda (s) (get-text-property 0 'romacs-complete-index s)) lines))))
             (should (= romacs-complete-count (length lines)))
             (should (memq romacs-complete--index ids))
             (should (cl-set-difference ids seen))
             (setq done (memq edge ids) seen (append ids seen))
             (unless done (romacs-complete-scroll-up direction))))
         (should (= edge romacs-complete--index))
         (should-not (cl-set-difference (number-sequence 0 19) seen)))))))

(defun romacs-complete-tests--roll (delta)
  "Wheel by DELTA to the end, checking each redraw."
  (let ((edge (if (> delta 0) 19 0)) done)
    (while (not done)
      (let ((old romacs-complete--scroll))
        (romacs-complete--scroll-by delta romacs-complete-count)
        (let* ((lines (romacs-complete--panel-lines))
               (ids (mapcar (lambda (s) (get-text-property 0 'romacs-complete-index s)) lines)))
          (should (= (length lines) romacs-complete-count))
          (should (memq romacs-complete--index ids))
          (should (eq (car (remq nil ids)) romacs-complete--scroll))
          (setq done (memq edge ids))
          (unless done (should (> (* delta (- romacs-complete--scroll old)) 0))))))))

(defvar buffer-name-history)

;; SMELL(phantom-stub): the test itself defines the function whose help it reads
(ert-deftest romacs-complete-help-sees-new-definitions ()
  (require 'romacs-help-completion)
  (let ((completion-styles '(fzf)) (completion-category-defaults nil))
    (cl-flet ((listed ()
                (with-temp-buffer
                  (seq-contains-p
                   (alist-get 'romacs-complete--candidates
                              (romacs-complete--compute '("" . 0) #'help--symbol-completion-table
                                                        #'fboundp nil t nil t))
                   "romacs-test-new-definition" #'equal))))
      (should-not (listed))
      (cl-letf (((symbol-function 'romacs-test-new-definition) #'ignore))
        (should (listed))))))

(ert-deftest romacs-complete-multiple-keeps-list-order ()
  (require 'crm)
  (with-temp-buffer
    (dlet ((crm-completion-table '("Low" "Medium" "High")))
      (should (equal (alist-get 'romacs-complete--candidates
                                (romacs-complete--compute '("" . 0) #'crm--collection-fn nil nil t nil t))
                     ["Low" "Medium" "High"])))))

(ert-deftest romacs-complete-obarray-opens-with-letters ()
  (with-temp-buffer
    (let ((table (obarray-make)) (completion-styles '(basic)))
      (dolist (name '("%" "Z" "(setf x)" "beta" "1a")) (intern name table))
      (should (equal (alist-get 'romacs-complete--candidates
                                (romacs-complete--compute '("" . 0) table nil nil t))
                     ["beta" "Z" "%" "(setf x)" "1a"])))))

(ert-deftest romacs-complete-opening-without-snapshot ()
  (with-temp-buffer
    (let ((completion-styles '(basic))
          (table (completion-table-case-fold '("zulu" "beta" "alpha"))))
      (dolist (category '(command symbol-help))
        (let ((completion-extra-properties (list :category category)))
          (should (equal (alist-get 'romacs-complete--candidates
                                    (romacs-complete--compute '("" . 0) table nil nil t nil t))
                         ["alpha" "beta" "zulu"])))))))

(ert-deftest romacs-complete-field-offer-shows-its-key ()
  (let ((line (romacs-complete--format-candidate "Chapter" "" "" 0 40 -1 2 '("TAB" . 1) nil)))
    (should (eq (get-text-property (string-search "TAB" line) 'face line) 'romacs-popup-key))))

(ert-deftest romacs-complete-long-name-keeps-key-and-readable-note ()
  (let* ((key (propertize "C-x" 'face 'romacs-popup-key))
         (suffix (concat "Useful description  " key))
         (row (lambda (width)
                (romacs-complete--format-candidate "longer-name" "" suffix 0 width nil nil nil nil 5))))
    (let* ((line (funcall row 36))
           (face (get-text-property (string-search "C-x" line) 'face line))
           (faces (buffer-local-value 'face-remapping-alist (romacs-complete--candidates-buffer))))
      (should (eq (or (cadr (assq face faces)) face) 'romacs-popup-key)))
    (dolist (width '(25 36))
      (should (string-suffix-p "C-x\n" (funcall row width))))
    (should (string-search "longer-name  Useful" (funcall row 36)))
    (should-not (string-search "Useful" (funcall row 25)))))

(ert-deftest romacs-complete-long-name-leaves-other-notes ()
  (let ((rows '(nil (0 "abcdefghij" "" "zz note"))))
    (should (equal (nth 2 (romacs-complete--arrange-candidates rows 1 nil 20 nil nil)) "abcdefghij  zz note\n")))
  (let* ((rows '(nil (0 "short" "" "function") (1 "one-very-long-command-name" "" "variable")))
         (lines (cddr (romacs-complete--arrange-candidates rows 2 0 32 nil nil))))
    (should (string-search "function" (car lines)))
    (should (equal (cadr lines) "one-very-long-command-name\n"))))

(ert-deftest romacs-complete-opening-policy ()
  (with-temp-buffer
    (let ((buffer-name-history '("zz"))
          (names '("zz" "yyyy" "ddd" "b" "aa")))
      (cl-flet ((order (props)
                  (let ((completion-extra-properties props))
                    (alist-get 'romacs-complete--candidates
                               (romacs-complete--compute '("" . 0) names nil nil t nil 'buffer-name-history)))))
        (let ((romacs-complete-sort-function #'reverse))
          (should (equal (order nil) ["aa" "b" "ddd" "yyyy" "zz"])))
        (let ((romacs-complete-sort-override-function #'reverse))
          (should (equal (order '(:display-sort-function identity)) ["aa" "b" "ddd" "yyyy" "zz"])))
        (should (equal (order '(:category file)) ["zz" "b" "aa" "ddd" "yyyy"]))
        (setq buffer-name-history '("b") romacs-complete-sort--history nil)
        (should (equal (order '(:category imenu :display-sort-function identity))
                       ["zz" "yyyy" "ddd" "b" "aa"]))))))

(ert-deftest romacs-complete-reader-reset ()
  (with-temp-buffer
    (let ((romacs-complete-mode t) (minibuffer-completion-table '("alpha")))
      (dolist (completion-extra-properties '((:annotation-function identity) nil))
        (romacs-complete--setup)
        (unwind-protect
            (progn
              (romacs-complete--update)
              (should (= (romacs-complete--panel-width 1400 10)
                         (if completion-extra-properties 1000 600))))
          (romacs-complete--detach))))))

;; SMELL(phantom-stub): an autoload of a command that is not there is what it describes
(ert-deftest romacs-complete-autoload-note ()
  (cl-letf (((symbol-function 'romacs-test-command)
             '(autoload "no-such-command" "Read \\[goto-char] here.\nMore about (fn X).\n\n(fn ARG)" t))
            ((symbol-function 'minibuffer-selected-window) #'selected-window))
    (let ((note (caddar (read-extended-command--affixation '("romacs-test-command")))))
      (should (string-search (substitute-command-keys "Read \\[goto-char] here.") note))
      (should-not (string-search "More about" note))
      (let (text)
        (romacs-complete--command-preview "romacs-test-command" 60 12 (lambda (s) (setq text s)))
        (should (string-suffix-p "More about (fn X)." text)))
      (should (autoloadp (symbol-function 'romacs-test-command))))))

(ert-deftest romacs-complete-command-name-order ()
  (with-temp-buffer
    (let ((completion-extra-properties '(:category command))
          (completion-styles '(fzf))
          (names '("2c" "Za" "ab" "Aa" "ax" "!a" "ba" "9a")))
      (should (equal (alist-get 'romacs-complete--candidates
                                (romacs-complete--compute '("" . 0) names nil nil t))
                     ["Aa" "ab" "ax" "ba" "Za" "!a" "2c" "9a"]))
      (should (equal (alist-get 'romacs-complete--candidates
                                (romacs-complete--compute '("a" . 1) '("aZ" "ab") nil nil t nil t))
                     ["ab" "aZ"])))))

(ert-deftest romacs-complete-command-key-changes-during-read ()
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (use-local-map (make-sparse-keymap))
      (cl-letf (((symbol-function 'romacs-test-command) (lambda () (interactive))))
        (local-set-key [f7] 'romacs-test-command)
        (read-extended-command-mode 1)
        (cl-flet ((note () (caddar (read-extended-command--affixation '("romacs-test-command")))))
          (should (string-search "f7" (note)))
          (local-unset-key [f7])
          (local-set-key [f8] 'romacs-test-command)
          (should (string-search "f8" (note))))))))

(ert-deftest romacs-complete-command-quotes ()
  (with-temp-buffer
    (let ((text-quoting-style 'curve) (calls 0)
          (hit (propertize "goto-char" 'face 'match)))
      (cl-letf (((symbol-function 'documentation)
                 (lambda (&rest _) (cl-incf calls) "Run `find' and stop.\nMore.")))
        (read-extended-command-mode 1)
        (read-extended-command--affixation '("goto-char"))
        (let ((row (car (read-extended-command--affixation (list hit)))))
          (should (= calls 1))
          (should (eq hit (car row)))
          (should (string-search "‘find’" (caddr row))))
        (read-extended-command-mode -1)
        (read-extended-command-mode 1)
        (read-extended-command--affixation '("goto-char"))
        (should (= calls 2))))))

(ert-deftest romacs-complete-note-width ()
  (with-temp-buffer
    (let ((minibuffer-completion-table '("abc"))
          (completion-extra-properties (list :annotation-function #'identity)))
      (romacs-complete--update)
      (should (= (romacs-complete--panel-width 1400 10) 1000))
      (setq completion-extra-properties nil)
      (insert "a")
      (romacs-complete--update)
      (should (= (romacs-complete--panel-width 1400 10) 1000))
      (should (= (romacs-complete--panel-width 620 10) 620))))
  (with-temp-buffer
    (let ((minibuffer-completion-table '("abc")))
      (romacs-complete--update)
      (should (= (romacs-complete--panel-width 1400 10) 600)))))

(ert-deftest romacs-complete-empty-order ()
  (with-temp-buffer
    (let ((buffer-name-history '("zz")) (completion-styles '(fzf))
          (names '("zz" "yyyy" "ddd" "b" "aa")))
      (use-local-map (make-sparse-keymap))
      (local-set-key (kbd "C-c C-y") 'yyyy)
      (cl-flet ((order (props &optional default)
                  (let ((completion-extra-properties props))
                    (alist-get 'romacs-complete--candidates
                               (romacs-complete--compute '("" . 0) names nil default t nil 'buffer-name-history)))))
        (should (equal (order nil) ["zz" "yyyy" "ddd" "b" "aa"]))
        (should (equal (order '(:cycle-sort-function reverse) "b") ["b" "zz" "aa" "ddd" "yyyy"]))
        (should (equal (order '(:category command)) ["zz" "yyyy" "aa" "b" "ddd"]))))))

(ert-deftest romacs-complete-rank-ties ()
  (with-temp-buffer
    (let ((completion-styles '(fzf)) (buffer-name-history '("abc" "aax")))
      (should (equal (alist-get 'romacs-complete--candidates
                                (romacs-complete--compute '("ab" . 2) '("a_b" "abcd" "able") nil nil t nil 'buffer-name-history))
                     ["abcd" "able" "a_b"]))
      (should (equal (alist-get 'romacs-complete--candidates
                                (romacs-complete--compute '("a" . 1) '("aaz" "aay" "aax" "abc" "a") nil nil t
                                                          nil 'buffer-name-history))
                     ["a" "abc" "aax" "aay" "aaz"])))))

(ert-deftest romacs-complete-command-doc-source ()
  (let ((note (caddar (read-extended-command--affixation '("abort-minibuffers")))))
    (should (string-search "minibuffer" note))
    (should-not (string-match-p "[.]c:[0-9]" note))))

(ert-deftest romacs-complete-command-doc-column ()
  (with-temp-buffer
    (let ((romacs-complete--candidates ["find-file" "find-file-other-window" "find-file-read-only-other-frame"])
          (romacs-complete--index 2) (romacs-complete--total 3)
          (completion-extra-properties '(:category command :affixation-function read-extended-command--affixation)))
      (let* ((rows (romacs-complete--prepare-rows 0 3))
             (draw (lambda (width) (cddr (romacs-complete--layout
                                          rows 3 2 width nil nil nil romacs-complete--candidates)))))
        ;; Two cells for the command icon, also when the host has no icon font.
        (dolist (row (cdr rows)) (setf (nth 2 row) "  "))
        ;; Give ordinary names room and keep the notes aligned as matches narrow.
        (pcase-let* ((`(,a ,b ,c) (funcall draw 74))
                     (at (string-search "Edit" a))
                     (matches ["find-file"]))
          (should (string-search "find-file-read-only-other-frame" c))
          (should at)
          (dolist (line (list b c)) (should (equal at (string-search "Edit" line))))
          (romacs-complete--reset-column matches)
          (let ((line (nth 2 (romacs-complete--layout (seq-take rows 2) 1 0 74 nil nil nil matches))))
            (should (equal at (string-search "Edit" line)))))
        (pcase-let ((`(,a ,b ,c) (funcall draw 60)))
          (should (string-match-p "find-.*….*frame  " c))
          (dolist (line (list b c)) (should (equal (string-search "Edit" a) (string-search "Edit" line))))
          (should (equal (romacs-complete--candidate) "find-file-read-only-other-frame")))
        ;; If the column cannot hold a recognisable name, leave its note out.
        (let ((line (cadr (funcall draw 36))))
          (should (string-search "find-file-other-window" line))
          (should-not (string-search "Edit" line)))))))

(ert-deftest romacs-complete-command-columns ()
  (with-temp-buffer
    (switch-to-buffer (current-buffer))
    (use-local-map (make-sparse-keymap))
    (local-set-key (kbd "C-c C-g") #'goto-char)
    (let* ((romacs-icons-mode nil)
           (romacs-complete--candidates ["goto-char" "forward-char" "find-file"])
           (romacs-complete--total 3)
           (completion-extra-properties '(:category command :affixation-function read-extended-command--affixation))
           (rows (romacs-complete--prepare-rows 0 2))
           (draw (lambda (n) (cddr (romacs-complete--arrange-candidates rows 2 0 n nil nil))))
           (wide (funcall draw 100))
           (short (car (funcall draw 20))))
      (should (string-search (romacs-first-line (documentation 'goto-char t)) (car wide)))
      (should (string-suffix-p (concat (key-description (where-is-internal #'goto-char nil t)) "\n") short))
      (should (memq 'romacs-popup-key (ensure-list (get-text-property (- (length short) 2) 'face short))))
      (should (equal (car (funcall draw 12)) "goto-char\n")))))

(ert-deftest romacs-complete-kind-column ()
  (let* ((romacs-complete--candidates ["a" "long"])
         (romacs-complete--total 2)
         (completion-extra-properties (list :company-kind (lambda (name) (if (equal name "a") 'class 'function))))
         (draw (lambda () (cddr (romacs-complete--arrange-candidates
                                 (romacs-complete--prepare-rows 0 2) 2 0 40 nil nil))))
         (lines (funcall draw)))
    (should (= (string-search "class" (car lines)) (string-search "function" (cadr lines))))
    (setq completion-extra-properties (list :company-kind (lambda (_) 'function)))
    (should (equal (funcall draw) '("a\n" "long\n")))))


(ert-deftest romacs-complete-history-belongs-to-the-reader ()
  (with-temp-buffer
    (let ((minibuffer-completion-table '("a" "long"))
          (minibuffer-history-variable 'buffer-name-history)
          (buffer-name-history '("long"))
          (minibuffer-default nil))
      (should (equal (alist-get 'romacs-complete--candidates
                                (romacs-complete--reader-compute '("" . 0))) ["long" "a"]))
      (should (equal (alist-get 'romacs-complete--candidates
                                (romacs-complete--compute '("" . 0) minibuffer-completion-table nil nil t))
                     ["a" "long"])))))


(ert-deftest romacs-complete-rows-travel-without-their-table ()
  (with-temp-buffer
    (let* ((source (current-buffer))
           (drawing nil)
           (check (lambda () (should (and (not drawing) (eq source (current-buffer))))))
           (table (lambda (str pred action)
                    (funcall check)
                    (complete-with-action action '("one" "two") str pred)))
           (annotation (lambda (_) (funcall check) "!"))
           (affix (lambda (xs) (funcall check)
                    (mapcar (lambda (x) (list x "> " "!")) xs)))
           (romacs-complete-group-format "[%s]")
           (group (lambda (x transform) (funcall check) (if transform x "Names"))))
      (dolist (fn (list (list :annotation-function annotation)
                        (list :affixation-function affix)))
        (let ((completion-extra-properties (append fn (list :group-function group))))
          (dolist (pair (romacs-complete--compute '("" . 0) table nil nil t))
            (set (car pair) (cdr pair)))
          (should (equal (cddr (romacs-complete--arrange-candidates
                                (romacs-complete--prepare-rows 0 2) 2 0 40 nil nil 0))
                         (if (eq (car fn) :annotation-function)
                             (list "[Names]\n" "one!\n") (list "[Names]\n" "> one!\n"))))
          (let* ((rows (romacs-complete--prepare-rows 0 1))
                 (draw (lambda () (romacs-complete--arrange-candidates rows 2 0 40 nil nil))))
            (setq drawing t)
            (let ((here (funcall draw))
                  (expected (if (eq (car fn) :annotation-function) "one!\n" "> one!\n")))
              (should (equal (cddr here) (list "[Names]\n" expected)))
              (with-temp-buffer
                (setq-local romacs-complete--index 1)
                (should (equal-including-properties here (funcall draw)))))
            (setq drawing nil)))))))

(ert-deftest romacs-buffer-completion-queries-do-not-list-buffers ()
  (let ((table (internal-complete-buffer-except))
        (predicate (lambda (_) (ert-fail "A query called the completion predicate"))))
    (cl-letf (((symbol-function 'buffer-list)
               (lambda (&rest _) (ert-fail "A query walked the buffer list"))))
      (should (equal (completion-boundaries "s" table predicate "u") '(0 . 1)))
      (should (eq (completion-metadata-get (completion-metadata "s" table predicate)
                                           'category)
                  'buffer)))))

(defun romacs-buffer-completion-tests--rows (table)
  (with-temp-buffer
    (dolist (var romacs-complete--locals)
      (set (make-local-variable (car var)) (cdr var)))
    (let ((minibuffer-completion-table table)
          (minibuffer-completion-predicate nil)
          (minibuffer-history-variable 'buffer-name-history)
          (minibuffer-default "subr.el")
          (buffer-name-history '("simple.el" "subr.el"))
          (completion-styles '(fzf))
          (completion-category-defaults nil)
          (completion-category-overrides nil)
          (romacs-complete-count 12)
          (keys "subrfilesimple"))
      (cl-letf (((symbol-function 'romacs-complete--window-width) (lambda () 100)))
        (cl-loop for end from 1 to (length keys)
                 for input = (substring keys 0 end)
                 for state = (let ((romacs-complete--metadata (completion-metadata input table nil)))
                               (romacs-complete--reader-compute (cons input end)))
                 do (dolist (pair state) (set (car pair) (cdr pair)))
                 collect (list input romacs-complete--candidates
                               (romacs-complete--panel-lines)
                               romacs-complete--current-line))))))

(ert-deftest romacs-buffer-switch-preserves-candidate-order-and-rows ()
  (let* ((excluded "subrfile")
         (buffers (mapcar #'get-buffer-create
                          (append (list excluded "subr.el" "simple.el" "subrfilesimple.el"
                                        "subr-file-simple.el" "subr-file.el" " *subrfilesimple*")
                                  (cl-loop for n below 16 collect (format "su-example-%02d.el" n)))))
         (reference (apply-partially #'completion-table-with-predicate
                                     #'internal-complete-buffer
                                     (lambda (entry) (not (equal (car entry) excluded))) nil)))
    (unwind-protect
        (let ((expected (romacs-buffer-completion-tests--rows reference))
              (actual (romacs-buffer-completion-tests--rows
                       (internal-complete-buffer-except excluded))))
          (should (= (length actual) 14))
          (should (= (length (nth 2 (car actual))) 12))
          (dolist (pair (cl-mapcar #'cons actual expected))
            (should (equal-including-properties (car pair) (cdr pair)))))
      (mapc #'kill-buffer buffers))))

(ert-deftest romacs-complete-shorter-field-retains-suffix ()
  "A short mailbox can replace a long name without losing the closing group."
  (should (equal ")" (completion--merge-suffix "to:(a@b.c" (length "to:(Alexandra Example") ")")))
  (should (equal "calc" (completion--merge-suffix "~/a/lisp/" (length "~/a/li") "/calc"))))

(ert-deftest romacs-complete-insert-replaces-only-the-field-at-point ()
  "A term completed amid the input keeps the input after it."
  (with-temp-buffer
    (dolist (var romacs-complete--locals)
      (set (make-local-variable (car var)) (cdr var)))
    (let ((minibuffer-completion-table
           (lambda (string pred action)
             (pcase action
               (`(boundaries . ,suffix)
                `(boundaries ,(string-match-p "[^ ]*\\'" string)
                             . ,(or (string-match-p " " suffix) (length suffix))))
               (_ (let ((start (string-match-p "[^ ]*\\'" string)))
                    (completion-table-with-context
                     (substring string 0 start) '("from:alice" "from:bob")
                     (substring string start) pred action))))))
          (minibuffer-completion-predicate nil)
          (completion-styles '(basic))
          (completion-category-defaults nil)
          (completion-category-overrides nil))
      (insert "is:unread from:al tag:inbox")
      (goto-char 18)
      (dolist (pair (romacs-complete--reader-compute (cons (buffer-string) (1- (point)))))
        (set (car pair) (cdr pair)))
      (romacs-complete-insert)
      (should (equal (buffer-string) "is:unread from:alice tag:inbox"))
      (should (= (point) 21)))))

(ert-deftest romacs-complete-layer-retries-edges-after-layout-arrives ()
  (with-temp-buffer
    (let ((failure '(error "Romacs VM posn-at-x-y in a displayed window is unsupported")))
      (cl-letf (((symbol-function 'minibuffer-selected-window) #'selected-window)
                ((symbol-function 'window-pixel-edges) (lambda (_) '(0 0 800 600)))
                ((symbol-function 'window-pixel-height) (lambda (_) 600))
                ((symbol-function 'frame-native-height) (lambda (_) 600))
                ((symbol-function 'posn-at-x-y)
                 (lambda (_ y window)
                   (when failure (signal (car failure) (cdr failure)))
                   (list window 1 (cons 0 y) 0 nil 1 '(0 . 0) nil '(0 . 5) '(10 . 20)))))
        (should (= (romacs-complete--snap-top 105 0) 105))
        (should (= (romacs-complete--bottom-space 205 20 nil) 0))
        (setq failure nil)
        (should (= (romacs-complete--snap-top 105 0) 100))
        (should (= (romacs-complete--bottom-space 205 20 nil) 15))))))

(ert-deftest romacs-complete-layer-stays-inside-its-frame ()
  "A window at the frame's top under a 3-line (81 px) minibuffer window
puts the layer's top above the frame; it is kept inside, as the right
and bottom edges keep it."
  (let* ((border 8) (window-top 6) (line 27) (mini 81)
         (top (- (+ window-top line) mini (* 2 border))))
    (should (< top 0))
    (should (equal (romacs-complete--fit (list 6 top 940 (+ mini (* 10 line))) border 1920 1080)
                   (list 6 0 940 351)))
    (should (equal (romacs-complete--fit (list 966 700 940 500) border 1920 1080)
                   (list 964 564 940 500)))
    (should (equal (romacs-complete--fit (list 10 10 3000 2000) border 1920 1080)
                   (list 0 0 1904 1064)))))

(provide 'romacs-complete-buffer-tests)
;;; romacs-complete-buffer-tests.el ends here
