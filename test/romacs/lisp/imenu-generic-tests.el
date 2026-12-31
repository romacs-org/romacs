;;; imenu-generic-tests.el --- Imenu by regexps  -*- lexical-binding: t -*-

(require 'ert)
(require 'imenu)
(require 'org-compat)
(require 'romacs-complete)
(require 'romacs-defaults)

(ert-deftest imenu-generic-skips-strings-and-comments ()
  "Only definitions in code are listed, by every pattern that finds them."
  (with-temp-buffer
    (insert "(defun a ())\n\"\n(defun in-string ())\n\"\n(defun b ())\n"
            "; (defun in-comment ())\n(defun c ())\n")
    (emacs-lisp-mode)
    (let* ((imenu-use-markers nil)
           (regexp "(defun \\([^ ]+\\)")
           (index (imenu--generic-function `((nil ,regexp 1) ("Again" ,regexp 1)))))
      (should (equal (assoc "Again" index)
                     '("Again" ("a" . 1) ("b" . 39) ("c" . 76))))
      (should (equal (seq-difference index (list (assoc "Again" index)))
                     '(("a" . 1) ("b" . 39) ("c" . 76)))))))

(ert-deftest imenu-lisp-struct-with-options ()
  (with-temp-buffer
    (insert "(cl-defstruct (example (:constructor make-example)) field)\n"
            "(cl-defstruct\n    (other (:constructor make-other)) field)\n")
    (emacs-lisp-mode)
    (let ((types (cdr (assoc "Types" (funcall imenu-create-index-function)))))
      (should (assoc "example" types))
      (should (assoc "other" types)))))

(ert-deftest imenu-lists-names-as-they-are-written ()
  "In a session a heading's words have spaces between them, not dots."
  (let* ((setting (assq 'imenu-space-replacement romacs-defaults-settings))
         (imenu-space-replacement (if setting (eval (cadr setting) t) imenu-space-replacement))
         (heading '("Seeds to order" . 1)) shown)
    (cl-letf (((symbol-function 'completing-read)
               (lambda (_prompt names &rest _) (car (setq shown (all-completions "" names))))))
      (should (equal (imenu--completion-buffer (list heading)) heading))
      (should (equal shown '("Seeds to order"))))))

(ert-deftest imenu-suffix-tells-children-of-long-sections-apart ()
  "A name comes before the sections it is in, which are dimmed."
  (let* ((imenu-flatten 'suffix) (imenu-space-replacement nil)
         (section "What the beds need before the first warm week of spring")
         (names (mapcar #'car (imenu--flatten-index-alist
                               `((,section . 1) (,section ("Sowing" . 2) ("Autumn" ("Sowing" . 3)))) t))))
    (should (equal names (list section (concat "Sowing  " section) (concat "Sowing  " section ":Autumn"))))
    (should (eq (get-text-property 6 'face (nth 2 names)) 'romacs-ui-kv-label))
    (should-not (get-text-property 0 'face (nth 2 names)))))

(ert-deftest imenu-suffix-aligns-parents ()
  (let ((imenu-flatten 'suffix) (imenu-space-replacement nil) (last-nonmenu-event ?i) rows)
    (with-temp-buffer
      (insert "* Garden\n** Sow\n** Harvest\n")
      (org-mode)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_ table &rest _)
                   (let ((minibuffer-completion-table table)
                         (romacs-complete--metadata (completion-metadata "" table nil))
                         (romacs-complete--candidates (vconcat (remove "*Rescan*" (all-completions "" table))))
                         (romacs-complete--total 3))
                     (let ((names (append romacs-complete--candidates nil)))
                       (should (equal names (mapcar #'car (romacs-complete--affixate names)))))
                     (setq rows (cddr (romacs-complete--arrange-candidates
                                       (romacs-complete--prepare-rows 0 3) 3 0 40 nil nil)))
                     (aref romacs-complete--candidates 1)))))
        (imenu-choose-buffer-index))
      (should (= (string-search "Garden" (nth 1 rows)) (string-search "Garden" (nth 2 rows)))))))

(ert-deftest imenu-lists-a-note-in-its-order ()
  "A note's headings are offered as they come, a parent before its children."
  (let ((imenu-flatten 'suffix) (imenu-space-replacement nil) (last-nonmenu-event ?i) offered)
    (with-temp-buffer
      (insert "* Zoo\n** Bear\n** Ant\n* Mill\n* Farm\n** Cow\n")
      (org-mode)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_ table &rest _)
                   (let* ((metadata (completion-metadata "" table nil))
                          (names (remove "*Rescan*" (all-completions "" table))))
                     (dolist (sort '(display-sort-function cycle-sort-function))
                       (push (funcall (or (completion-metadata-get metadata sort) (lambda (n) (sort n #'string<)))
                                      (copy-sequence names))
                             offered))
                     (car names)))))
        (imenu-choose-buffer-index))
      (dolist (names offered)
        (should (equal (mapcar #'substring-no-properties names)
                       '("Zoo" "Bear  Zoo" "Ant  Zoo" "Mill" "Farm" "Cow  Farm")))))))

(ert-deftest imenu-lists-skipped-levels-in-their-order ()
  "Whatever levels the headings of a note jump over, they keep their order."
  (let ((imenu-flatten 'suffix))
    (dolist (levels '((1 3 2 1) (1 4 3 2 1) (1 3 4 2 4 3 1 2) (1 4 2 3 1 3 3 2 4)))
      (with-temp-buffer
        (dolist (level levels) (insert (make-string level ?*) " H\n"))
        (org-mode)
        (let* ((org-imenu-depth 4)
               (places (mapcar (lambda (item) (marker-position (cdr item)))
                               (imenu--flatten-index-alist (org-imenu-get-tree) t))))
          (should (equal (length places) (length levels)))
          (should (equal places (sort (copy-sequence places) #'<))))))))

(ert-deftest imenu-offers-the-name-at-point-first ()
  "The place that empty input takes is on top, and the rest in their order."
  (let ((imenu-flatten 'suffix) (imenu-space-replacement nil) (imenu-auto-rescan t)
        (last-nonmenu-event ?i) offered)
    (with-temp-buffer
      (insert "* Zoo\n** Bear\n* Mill\n* Farm\n")
      (org-mode)
      (search-backward "Mill")
      (cl-letf (((symbol-function 'frame-creation-function) #'romacs--create-frame)
                (minibuffer-exit-hook
                 (list (lambda () (setq offered (append romacs-complete--candidates nil))))))
        (romacs-complete-mode 1)
        (unwind-protect
            (let ((executing-kbd-macro t) (unread-command-events (list ?\r)))
              (should (equal (car (imenu-choose-buffer-index)) "Mill")))
          (romacs-complete-mode -1)))
      (should (equal (mapcar #'substring-no-properties offered) '("Mill" "Zoo" "Bear  Zoo" "Farm"))))))

;;; imenu-generic-tests.el ends here
