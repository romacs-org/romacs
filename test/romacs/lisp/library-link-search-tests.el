;;; library-link-search-tests.el --- Targets in the mixed link reader  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'library-link-pick-tests)

(defun library-link-search-tests--insert (keys expected)
  "Use KEYS in the link prompt and check the inserted Markdown against EXPECTED."
  (erase-buffer)
  (execute-kbd-macro (kbd (concat "C-c C-l " keys " RET")))
  (should (equal (buffer-string) expected)))

(defun library-link-search-tests--updates ()
  "Run the completion update even for self-insert commands in a keyboard macro."
  (add-hook 'post-command-hook
            (lambda () (when minibuffer-completion-table (romacs-complete--update))) 90 t))

(ert-deftest library-link-search-namesakes ()
  "Completing a label selects it but leaves the same title in another group reachable."
  (library-link-pick-tests--catalog
    (library-ui-tests--add '(("demo:book" "Filtration" :type book :year 2024)))
    (library-link-pick-tests--draft 'romacs-markdown-mode)
    (let ((minibuffer-setup-hook (cons #'library-link-search-tests--updates minibuffer-setup-hook)))
      (library-link-search-tests--insert "Filtration" "[Filtration](id:kidney)")
      (library-link-search-tests--insert "Filtration C-n C-n"
                                         (format "[Filtration](library:%s)" (library-ui-tests--id "demo:book")))
      (library-link-search-tests--insert "Filtratio C-n C-n TAB"
                                         (format "[Filtration](library:%s)" (library-ui-tests--id "demo:book"))))))

(ert-deftest library-link-search-each-key ()
  "Typing a prefix through a remembered label keeps every fresh result reachable."
  (library-link-pick-tests--catalog
    (library-ui-tests--add '(("demo:book" "Filtration" :type book :year 2024)))
    (pcase-dolist (pair '(("k" "Kidney") ("ks" "Kidney stones") ("l" "Library of Alexandria")))
      (with-temp-file (expand-file-name (concat (car pair) ".org") gnosis-nodes-dir)
        (insert ":PROPERTIES:\n:ID: " (car pair) "\n:END:\n#+title: " (cadr pair) "\n")))
    (gnosis-nodes-refresh)
    (library-link-pick-tests--draft 'romacs-markdown-mode)
    (let ((org-stored-links '(("https://example.org/k" "kidney"))))
      (library-link-pick-tests--prompt
       (lambda (reader)
         (let ((fresh (make-romacs-link-read--reader :base (romacs-link-read--base reader)
                                                     :types (romacs-link-read--types reader)
                                                     :directory default-directory)))
           (dolist (title '("Kidney" "Kidney stones" "kidney" "Library" "Library of Alexandria"
                            "Note" "File" "Filtration diagrams" "Filtration atlas" "Filtration"))
             (delete-minibuffer-contents)
             (romacs-complete--update)
             (dolist (char (string-to-list title))
               (insert char)
               (romacs-complete--update)
               (let* ((input (string-trim (minibuffer-contents-no-properties)))
                      (page (romacs-link-read--start fresh input nil))
                      (rows (romacs-link-page-rows page))
                      (actual (append romacs-complete--candidates nil))
                      (names (mapcar #'car rows)))
                 (when (member input names) (should (equal (romacs-complete--candidate) input)))
                 (should (member (car actual) names))
                 (dolist (row rows)
                   (unless (functionp (nth 3 row))
                     (should (equal (nth 3 row) (nth 3 (assoc (car row) (romacs-link-read--rows reader)))))))
                 ;; The panel gathers the selected group around its first row.
                 (should (equal actual
                                (car (romacs-complete--group-by
                                      (lambda (name _) (cadr (assoc name rows)))
                                      (cons (car actual) (remove (car actual) names))))))))))))
      (should (equal (buffer-string) "[Filtration](id:kidney)")))))

(ert-deftest library-link-search-visible-site ()
  "A hidden path must not put a stored link ahead of a visible title."
  (library-link-pick-tests--catalog
    (with-temp-file (expand-file-name "renal.org" gnosis-nodes-dir)
      (insert ":PROPERTIES:\n:ID: renal\n:END:\n#+title: Renal failure\n"))
    (gnosis-nodes-refresh)
    (library-link-pick-tests--draft 'romacs-markdown-mode)
    (let ((org-stored-links '(("https://physiology.example/renal" "Filtration in the nephron")))
          (org-link-keep-stored-after-insertion t)
          (minibuffer-setup-hook (cons #'library-link-search-tests--updates minibuffer-setup-hook)))
      (library-link-search-tests--insert "renal" "[Renal failure](id:renal)")
      (dolist (keys '("physiology" "example/renal C-n"))
        (library-link-search-tests--insert keys "[Filtration in the nephron](https://physiology.example/renal)")))))

(ert-deftest library-link-search-heading ()
  "Completing a heading or entering either title must not create another file."
  (library-link-pick-tests--catalog
    (with-temp-file (expand-file-name "lecture.org" gnosis-nodes-dir)
      (insert ":PROPERTIES:\n:ID: course\n:END:\n#+title: Lecture 12\n\n"
              "* The capillaries\n:PROPERTIES:\n:ID: caps\n:END:\n"))
    (gnosis-nodes-refresh)
    (library-link-pick-tests--draft 'romacs-markdown-mode)
    (dolist (keys '("capillaries TAB" "Lecture SPC 12 SPC › SPC The SPC capillaries"
                    "Lecture SPC 12:The SPC capillaries"))
      (library-link-search-tests--insert keys "[Lecture 12 › The capillaries](id:caps)"))
    (let ((reader (make-romacs-link-read--reader :directory default-directory)))
      (unwind-protect
          (dolist (title '("Lecture 12:The capillaries" "Lecture 12 › The capillaries"))
            (should (equal (romacs-link-read--matches reader title) '("Lecture 12 › The capillaries"))))
        (romacs-link-read--cancel reader)))
    (should (= (length (directory-files gnosis-nodes-dir nil "org$")) 2))))

(ert-deftest library-link-search-colon ()
  "Colon and dash are title text even when the words look like fields."
  (library-link-pick-tests--catalog
    (library-ui-tests--add '(("demo:acls" "ACLS:Handbook") ("demo:core" "Nephrology: Core - Curriculum")
                             ("demo:memoir" "In: a memoir") ("demo:year" "Anatomy: -2024")
                             ("demo:other" "Anatomy: A Guide")))
    (library-link-pick-tests--draft 'romacs-markdown-mode)
    (pcase-dolist (`(,keys ,title ,path)
                   '(("ACLS:Handbook" "ACLS:Handbook" "demo:acls")
                     ("ACLS TAB" "ACLS:Handbook" "demo:acls")
                     ("Nephrology: SPC Core SPC - SPC Curriculum" "Nephrology: Core - Curriculum" "demo:core")
                     ("nephrology TAB" "Nephrology: Core - Curriculum" "demo:core")
                     ("memoir TAB" "In: a memoir" "demo:memoir")
                     ("Anatomy: SPC -2024" "Anatomy: -2024" "demo:year")))
      (library-link-search-tests--insert keys (format "[%s](library:%s)" title (library-ui-tests--id path))))
    (let ((reader (make-romacs-link-read--reader :directory default-directory)))
      (should-not (romacs-link-read--matches reader "\u0301")))))

(ert-deftest library-link-search-stored ()
  "The literal-link disambiguator must stay out of an untitled address."
  (library-link-pick-tests--catalog
    (library-link-pick-tests--draft 'romacs-markdown-mode)
    (let ((org-stored-links '(("https://x.org/a" nil))))
      (execute-kbd-macro (kbd "C-c C-l x.org TAB RET RET"))
      (should (equal "<https://x.org/a>" (buffer-string))))))

(ert-deftest library-link-search-every-stored ()
  "A matching stored link must not vanish because others match before it."
  (library-link-pick-tests--catalog
    (library-link-pick-tests--draft 'romacs-markdown-mode)
    (let ((org-stored-links '(("https://a.test" "Seminar notes") ("https://b.test" "Sequences")
                              ("https://c.test" "Worked examples") ("https://d.test" "Exercises"))))
      (library-link-search-tests--insert "s C-n C-n C-n" "[Exercises](https://d.test)"))))

(ert-deftest library-link-search-padded-prefix ()
  "A prefix with outer spaces opens the same picker as a bare prefix."
  (library-link-pick-tests--catalog
    (library-link-pick-tests--draft 'romacs-markdown-mode)
    (library-link-search-tests--insert "SPC library: SPC RET"
                                       (format "[Filtration atlas](library:%s)" (library-ui-tests--id "demo:renal")))))

(ert-deftest library-link-search-ranking ()
  "A title or word prefix discovered after the first page must beat an infix."
  (library-link-pick-tests--catalog
    (pcase-dolist (`(,id ,title) '(("a" "Adrenal cortex") ("b" "Adrenal crisis") ("c" "Adrenal medulla")
                                  ("d" "Acute renal disease") ("e" "Renal failure")
                                  ("f" "foo!important") ("g" "See !important")))
      (with-temp-file (expand-file-name (concat id ".org") gnosis-nodes-dir)
        (insert ":PROPERTIES:\n:ID: " id "\n:END:\n#+title: " title "\n")))
    (with-temp-file (expand-file-name "lecture.org" gnosis-nodes-dir)
      (insert ":PROPERTIES:\n:ID: h\n:END:\n#+title: Lecture 12\n"
              "* Renal clearance\n:PROPERTIES:\n:ID: h1\n:END:\n"))
    (gnosis-nodes-refresh)
    (library-link-pick-tests--draft 'romacs-markdown-mode)
    (library-link-search-tests--insert "renal SPC c" "[Lecture 12 › Renal clearance](id:h1)")
    (library-link-search-tests--insert "renal" "[Renal failure](id:e)")
    (library-link-search-tests--insert "renal C-n" "[Acute renal disease](id:d)")
    (library-link-search-tests--insert "!important" "[See !important](id:g)")))

(ert-deftest library-link-search-encrypted ()
  "Linking an encrypted note must not decrypt it or need its passphrase."
  (library-link-pick-tests--catalog
    (let ((note (expand-file-name "kidney.org" gnosis-nodes-dir)))
      (delete-file note)
      (let ((file-name-handler-alist nil))
        (with-temp-file (concat note ".gpg") (insert "ciphertext")))
      (gnosis-update 'nodes '(= file "kidney.org.gpg") '(= id "kidney")))
    (library-link-pick-tests--draft 'romacs-markdown-mode)
    (library-link-search-tests--insert "filtration" "[Filtration](id:kidney)")))

(ert-deftest library-link-search-incomplete ()
  "RET after a Library failure must never create a note behind the user's back."
  (library-link-pick-tests--catalog
    (library-link-pick-tests--draft 'romacs-markdown-mode)
    (let ((romacs-link-types (copy-tree romacs-link-types)))
      (setf (plist-get (cdr (assoc "library" romacs-link-types)) :find)
            (lambda (&rest _) (error "Database locked")))
      (condition-case nil (execute-kbd-macro (kbd "C-c C-l zebra RET C-g")) ((user-error quit) nil))
      (should (= (length (directory-files gnosis-nodes-dir nil "org$")) 1))
      (should (equal (buffer-string) "")))))

(ert-deftest library-link-search-nested ()
  "An inner prompt can quit or fail without consuming the outer search."
  (library-link-pick-tests--catalog
    (library-link-pick-tests--draft 'romacs-markdown-mode)
    (library-ui-tests--add '(("demo:anatomy" "Anatomy")))
    (let ((library--stretch 1) (library--few 0) (enable-recursive-minibuffers t))
      (dolist (end '(quit error))
        (library-link-pick-tests--prompt
         (lambda (reader)
           (insert "fil")
           (romacs-complete--update)
           (let* ((outer (current-buffer)) (first (romacs-link-read--page reader))
                  (minibuffer-setup-hook
                   (list (lambda ()
                           (insert "fil")
                           (timer-event-handler (romacs-link-read--timer reader))
                           (should-not (romacs-link-read--timer reader))
                           (signal end '("Inner prompt"))))))
             (condition-case err (read-string "Nested: ")
               ((quit error) (should (eq (car err) end))))
             (should (eq outer (current-buffer)))
             (should (eq first (romacs-link-read--page reader)))
             (should (timerp (romacs-link-read--timer reader)))
             (timer-event-handler (romacs-link-read--timer reader))
             (should (assoc "Filtration atlas" (romacs-link-read--rows reader))))))))))

(ert-deftest library-link-search-unseen ()
  "Input wins a race with the next stretch.  Only painted rows can be taken."
  (library-link-pick-tests--catalog
    (library-ui-tests--add '(("demo:anatomy" "Anatomy")))
    (library-link-pick-tests--draft 'romacs-markdown-mode)
    (let ((library--stretch 1) (library--few 0) (romacs-complete-mode t))
      (library-link-pick-tests--prompt
       (lambda (reader)
         (romacs-complete--setup)
         (insert "fil")
         (romacs-complete--exhibit)
         (romacs-complete-next)
         (should (equal "Filtration diagrams" (romacs-complete--candidate)))
         ;; SMELL(test-stub): Inject a key between the query and publication.
         (cl-letf (((symbol-function 'input-pending-p) (lambda () t)))
           (romacs-link-read--resume reader (current-buffer)))
         (should-not (assoc "Filtration atlas" (romacs-link-read--rows reader)))
         ;; SMELL(test-stub): Delay display until after C-n and RET.
         (cl-letf (((symbol-function 'romacs-complete--exhibit) #'ignore))
           (while (romacs-link-read--next reader)
             (timer-event-handler (romacs-link-read--timer reader)))
           (let ((this-command 'romacs-complete-next)) (romacs-complete--prepare))
           (romacs-complete-next)
           (should (equal "Filtration atlas" (romacs-complete--candidate)))
           (should-not (romacs-link-read--next reader))
           (should (romacs-link-read--validate reader "fil"))
           (should-error (romacs-complete-exit) :type 'user-error))
         (should (equal "fil" (minibuffer-contents-no-properties)))
         (romacs-complete--exhibit)))
      (should (string-search "](library:" (buffer-string))))))

(ert-deftest library-link-search-warm ()
  "The first tick cannot also start the session store and the Library."
  (library-link-pick-tests--catalog
    (library-link-pick-tests--draft 'romacs-markdown-mode)
    (library-link-pick-tests--prompt
     (lambda (reader)
       (romacs-complete--update)
       (timer-event-handler (romacs-link-read--timer reader))
       (should (gethash 'nodes (romacs-link-read--cache reader)))
       (should-not (gethash 'sessions (romacs-link-read--cache reader)))
       (timer-event-handler (romacs-link-read--timer reader))
       (should (gethash 'sessions (romacs-link-read--cache reader)))
       (insert "fil")
       (romacs-complete--update)
       (should (timerp (romacs-link-read--timer reader)))))))

(provide 'library-link-search-tests)
;;; library-link-search-tests.el ends here
