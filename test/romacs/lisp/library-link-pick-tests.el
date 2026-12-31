;;; library-link-pick-tests.el --- Insert citations by hand  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Exercise the shared link reader from the modes that insert links.

;;; Code:

(require 'ert-x)
(require 'gnosis)
(require 'gnosis-nodes)
(require 'romacs-link-read)
(require 'library-ui-tests)
(require 'romacs-agent-test-state)
(require 'romacs-agent-test-stored)
(require 'romacs-agent)
(require 'romacs-agent-log)
(require 'romacs-agent-composer)
(require 'romacs-markdown-mode)

(defun library-link-pick-tests--visit (record)
  "Show the page of the synthetic book in bookmark RECORD."
  (set-buffer (get-buffer-create " *Picked book*"))
  (insert (format "Page %d" (bookmark-prop-get record 'page))))

;; Defect: a queued RET accepts the old first row, or exits on an empty
;; result, when no idle turn ran between typing and accepting.
(ert-deftest library-link-pick-before-idle ()
  (library-ui-tests--with '(("demo:old" "Alpha" :type book :opened 200.0))
    (library--write-entry
     (library-scan-entry '("demo:new" "Βίος" :type book
                           :place ((handler . library-link-pick-tests--visit) (page . 17)))
                         '("Shelf")))
    (switch-to-buffer (generate-new-buffer " *Note*"))
    (org-mode)
    (let ((minibuffer-setup-hook (cdr minibuffer-setup-hook)) (id (library-ui-tests--id "demo:new")))
      (execute-kbd-macro (kbd "C-c C-l library: RET absent RET C-a C-k βίος RET"))
      (should (equal (buffer-string) (format "[[library:%s][Βίος]]" id)))
      (should (= (point) (point-max)))
      (should (caar (library--select "SELECT digest FROM items WHERE id = ?" id)))
      (goto-char 4)
      (org-open-at-point)
      (should (equal (with-current-buffer " *Picked book*" (buffer-string)) "Page 17")))))

;; Defect: region text or the selected page is lost when the command
;; returns from a second prompt, or plain RET also pins the saved page.
(ert-deftest library-link-pick-where-left ()
  (library-ui-tests--with '(("demo:one" "Atlas" :type book :place ((page . 9)))
                            ("demo:two" "Index" :type book))
    (let ((id (library-ui-tests--id "demo:one")))
      (switch-to-buffer (generate-new-buffer " *Note*"))
      (org-mode)
      (insert "Read the maps")
      (set-mark 6)
      (activate-mark)
      (execute-kbd-macro (kbd "C-c C-l Library RET <down> C-p M-RET"))
      (should (equal (buffer-string) (format "Read [[library:%s::page=9][the maps]]" id)))
      (goto-char 9)
      (execute-kbd-macro (kbd "C-c C-l RET C-e ! RET"))
      (should (equal (buffer-string) (format "Read [[library:%s::page=9][the maps!]]" id))))))

(defun library-link-pick-tests--draft (mode)
  "Start a Markdown draft or a composer for harness MODE."
  (switch-to-buffer (generate-new-buffer " *Draft*"))
  (if (eq mode 'romacs-markdown-mode) (romacs-markdown-mode)
    (romacs-agent-log-mode)
    (setq romacs-agent-log--session (romacs-agent--make :id (symbol-name mode) :harness mode
                                                       :provider (symbol-name mode) :state 'idle :caught-up t)
          romacs-agent-log--end (point-min-marker) romacs-agent-log--input (point-min-marker))
    (switch-to-buffer (romacs-agent-composer-buffer (current-buffer)))))

;; Defect: the chat map inherits inspection from the transcript, or a
;; Markdown target goes through Org escaping instead of the shared formatter.
(ert-deftest library-link-pick-markdown-and-chat ()
  (library-ui-tests--with '(("demo:one" "Atlas" :type book) ("demo:two" "Map ] key" :type book
                            :place ((handler . library-link-pick-tests--visit) (page . 5))))
    (let ((id (library-ui-tests--id "demo:two")))
      (dolist (mode '(romacs-markdown-mode codex claude agy))
        (library-link-pick-tests--draft mode)
        (execute-kbd-macro (kbd "C-c C-l Library RET C-n RET"))
        (should (equal (buffer-string) (format "[Map \\] key](library:%s)" id)))
        (should (equal (nth 3 (romacs-markdown-link-at 2)) (concat "library:" id)))
        (goto-char 2)
        (romacs-markdown-follow-link)
        (should (equal (with-current-buffer " *Picked book*" (buffer-string)) "Page 5"))
        (kill-buffer " *Picked book*")))))

;; Defect: reusing the Library overwrites its search, selection or scroll
;; on quit.  The saved desktop recipe must still describe the user's view.
(ert-deftest library-link-pick-quit ()
  (library-ui-tests--with (library-ui-tests--books 70)
    (library-ui-tests--keys "/ book RET" "n n n n n n")
    (let* ((screen (current-buffer)) (window (selected-window))
           (saved (funcall desktop-save-buffer nil)) (at (point))
           (note (split-window-right)) (kill-ring '("keep")))
      (set-window-start window (line-beginning-position -2))
      (select-window note)
      (switch-to-buffer (generate-new-buffer " *Note*"))
      (org-mode)
      (insert "Some text")
      (let ((start (window-start window)))
        (dolist (keys '("C-c C-l C-g" "C-c C-l Library RET 005 C-g"))
          (library-ui-tests--keys keys)
          (should (eq (selected-window) note))
          (should (equal (buffer-string) "Some text"))
          (should (equal kill-ring '("keep")))
          (should (eq (window-buffer window) screen))
          (should (= at (window-point window)))
          (should (= start (window-start window)))
          (with-current-buffer screen (should (equal saved (funcall desktop-save-buffer nil)))))))))

;; Defect: a stored title hides the Library picker or loses its actual
;; target, and accepting arbitrary input substitutes an unrelated candidate.
(ert-deftest library-link-pick-stored-and-literal ()
  (library-ui-tests--with nil
    (switch-to-buffer (generate-new-buffer " *Note*"))
    (org-mode)
    (let ((org-stored-links '(("https://example.org" "Library")))
          (org-link-keep-stored-after-insertion nil))
      (execute-kbd-macro (kbd "C-c C-l RET"))
      (should (equal (buffer-string) "[[https://example.org][Library]]"))
      (should-not org-stored-links)
      (insert " ")
      (let ((kill-ring '("https://example.org/p?q=1")))
        (execute-kbd-macro (kbd "C-c C-l C-y RET RET")))
      (should (string-suffix-p "[[https://example.org/p?q=1]]" (buffer-string))))))

;; Defect: a package's completion opens another window, leaving the
;; insertion in that buffer.  Also check local abbrevs and prefix reversal.
(ert-deftest library-link-pick-external ()
  (library-ui-tests--with nil
    (switch-to-buffer (generate-new-buffer " *Note*"))
    (org-mode)
    (let* ((origin (current-buffer))
           (org-link-abbrev-alist-local '(("docs" . "https://example.org/%s")))
           (org-link-parameters
            (cons (list "sample" :complete
                        (lambda () (switch-to-buffer (generate-new-buffer " *Choice*")) "sample:x"))
                  org-link-parameters))
           (org-stored-links '(("https://example.org" "Example")))
           (org-link-keep-stored-after-insertion t))
      (execute-kbd-macro (kbd "C-u C-u C-u C-c C-l RET"))
      (should-not org-stored-links)
      (insert " ")
      (execute-kbd-macro (kbd "C-c C-l docs: RET index RET manual RET"))
      (insert " ")
      (execute-kbd-macro (kbd "C-c C-l Sample RET test RET"))
      (should (eq origin (current-buffer)))
      (should (equal (buffer-string) "[[https://example.org][Example]] [[docs:index][manual]] [[sample:x][test]]")))))

;; A stored title spelling a protocol must not start a second reader.
(ert-deftest library-link-pick-protocol-title ()
  (library-ui-tests--with nil
    (switch-to-buffer (generate-new-buffer " *Letter*"))
    (local-set-key [f6] #'org-insert-link-global)
    (let ((org-stored-links '(("https://example.org" "file"))))
      (execute-kbd-macro (kbd "<f6> RET"))
      (should (equal (buffer-string) "[[https://example.org][file]]")))
    (insert " ")
    (org-mode)
    (execute-kbd-macro (kbd "C-u C-c C-l atlas.pdf RET map RET"))
    (should (string-suffix-p "[[file:atlas.pdf][map]]" (buffer-string)))))

;; A paste can be a fuzzy match for a *different* link's title.
(ert-deftest library-link-pick-paste-over-match ()
  (library-ui-tests--with nil
    (switch-to-buffer (generate-new-buffer " *Note*"))
    (org-mode)
    (let ((org-stored-links '(("https://wrong.test" "Guide https://a.test extra")))
          (kill-ring '("https://a.test"))
          (completion-styles '(flex)))
      (minibuffer-with-setup-hook
          (lambda ()
            (use-local-map (make-composed-keymap (define-keymap "RET" #'romacs-complete-exit)
                                                 (current-local-map)))
            (add-hook 'pre-command-hook #'romacs-complete--prepare nil t))
        (execute-kbd-macro (kbd "C-c C-l C-y RET map RET")))
      (should (equal (buffer-string) "[[https://a.test][map]]"))
      (insert " ")
      (execute-kbd-macro (kbd "C-c C-l https://wrong.test RET C-a C-k guide RET"))
      (should (string-suffix-p "[[https://wrong.test][guide]]" (buffer-string))))))

;; A click on the field starts a nested read, or release chooses row one.
(ert-deftest library-link-pick-click ()
  (library-ui-tests--with (library-ui-tests--books 2)
    (switch-to-buffer (generate-new-buffer " *Note*"))
    (org-mode)
    (let ((unread-command-events nil)
          (minibuffer-setup-hook
           (cons (lambda ()
                   (when (eq minibuffer-completion-table #'library-ui-search--table)
                     (with-selected-window (minibuffer-selected-window)
                       (dolist (at (list (save-excursion (goto-char (point-min)) (search-forward "Book 002"))
                                         (point-min)))
                         (let ((pos (list (selected-window) at '(90 . 20) 0 nil at '(9 . 1))))
                           (dolist (key '(mouse-1 down-mouse-1))
                             (put key 'event-kind 'mouse-click)
                             (push (list key pos) unread-command-events)))))))
                 minibuffer-setup-hook)))
      (execute-kbd-macro (kbd "C-c C-l Library RET")))
    (should (equal (buffer-string) (format "[[library:%s][Book 002]]" (library-ui-tests--id "demo:book-002"))))))

;; A sparse hit beyond the first stretch is reported as an empty result.
(ert-deftest library-link-pick-still-looking ()
  (library-ui-tests--with (library-ui-tests--books 60)
    (switch-to-buffer (generate-new-buffer " *Note*"))
    (org-mode)
    (let ((library--few 0) (library--stretch 3) (library--budget 0)
          (minibuffer-setup-hook (cdr minibuffer-setup-hook)))
      (ert-with-message-capture answer
        (library-ui-tests--keys "C-c C-l Library RET 055 RET C-g")
        (should (string-match-p "Still searching" answer)))
      (should (equal (buffer-string) "")))))

;; TAB on the first word must not steal RET on a later one.
(ert-deftest library-link-pick-leave-word ()
  (library-ui-tests--with '(("demo:one" "The Atlas" :type book))
    (switch-to-buffer (generate-new-buffer " *Note*"))
    (org-mode)
    (library-ui-tests--keys "C-c C-l Library RET t TAB h e SPC t RET")
    (should (equal (buffer-string) (format "[[library:%s][The Atlas]]" (library-ui-tests--id "demo:one"))))))

;; The initial rows must be in opening order.  Searching only those rows
;; would hide Atlas, and clearing the search must restore the latest book.
(ert-deftest library-link-pick-recent ()
  (library-ui-tests--with '(("demo:atlas" "Atlas" :type book)
                            ("demo:maps" "Maps" :type book :opened 100.0)
                            ("demo:voyages" "Voyages" :type book :opened 200.0 :place ((page . 12))))
    (switch-to-buffer (generate-new-buffer " *Note*"))
    (org-mode)
    (execute-kbd-macro (kbd "C-c C-l Library RET C-n C-n RET"))
    (insert " ")
    (execute-kbd-macro (kbd "C-c C-l Library RET atlas RET"))
    (insert " ")
    (execute-kbd-macro (kbd "C-c C-l Library RET atlas C-a C-k M-RET"))
    (should (equal (buffer-string)
                   (format "[[library:%s][Maps]] [[library:%s][Atlas]] [[library:%s::page=12][Voyages]]"
                           (library-ui-tests--id "demo:maps") (library-ui-tests--id "demo:atlas")
                           (library-ui-tests--id "demo:voyages"))))))

(ert-deftest library-link-pick-whole-rows ()
  (require 'library-ui-pick)
  ;; One pixel less loses a row.  The top reservation minus its excess
  ;; must still match the field, including after a change of text scale.
  (should (equal (library-ui-pick--layout 419 89 33) '(10 3 10)))
  (should (equal (library-ui-pick--layout 418 89 33) '(9 3 10)))
  (should (equal (library-ui-pick--layout 397 106 40) '(7 3 14)))
  (should (equal (library-ui-pick--layout 119 89 33) '(1 3 10))))

;; Typed-ahead RET must accept a row even with completion display off.
(ert-deftest library-link-pick-inline-tab ()
  (library-ui-tests--with '(("demo:book" "Archives" :type book)
                            ("demo:audio" "Voyage" :type audiobook))
    (switch-to-buffer (generate-new-buffer " *Note*"))
    (org-mode)
    (let ((minibuffer-setup-hook (cdr minibuffer-setup-hook)))
      (execute-kbd-macro (kbd "C-c C-l Library RET t TAB RET"))
      (insert " ")
      (execute-kbd-macro (kbd "C-c C-l Library RET t TAB a RET"))
      (should (equal (buffer-string)
                     (format "[[library:%s][Archives]] [[library:%s][Voyage]]"
                             (library-ui-tests--id "demo:book") (library-ui-tests--id "demo:audio")))))))

;; A package may already have registered its own ID completion at load time.
(ert-deftest library-link-pick-package-id ()
  (library-ui-tests--with nil
    (switch-to-buffer (generate-new-buffer " *Note*"))
    (org-mode)
    (let ((org-link-parameters (copy-tree org-link-parameters)))
      (org-link-set-parameters "id" :complete (lambda () "id:chosen"))
      (romacs-link--org)
      (execute-kbd-macro (kbd "C-c C-l Note RET reading RET"))
      (should (equal (buffer-string) "[[id:chosen][reading]]")))))

(ert-deftest library-link-pick-empty-completion ()
  (library-ui-tests--with nil
    (switch-to-buffer (generate-new-buffer " *Note*"))
    (org-mode)
    (let ((org-link-parameters (copy-tree org-link-parameters)))
      (dolist (answer '(nil ""))
        (org-link-set-parameters "id" :complete (lambda () answer))
        (let ((err (should-error (execute-kbd-macro (kbd "C-c C-l Note RET")) :type 'user-error)))
          (should (equal (error-message-string err) "No link selected")))
        (should (equal (buffer-string) ""))))))

;; A row can disappear between painting and acceptance.  Recover in this read.
(ert-deftest library-link-pick-deleted ()
  (library-ui-tests--with '(("demo:0" "Aardvark" :type book) ("demo:a" "Atlas" :type book)
                            ("demo:b" "Book" :type book))
    (switch-to-buffer (generate-new-buffer " *Note*"))
    (org-mode)
    (let ((minibuffer-setup-hook
           (cons (lambda ()
                   (when (eq minibuffer-completion-table #'library-ui-search--table)
                     (sqlite-execute (library--database) "DELETE FROM items WHERE path = 'demo:a'")))
                 minibuffer-setup-hook)))
      (ert-with-message-capture answer
        (execute-kbd-macro (kbd "C-c C-l Library RET C-n RET RET"))
        (should (string-match-p "Atlas.*no longer" answer)))
      (should (equal (buffer-string) (format "[[library:%s][Book]]" (library-ui-tests--id "demo:b")))))))

(defun library-link-pick-tests--complete ()
  "Use the graphical completion commands for the link prompt in batch."
  (when (equal (completion-metadata-get (completion-metadata "" minibuffer-completion-table nil)
                                        'category) 'romacs-link)
    (use-local-map (make-composed-keymap
                    (define-keymap "RET" #'romacs-complete-exit "C-n" #'romacs-complete-next
                                   "TAB" #'romacs-complete-insert)
                    (current-local-map)))
    (add-hook 'pre-command-hook #'romacs-complete--prepare nil t)))

(ert-deftest library-link-pick-org-image ()
  "An unwanted description turns an inline image into a text link."
  (library-ui-tests--with nil
    (switch-to-buffer (generate-new-buffer " *Note*"))
    (org-mode)
    (let ((default-directory (file-name-directory library-database))
          (org-stored-links nil))
      (write-region "" nil "img.png" nil 'silent)
      (dolist (keys '("C-c C-l file:img.png RET RET" "C-c C-l File RET img.png RET RET"))
        (execute-kbd-macro (kbd keys))
        (should (equal (buffer-string) "[[file:img.png]]"))
        (erase-buffer)))))

(ert-deftest library-link-pick-relative-path ()
  "A stored guide must not replace a path or a fragment matching its title."
  (library-ui-tests--with nil
    (library-link-pick-tests--draft 'romacs-markdown-mode)
    (let ((default-directory (file-name-directory library-database))
          (org-stored-links '(("https://wrong.test" "The guide docs/guide.md notes.org #intro *Start")))
          (minibuffer-setup-hook
           (cons #'library-link-pick-tests--complete minibuffer-setup-hook)))
      (write-region "* Heading" nil "notes.org" nil 'silent)
      (dolist (dest '("docs/guide.md" "notes.org" "#intro" "*Start"))
        (execute-kbd-macro (kbd (concat "C-c C-l " dest " RET "
                                        (unless (memq (aref dest 0) '(?# ?*)) "C-a C-k ") "label RET")))
        (should (equal (buffer-string) (format "[label](%s)" dest)))
        (erase-buffer))
      (execute-kbd-macro (kbd "C-c C-l The SPC gui RET"))
      (should (string-suffix-p "(https://wrong.test)" (buffer-string)))
      (erase-buffer)
      (org-mode)
      (push '("https://unrelated.test" "notes.org") org-stored-links)
      (execute-kbd-macro (kbd "C-c C-l notes.org RET RET"))
      (should (equal (buffer-string) "[[notes.org]]"))
      (erase-buffer)
      (execute-kbd-macro (kbd "C-c C-l notes.org C-n RET"))
      (should (equal (buffer-string) "[[https://unrelated.test][notes.org]]")))))

(ert-deftest library-link-pick-org-search ()
  "Following a stored link goes to the heading, including from the composer."
  (library-ui-tests--with nil
    (let* ((dir (file-name-directory library-database)) (file (expand-file-name "notes.org" dir)))
      (write-region "* First\n* Second\n:PROPERTIES:\n:CUSTOM_ID: here\n:END:\n" nil file nil 'silent)
      (dolist (mode '(romacs-markdown-mode codex))
        (library-link-pick-tests--draft mode)
        (let* ((default-directory dir)
               (path (if (eq mode 'codex) "notes.org::#here" "notes.org::*Second"))
               (org-stored-links (list (list (concat "file:" path) "Visit"))))
          (execute-kbd-macro (kbd "C-c C-l RET"))
          (should (equal (buffer-string) (format "[Visit](%s)" path)))
          (goto-char 2)
          (romacs-markdown-follow-link)
          (should (equal buffer-file-name file))
          (should (looking-at-p "[*] Second"))
          (kill-buffer (current-buffer)))))))

;; A local Org file name is already literal.  Decoding %20 would open another file.
(ert-deftest library-link-pick-local-file ()
  (library-ui-tests--with nil
    (let* ((name "Paper %20.txt") (dir (file-name-directory library-database))
           (file (expand-file-name name dir)))
      (write-region "example" nil file nil 'silent)
      (dolist (mode '(romacs-markdown-mode codex))
        (library-link-pick-tests--draft mode)
        (let* ((default-directory dir) (path (if (eq mode 'codex) file name))
               (org-stored-links (list (list (concat "file:" path) nil))))
          (execute-kbd-macro (kbd "C-c C-l RET C-e ! RET"))
          (should (equal (buffer-string) (format "[%s!](<%s>)" name path)))
          (goto-char 2)
          (romacs-markdown-follow-link)
          (should (equal buffer-file-name file))
          (kill-buffer (current-buffer)))))))

;; A colon in a title is searchable, a bare abbreviation wins over Shortdoc,
;; and a literal URL can still be used to find a stored row.
(ert-deftest library-link-pick-title-or-prefix ()
  (library-ui-tests--with '(("demo:a" "Atlas" :type book))
    (switch-to-buffer (generate-new-buffer " *Note*"))
    (org-mode)
    (let ((org-stored-links '(("https://a.test" "Rust: ownership") ("https://wrong" "WP:Emacs reference")))
          (org-link-keep-stored-after-insertion t)
          (org-link-abbrev-alist-local '(("doc" . "https://example.org/%s") ("WP" . "https://wiki.test/%s")))
          (completion-styles '(flex))
          (minibuffer-setup-hook
           (cons #'library-link-pick-tests--complete minibuffer-setup-hook)))
      (dolist (input '("Rust: SPC own" "https://a.t C-n" "a.test"))
        (execute-kbd-macro (kbd (concat "C-c C-l " input " RET")))
        (insert " "))
      (execute-kbd-macro (kbd "C-c C-l WP:Emacs RET wiki RET"))
      (insert " ")
      (execute-kbd-macro (kbd "C-c C-l doc: RET index RET manual RET"))
      (insert " ")
      (execute-kbd-macro (kbd "C-c C-l library: RET RET"))
      (should (equal (buffer-string)
                     (concat (apply #'concat (make-list 3 "[[https://a.test][Rust: ownership]] "))
                             "[[WP:Emacs][wiki]] [[doc:index][manual]] [[library:" (library-ui-tests--id "demo:a") "][Atlas]]")))
      (erase-buffer)
      (let ((default-directory (file-name-directory library-database))
            (org-stored-links '(("https://example.org" "Public library"))))
        (make-directory "lib")
        (execute-kbd-macro (kbd "C-c C-l lib RET"))
        (should (equal (buffer-string) "[[https://example.org][Public library]]"))))))

(defmacro library-link-pick-tests--catalog (&rest body)
  "Run BODY with a private vault, one chat and one cited book."
  (declare (indent 0) (debug t))
  `(library-ui-tests--with '(("demo:renal" "Filtration atlas" :type book
                             :place ((handler . library-link-pick-tests--visit) (page . 5))))
     (let* ((gnosis-dir (file-name-directory library-database))
            (gnosis-nodes-dir (expand-file-name "nodes/" gnosis-dir))
            (gnosis-db nil) (org-id-track-globally nil)
            (romacs-agent--sessions (make-hash-table :test #'equal))
            (org-stored-links nil)
            (minibuffer-setup-hook (cons #'library-link-pick-tests--complete minibuffer-setup-hook)))
       (unwind-protect
           (progn
             (gnosis--ensure-db)
             (make-directory gnosis-nodes-dir t)
             (with-temp-file (expand-file-name "kidney.org" gnosis-nodes-dir)
               (insert ":PROPERTIES:\n:ID: kidney\n:END:\n#+title: Filtration\n"))
             (gnosis-nodes-refresh)
             (puthash "renal" (romacs-agent--make :id "renal" :title "Filtration diagrams"
                                                 :harness 'codex :provider "codex" :state 'idle)
                      romacs-agent--sessions)
             (romacs-agent-index-compare t)
             ,@body)
         (when gnosis-db (gnosis-sqlite-close gnosis-db))))))

(ert-deftest library-link-pick-mixed ()
  "A short prefix must select a note before File, then a session and a kept book."
  (library-link-pick-tests--catalog
    (let ((book (library-ui-tests--id "demo:renal")))
      (dolist (mode '(org-mode romacs-markdown-mode codex))
        (if (eq mode 'org-mode) (progn (switch-to-buffer (generate-new-buffer " *Draft*")) (org-mode))
          (library-link-pick-tests--draft mode))
        (let ((origin (current-buffer)))
          (pcase-dolist (`(,keys ,link ,title)
                         `(("" "id:kidney" "Filtration") ("C-n" "agent:renal" "Filtration diagrams")
                           ("C-n C-n" ,(concat "library:" book) "Filtration atlas")))
            (execute-kbd-macro (kbd (concat "C-c C-l fil " keys " RET")))
            (should (equal (buffer-string) (if (eq mode 'org-mode) (format "[[%s][%s]]" link title)
                                             (format "[%s](%s)" title link))))
            (goto-char 3)
            (if (eq mode 'org-mode) (org-open-at-point) (romacs-markdown-follow-link))
            (pcase link
              ("id:kidney" (should (equal (file-name-nondirectory buffer-file-name) "kidney.org")))
              ("agent:renal" (should (equal (romacs-agent-id romacs-agent-log--session) "renal")))
              (_ (should (equal (with-current-buffer " *Picked book*" (buffer-string)) "Page 5"))
                 (kill-buffer " *Picked book*")))
            (switch-to-buffer origin)
            (erase-buffer)))))))

(ert-deftest library-link-pick-new-note ()
  "The only action in a composer creates on RET and cancels without a file."
  (library-link-pick-tests--catalog
    (library-link-pick-tests--draft 'codex)
    (let ((origin (current-buffer)) (kill-ring '("saved")))
      (execute-kbd-macro (kbd "C-c C-l glomerulus C-n C-g"))
      (execute-kbd-macro (kbd "C-c C-l glomerulus C-g"))
      (should (and (equal kill-ring '("saved")) (equal (buffer-string) "")
                   (eq origin (current-buffer)) (= 1 (length (directory-files gnosis-nodes-dir nil "org$")))))
      (execute-kbd-macro (kbd "C-c C-l glomerulus RET"))
      (should (eq origin (current-buffer)))
      (should (string-match "\\[glomerulus\\](id:\\([^)]+\\))" (buffer-string)))
      (should (equal "glomerulus" (gnosis-get 'title 'nodes `(= id ,(match-string 1 (buffer-string)))))))))

(ert-deftest library-link-pick-duplicates ()
  "Choosing the second identically titled book must retain its ID through TAB."
  (library-link-pick-tests--catalog
    (library-ui-tests--add '(("demo:one" "Filtration" :type book :year 2024)
                             ("demo:two" "Filtration" :type book :year 2024)))
    (library-link-pick-tests--draft 'romacs-markdown-mode)
    (execute-kbd-macro (kbd "C-c C-l fil C-n C-n C-n TAB RET"))
    (should (equal (buffer-string) (format "[Filtration](library:%s)" (library-ui-tests--id "demo:two"))))))

(ert-deftest library-link-pick-source-error ()
  "One broken source must not hide a matching note or change the search words."
  (library-link-pick-tests--catalog
    (let ((romacs-link-types (cons (list "bad" :group "Unavailable" :find (lambda (&rest _) (error "offline")))
                                   romacs-link-types)))
      (library-link-pick-tests--draft 'romacs-markdown-mode)
      (execute-kbd-macro (kbd "C-c C-l filtr RET"))
      (should (equal (buffer-string) "[Filtration](id:kidney)")))))

(ert-deftest library-link-pick-page ()
  "An empty stretch cannot offer creation early or let a stale page replace newer text."
  (library-link-pick-tests--catalog
    (library-ui-tests--add '(("demo:first" "Anatomy" :type book)))
    (let* ((library--stretch 1)
           (reader (make-romacs-link-read--reader :directory default-directory))
           (buffer (current-buffer)))
      (with-temp-buffer
        (insert "atlas")
        (should-not (romacs-link-read--matches reader "atlas"))
        (should-error (romacs-link-read--validate reader "atlas") :type 'user-error)
        (let ((old (romacs-link-read--next reader)))
          (should old)
          (romacs-link-read--cancel reader)
          (romacs-link-read--resume reader (current-buffer))
          (should (equal (caar (romacs-link-read--rows reader)) "Filtration atlas"))
          (romacs-link-read--matches reader "anatomy")
          (romacs-link-read--cancel reader)
          (should (equal (caar (romacs-link-read--rows reader)) "Anatomy"))))
      (should (eq buffer (current-buffer))))))

(ert-deftest library-link-pick-recheck ()
  "The title is current at RET, and a missing book leaves its prompt open."
  (library-link-pick-tests--catalog
    (library-link-pick-tests--draft 'romacs-markdown-mode)
    (let* (stayed (minibuffer-setup-hook
           (cons (lambda ()
                   (use-local-map
                    (make-composed-keymap
                     (define-keymap
                       "C-t" (lambda () (interactive)
                               (sqlite-execute (library--database) "UPDATE items SET title='Revised'"))
                       "C-d" (lambda ()
                               (interactive)
                               (sqlite-execute (library--database) "DELETE FROM items")
                               (should-error (romacs-complete-exit) :type 'user-error)
                               (setq stayed (minibuffer-contents-no-properties))))
                     (current-local-map))))
                 minibuffer-setup-hook)))
      (execute-kbd-macro (kbd "C-c C-l fil C-n C-n C-t RET"))
      (should (string-prefix-p "[Revised](library:" (buffer-string)))
      (erase-buffer)
      (execute-kbd-macro (kbd "C-c C-l fil C-n C-n C-d C-g"))
      (should (equal "fil" stayed))
      (should (equal "" (buffer-string))))))

(ert-deftest library-link-pick-greek ()
  "A reversed, unaccented query must retain the selected Greek note's ID."
  (library-link-pick-tests--catalog
    (dolist (name '("a" "b"))
      (with-temp-file (expand-file-name (concat name ".org") gnosis-nodes-dir)
        (insert ":PROPERTIES:\n:ID: " name "\n:END:\n#+title: Μνήμη και μάθηση\n")))
    (gnosis-nodes-refresh)
    (library-link-pick-tests--draft 'romacs-markdown-mode)
    (execute-kbd-macro (kbd "C-c C-l μαθηση SPC ΜΝΗΜΗ C-n RET"))
    (should (equal (buffer-string) "[Μνήμη και μάθηση](id:b)"))))

(ert-deftest library-link-pick-more ()
  "Both full pickers must start filtered, and cancellation must leave the origin alone."
  (library-link-pick-tests--catalog
    (library-ui-tests--add (library-ui-tests--books 4))
    (dotimes (n 4)
      (with-temp-file (expand-file-name (format "lecture%d.org" n) gnosis-nodes-dir)
        (insert (format ":PROPERTIES:\n:ID: n%d\n:END:\n#+title: Lecture %d\n" n n))))
    (gnosis-nodes-refresh)
    (library-link-pick-tests--draft 'romacs-markdown-mode)
    (let* ((origin (current-buffer)) (window (selected-window)) (kill-ring '("saved"))
           (seen nil)
           (minibuffer-setup-hook
            (cons (lambda ()
                    (add-hook 'pre-command-hook
                              (lambda () (when (eq last-command-event ?\C-g)
                                           (push (minibuffer-contents-no-properties) seen))) nil t))
                  minibuffer-setup-hook)))
      (dolist (words '("boo" "lec"))
        (execute-kbd-macro (kbd (concat "C-c C-l " words " C-n C-n C-n RET C-g")))
        (should (and (eq (selected-window) window) (eq (current-buffer) origin)
                     (equal (buffer-string) "") (equal kill-ring '("saved")))))
      (should (equal seen '("lec" "boo"))))))

(ert-deftest library-link-pick-unloaded ()
  "A directory-only match must not displace a recorded title, or open either chat."
  (romacs-agent-test-with-store
    (library-link-pick-tests--catalog
      (cl-loop for n from 1 to 23
               for id = (format "abcd1234-0000-0000-0000-%012d" n)
               do (romacs-agent-test-write-row
                   (romacs-agent--make :id id :title (if (= n 1) "Renal clearance" "Unrelated")
                                       :harness 'codex :cwd "/tmp/clearance" :state 'ended :last-time n)))
      (romacs-agent-index-compare t)
      (library-link-pick-tests--draft 'romacs-markdown-mode)
      (execute-kbd-macro (kbd "C-c C-l clearance RET"))
      (should (equal (buffer-string) "[Renal clearance](agent:abcd1234-0000-0000-0000-000000000001)"))
      (should (= (hash-table-count romacs-agent--sessions) 1)))))

(ert-deftest library-link-pick-author-title ()
  "An author's name sorts after longer titles but its exact book must win."
  (library-link-pick-tests--catalog
    (library-ui-tests--add '(("demo:one" "Atlas" :type book :author "Smith")
                             ("demo:a" "Atlas A") ("demo:b" "Atlas B")
                             ("demo:c" "Atlas C") ("demo:d" "Atlas D")))
    (library-link-pick-tests--draft 'romacs-markdown-mode)
    (execute-kbd-macro (kbd "C-c C-l atlas RET"))
    (should (equal (buffer-string) (format "[Atlas](library:%s)" (library-ui-tests--id "demo:one"))))))

(ert-deftest library-link-pick-first ()
  "A later source's accented exact title beats an earlier partial and never comes late."
  (library-link-pick-tests--catalog
    (library-ui-tests--add '(("demo:first" "Anatomy") ("demo:last" "Átlas")))
    (let ((org-stored-links '(("https://atlas.test" "Atlas of Anatomy")))
          (library--stretch 1))
      (library-link-pick-tests--draft 'romacs-markdown-mode)
      (execute-kbd-macro (kbd "C-c C-l atlas RET"))
      (should (equal (buffer-string) (format "[Átlas](library:%s)" (library-ui-tests--id "demo:last")))))))

(ert-deftest library-link-pick-typed-words ()
  "Punctuation must match the decoded title literally, with no trailing-space duplicate."
  (library-link-pick-tests--catalog
    (with-temp-file (expand-file-name "other.org" gnosis-nodes-dir)
      (insert ":PROPERTIES:\n:ID: other\n:END:\n#+title: !important ^rules \"hi\" | 'and PATH$\n"))
    (gnosis-nodes-refresh)
    (let ((reader (make-romacs-link-read--reader :directory default-directory)))
      (unwind-protect
          (progn
            (dolist (word '("!important" "^rules" "\"hi\"" "|" "'and" "PATH$" "\""))
              (romacs-link-read--matches reader word)
              (should (equal "id:other" (car-safe (nth 3 (car (romacs-link-read--rows reader)))))))
            (should (equal (romacs-link-read--matches reader "  filtration  ")
                           '("Filtration" "Filtration diagrams" "Filtration atlas"))))
        (romacs-link-read--cancel reader)))))

(ert-deftest library-link-pick-no-condition ()
  "A foreign field or incomplete query must never enumerate an unrelated Library."
  (library-link-pick-tests--catalog
    (dolist (word '("Lecture:Filtration" "-" "tag:nonexistent" "in:nowhere" "atlas tag:unknown" "\""))
      (should-not (plist-get (library-ui-pick-find-links word 3 nil) :rows)))))

(ert-deftest library-link-pick-pending-kind ()
  "A whole kind opens immediately even when the first Library stretch is empty."
  (library-link-pick-tests--catalog
    (library-ui-tests--add '(("demo:a" "Anatomy")))
    (let ((library--stretch 1)
          (org-stored-links '(("https://lib.test" "Library of Alexandria"))))
      (library-link-pick-tests--draft 'romacs-markdown-mode)
      (dolist (keys '("library" "Library:"))
        (execute-kbd-macro (kbd (concat "C-c C-l " keys " RET C-g")))
        (should (equal (buffer-string) ""))))))

(ert-deftest library-link-pick-interrupted ()
  "Interruption must leave all previously painted labels resolvable."
  (library-link-pick-tests--catalog
    (let ((reader (make-romacs-link-read--reader :directory default-directory)))
      (unwind-protect
          (let* ((labels (romacs-link-read--matches reader "fil"))
                 (romacs-link-types '(("wait" :find (lambda (&rest _) (throw 'incoming t))))))
            (should (catch 'incoming (romacs-link-read--matches reader "new") nil))
            (should (equal labels (mapcar #'car (romacs-link-read--rows reader)))))
        (romacs-link-read--cancel reader)))))

(ert-deftest library-link-pick-late-append ()
  "A late reordered page cannot replace a painted row or repeat its target."
  (let* ((resume (lambda () '(:rows (("s:1" "Big Atlas" nil scratch) ("s:2" "Atlas" nil scratch)))))
         (romacs-link-types `(("s" :group "Sessions" :limit 2
                               :find ,(lambda (&rest _) (list :rows '(("s:1" "Big Atlas" nil scratch)) :next resume)))))
         (reader (make-romacs-link-read--reader :directory default-directory)))
    (romacs-link-read--matches reader "atlas")
    (romacs-link-read--cancel reader)
    (with-temp-buffer (insert "atlas") (romacs-link-read--resume reader (current-buffer)))
    (should (equal '("s:1" "s:2") (mapcar (lambda (r) (car (nth 3 r))) (romacs-link-read--rows reader))))))

(ert-deftest library-link-pick-without-panel ()
  "A late page on a plain completing-read must work without the panel installed."
  (library-link-pick-tests--catalog
    (library-ui-tests--add '(("demo:first" "Anatomy")))
    (let ((library--stretch 1) (reader (make-romacs-link-read--reader :directory default-directory)))
      (with-temp-buffer
        (insert "atlas")
        (romacs-link-read--matches reader "atlas")
        (romacs-link-read--cancel reader)
        (cl-letf (((symbol-function 'romacs-complete-refresh) nil))
          (romacs-link-read--resume reader (current-buffer)))
        (should (equal "Filtration atlas" (caar (romacs-link-read--rows reader))))))))

(defun library-link-pick-tests--prompt (setup)
  "Run SETUP on the active reader before the first command in the prompt."
  (let* ((table (symbol-function 'romacs-link-read--table)) reader
         (minibuffer-setup-hook (list (lambda ()
                                       (library-link-pick-tests--complete)
                                       (funcall setup reader)))))
    ;; SMELL(test-stub): Observe the real reader to dispatch its timer alone, without sleeping or running unrelated timers.
    (cl-letf (((symbol-function 'romacs-link-read--table)
               (lambda (state) (setq reader state) (funcall table state))))
      (execute-kbd-macro (kbd "C-c C-l RET")))
    (should-not (romacs-link-read--timer reader))))

(ert-deftest library-link-pick-refresh ()
  "Dispatch registered timers inside the real prompt without typing another key."
  (library-link-pick-tests--catalog
    (library-link-pick-tests--draft 'romacs-markdown-mode)
    (library-ui-tests--add '(("demo:first" "Anatomy")))
    (let ((romacs-complete-mode t) (library--stretch 1) (library--few 0))
      (library-link-pick-tests--prompt
       (lambda (reader)
         (romacs-complete--setup)
         (romacs-complete--update)
         (timer-event-handler (romacs-link-read--timer reader))
         (should (gethash 'nodes (romacs-link-read--cache reader)))
         (insert "fil")
         (romacs-complete--update)
         (romacs-complete-next)
         (should (equal (romacs-complete--candidate) "Filtration diagrams"))
         (should-not (member "Filtration atlas" (append romacs-complete--candidates nil)))
         (timer-event-handler (romacs-link-read--timer reader))
         (should (member "Filtration atlas" (append romacs-complete--candidates nil)))
         (should (equal (romacs-complete--candidate) "Filtration diagrams"))))
      (should (equal (buffer-string) "[Filtration diagrams](agent:renal)")))))

(ert-deftest library-link-pick-timer-cleanup ()
  "Neither cancellation nor an error or RET can leave a scheduled search."
  (library-link-pick-tests--catalog
    (library-link-pick-tests--draft 'romacs-markdown-mode)
    (library-ui-tests--add '(("demo:first" "Anatomy")))
    (dolist (end '(quit error accept))
      (let ((library--stretch 1) pending)
        (condition-case err
            (library-link-pick-tests--prompt
             (lambda (reader)
               (insert "fil")
               (romacs-complete--update)
               (setq pending (romacs-link-read--timer reader))
               (pcase end
                 ('quit (signal 'quit nil))
                 ('error (error "Reader aborted")))))
          ((quit error) (should (eq (car err) end))))
        (should (timerp pending))
        (should-not (or (memq pending timer-list) (memq pending timer-idle-list)))))))

(ert-deftest library-link-pick-retry ()
  "A busy database must not blacklist a perfectly valid book."
  (library-link-pick-tests--catalog
    (let ((reader (make-romacs-link-read--reader :directory default-directory)))
      (with-temp-buffer
        (insert "atlas")
        (romacs-link-read--matches reader "atlas")
        (romacs-link-read--cancel reader)
        (cl-letf (((symbol-function 'library-item) (lambda (&rest _) (error "Database busy"))))
          (let ((err (should-error (romacs-link-read--validate reader "Filtration atlas") :type 'user-error)))
            (should (string-search "Database busy" (error-message-string err)))))
        (should (romacs-link-read--validate reader "Filtration atlas"))
        (should-not (gethash 'gone (romacs-link-read--cache reader))))
      (should (romacs-link-read--literal-p "kidney.org::Filtration" nil gnosis-nodes-dir)))))

(ert-deftest library-link-pick-wait ()
  "A slow index can finish after many polls.  RET cannot take an unseen row."
  (library-link-pick-tests--catalog
    (let ((reader (make-romacs-link-read--reader :directory default-directory))
          (romacs-complete-mode t))
      (with-temp-buffer
        (insert "diagrams")
        (cl-letf (((symbol-function 'romacs-agent-index-window) (lambda (&rest _) '(:stale t))))
          (should-not (romacs-link-read--matches reader "diagrams"))
          (romacs-link-read--cancel reader)
          (dotimes (_ 15) (romacs-link-read--resume reader (current-buffer)))
          (should (romacs-link-read--next reader)))
        (romacs-link-read--resume reader (current-buffer))
        (should (equal "Filtration diagrams" (caar (romacs-link-read--rows reader))))
        (should-error (romacs-link-read--validate reader "Filtration diagrams") :type 'user-error)))))

(ert-deftest library-link-pick-promoted-group ()
  "The panel must not move later books ahead of an already visible partial."
  (library-link-pick-tests--catalog
    (library-ui-tests--add '(("demo:one" "Atlas") ("demo:first" "Anatomy")))
    (let* ((library--stretch 1) (org-stored-links '(("https://atlas.test" "Atlas of Anatomy")))
           (reader (make-romacs-link-read--reader :base (romacs-link-read--static nil))))
      (with-temp-buffer
        (insert "atlas")
        (should (equal (car (romacs-link-read--matches reader "atlas")) "Atlas"))
        (romacs-link-read--cancel reader)
        (while (romacs-link-read--next reader) (romacs-link-read--resume reader (current-buffer)))
        (let ((rows (romacs-link-read--rows reader)))
          (should (equal (mapcar #'car rows) '("Atlas" "Atlas of Anatomy" "Filtration atlas")))
          (should-not (equal (cadar rows) (cadr (nth 2 rows)))))))))

(ert-deftest library-link-pick-absent-vault ()
  "A search with no Gnosis database cannot offer creation or create a collection."
  (library-ui-tests--with nil
    (let* ((gnosis-dir (file-name-directory library-database)) (gnosis-db nil)
           (db (expand-file-name "gnosis.db" gnosis-dir)))
      (should-not (gnosis-nodes-find-links "Missing" 3 (make-hash-table)))
      (should-not (file-exists-p db)))))

(provide 'library-link-pick-tests)
;;; library-link-pick-tests.el ends here
