;;; gnosis-test-library-ui.el --- Library and search view -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Free Software Foundation, Inc.

;;; Commentary:

;; The library view over a fake catalog, index and citations: every peer
;; function is let-bound per test, so the suite is the same whether the
;; real libraries load or, absent, stand-in features do.

;;; Code:

(require 'ert)
(require 'cl-lib)

(dolist (feature '(gnosis-library gnosis-library-index gnosis-library-cite))
  (unless (or (featurep feature) (locate-library (symbol-name feature)))
    (provide feature)))

(require 'gnosis-library-ui)
(require 'gnosis-dashboard)
(require 'gnosis-test-helpers)

(defvar hl-line-mode)
(defvar gnosis-test-library-ui--sources nil "The fake catalog.")
(defvar gnosis-test-library-ui--statuses nil "Alist of source ID to index status.")
(defvar gnosis-test-library-ui--hits nil "What the fake search finds.")
(defvar gnosis-test-library-ui--calls nil "Calls made to the fakes, latest first.")
(defvar gnosis-test-library-ui--dir nil "Where the fake documents are.")

(defun gnosis-test-library-ui--src (id title &rest props)
  "A source ID titled TITLE with PROPS, its document made on disk."
  (let ((file (expand-file-name (concat id ".pdf") gnosis-test-library-ui--dir)))
    (with-temp-file file (insert "%PDF"))
    (append (list :id id :title title :file file
                  :node-file (expand-file-name (concat id ".org") gnosis-test-library-ui--dir))
            props)))

(defun gnosis-test-library-ui--find (id)
  "The fake source ID."
  (seq-find (lambda (s) (equal (plist-get s :id) id)) gnosis-test-library-ui--sources))

(defun gnosis-test-library-ui--statuses-table (sources)
  "SOURCES' fake statuses as the batch API returns them."
  (push (list 'statuses (length sources)) gnosis-test-library-ui--calls)
  (let ((table (make-hash-table :test #'equal)))
    (dolist (s sources table)
      (puthash (plist-get s :id)
               (alist-get (plist-get s :id) gnosis-test-library-ui--statuses 'ready nil #'equal)
               table))))

(defun gnosis-test-library-ui--search (text &optional ids limit)
  "The fake search of TEXT in IDS, up to LIMIT."
  (push (list 'search text ids limit) gnosis-test-library-ui--calls)
  (seq-filter (lambda (hit) (or (null ids) (member (plist-get hit :id) ids)))
              gnosis-test-library-ui--hits))

(defun gnosis-test-library-ui--add (file &optional metadata)
  "Catalog FILE with METADATA in the fake."
  (push (list 'add file metadata) gnosis-test-library-ui--calls)
  (let ((source (append (list :id "new" :title "New Notes" :file file) metadata)))
    (push source gnosis-test-library-ui--sources)
    source))

(defun gnosis-test-library-ui--relocate (id file)
  "Point fake source ID at FILE."
  (push (list 'relocate id file) gnosis-test-library-ui--calls)
  (let ((source (gnosis-test-library-ui--find id)))
    (plist-put source :file file)
    (setf (alist-get id gnosis-test-library-ui--statuses nil t #'equal) nil)
    source))

(defmacro gnosis-test-library-ui--with (sources &rest body)
  "Run BODY in a shown library of SOURCES, forms made in a temp directory."
  (declare (indent 1))
  `(let* ((gnosis-test-library-ui--dir (make-temp-file "gnosis-library-ui" t))
          (gnosis-test-library-ui--statuses nil)
          (gnosis-test-library-ui--hits nil)
          (gnosis-test-library-ui--calls nil)
          (gnosis-test-library-ui--sources ,sources)
          (kill-ring nil))
     (unwind-protect
         (cl-letf (((symbol-function 'gnosis-library-sources)
                    (lambda () (copy-sequence gnosis-test-library-ui--sources)))
                   ((symbol-function 'gnosis-library-source) #'gnosis-test-library-ui--find)
                   ((symbol-function 'gnosis-library-index-statuses) #'gnosis-test-library-ui--statuses-table)
                   ((symbol-function 'gnosis-library-index-status)
                    (lambda (id)
                      (push (list 'status id) gnosis-test-library-ui--calls)
                      (alist-get id gnosis-test-library-ui--statuses 'ready nil #'equal)))
                   ((symbol-function 'gnosis-library-index-error) (lambda (_id) "No text layer"))
                   ((symbol-function 'gnosis-library-index)
                    (lambda (id)
                      (push (list 'index id) gnosis-test-library-ui--calls)
                      (setf (alist-get id gnosis-test-library-ui--statuses nil nil #'equal) 'pending)))
                   ((symbol-function 'gnosis-library-search) #'gnosis-test-library-ui--search)
                   ((symbol-function 'gnosis-library-open)
                    (lambda (id &optional page) (push (list 'open id page) gnosis-test-library-ui--calls)))
                   ((symbol-function 'gnosis-library-citation)
                    (lambda (id page) (format "[[gnosis-cite:%s::%s][cite]]" id page)))
                   ((symbol-function 'gnosis-library-backlinks)
                    (lambda (_id) (list :nodes '("n1" "n2") :themata nil)))
                   ((symbol-function 'gnosis-library-add) #'gnosis-test-library-ui--add)
                   ((symbol-function 'gnosis-library-relocate) #'gnosis-test-library-ui--relocate))
           (save-window-excursion
             (gnosis-library)
             (with-current-buffer gnosis-library-ui-buffer-name
               ,@body)))
       (when-let* ((buffer (get-buffer gnosis-library-ui-buffer-name))) (kill-buffer buffer))
       (delete-directory gnosis-test-library-ui--dir t))))

(defun gnosis-test-library-ui--books ()
  "Three sources over two courses."
  (list (gnosis-test-library-ui--src "a" "Anatomy" :author "Gray" :year 1858 :tags '("anatomy" "exam"))
        (gnosis-test-library-ui--src "p" "Physiology" :author "Guyton" :tags '("physiology"))
        (gnosis-test-library-ui--src "h" "Histology  \n " :edition "3rd" :tags '("anatomy"))))

(defun gnosis-test-library-ui--goto (id)
  "Point on the row ID, or fail."
  (should (romacs-list-goto id)))

(defun gnosis-test-library-ui--last (kind)
  "The latest call of KIND made to the fakes."
  (assq kind gnosis-test-library-ui--calls))

(defun gnosis-test-library-ui--key (command)
  "The key the library shows for COMMAND."
  (key-description (romacs-key-hint-key command)))

(defun gnosis-test-library-ui--column (text)
  "The display column TEXT starts at on its line."
  (goto-char (point-min))
  (search-forward text)
  (string-width (buffer-substring (line-beginning-position) (match-beginning 0))))

(defun gnosis-test-library-ui--remove (id)
  "Take source ID out of the fake catalog."
  (setq gnosis-test-library-ui--sources
        (seq-remove (lambda (s) (equal (plist-get s :id) id)) gnosis-test-library-ui--sources)))

;;; Tests

(ert-deftest gnosis-test-library-ui-sources-batch-statuses ()
  "Sources list by title with their statuses, read once in a batch."
  (gnosis-test-library-ui--with (gnosis-test-library-ui--books)
    (setq gnosis-test-library-ui--statuses '(("p" . pending) ("h" . failed))
          gnosis-test-library-ui--calls nil)
    (gnosis-library-ui--draw 120)
    (should (equal '((statuses 3)) gnosis-test-library-ui--calls))
    (let ((text (buffer-string)))
      (should (< (string-search "Anatomy" text) (string-search "Histology" text)
                 (string-search "Physiology" text)))
      (dolist (shown '("indexing…" "unreadable" "anatomy · exam" "3rd ed."))
        (should (string-search shown text)))
      (should (equal "No text layer"
                     (get-text-property (string-search "unreadable" text) 'help-echo text))))
    (should (string-search "3 sources · 1 searchable · 1 indexing · 1 unreadable"
                           (gnosis-library-ui--header)))))

(ert-deftest gnosis-test-library-ui-fills-from-empty ()
  "An empty library names the key to add; once rows arrive the first is selected."
  (gnosis-test-library-ui--with nil
    (should (string-search (concat (gnosis-test-library-ui--key 'gnosis-library-ui-add)
                                   " add a document")
                           (buffer-string)))
    (should-not (romacs-list-row))
    (should-not (bound-and-true-p hl-line-mode))
    (setq gnosis-test-library-ui--sources (gnosis-test-library-ui--books))
    (run-hook-with-args 'gnosis-library-index-hook "a")
    (should (equal "a" (plist-get (romacs-list-row) :id)))
    (should (= (point) (window-point (get-buffer-window (current-buffer)))))
    (should hl-line-mode)))

(ert-deftest gnosis-test-library-ui-course-filter-scopes-search ()
  "A course filter narrows the rows and scopes search, never to everything."
  (gnosis-test-library-ui--with (gnosis-test-library-ui--books)
    (gnosis-library-ui-filter-tag "anatomy")
    (should-not (string-search "Physiology" (buffer-string)))
    (should (string-search "2 of 3 sources" (gnosis-library-ui--header)))
    (gnosis-library-ui-search "brachial plexus")
    (should (equal '(search "brachial plexus" ("a" "h") 200) (gnosis-test-library-ui--last 'search)))
    (should (string-search "No indexed page mentions “brachial plexus”." (buffer-string)))
    (gnosis-library-ui-back)
    (gnosis-library-ui-filter-tag "")
    (should (string-search "Physiology" (buffer-string)))
    (gnosis-library-ui-search "x")
    (should (equal '(search "x" nil 200) (gnosis-test-library-ui--last 'search)))
    (gnosis-library-ui-back)
    (setq gnosis-library-ui--filter "zzz"
          gnosis-test-library-ui--calls nil)
    (gnosis-library-ui--redraw)
    (should-error (gnosis-library-ui-search "x") :type 'user-error)
    (should-not (gnosis-test-library-ui--last 'search))))

(ert-deftest gnosis-test-library-ui-search-hits ()
  "Hits group by source, show printed labels, and open and cite physical pages."
  (gnosis-test-library-ui--with (gnosis-test-library-ui--books)
    (setq gnosis-test-library-ui--hits
          (list (list :id "p" :page 14 :label "xii" :snippet "Heart\n\nthe cardiac\n  cycle begins")
                (list :id "a" :page 3 :label nil :snippet "cardiac cycle")
                (list :id "p" :page 14 :label nil :snippet "cardiac cycle again")))
    (gnosis-test-library-ui--goto "a")
    (gnosis-library-ui-search "cardiac cycle")
    (should (equal '(hit "p" 14 0) (plist-get (romacs-list-row) :id)))
    (let ((text (buffer-string)))
      (should (< (string-search "Physiology  2 pages" text) (string-search "Anatomy  1 page" text)))
      (should (string-search "p. xii" text))
      (should (string-search "Heart · the cardiac cycle begins" text)))
    (pcase-dolist (`(,row ,id ,page) '(((hit "p" 14 0) "p" 14) ((hit "p" 14 1) "p" 14)
                                       ((group "a") "a" 3)))
      (ert-info ((format "%S" row))
        (gnosis-test-library-ui--goto row)
        (gnosis-library-ui-open)
        (should (equal (list 'open id page) (gnosis-test-library-ui--last 'open)))
        (gnosis-library-ui-copy-citation)
        (should (equal (format "[[gnosis-cite:%s::%s][cite]]" id page) (car kill-ring)))))
    (gnosis-library-ui-back)
    (should (equal '(source "a") (list (plist-get (romacs-list-row) :kind)
                                       (plist-get (romacs-list-row) :id))))))

(ert-deftest gnosis-test-library-ui-source-commands ()
  "A source row cites the whole source, opens at a page, searches alone,
adds under the course shown and relocates a missing document."
  (gnosis-test-library-ui--with (gnosis-test-library-ui--books)
    (let ((file (expand-file-name "new.pdf" gnosis-test-library-ui--dir)))
      (gnosis-test-library-ui--goto "p")
      (gnosis-library-ui-copy-citation)
      (should (equal "[[gnosis-cite:p::nil][cite]]" (car kill-ring)))
      (gnosis-library-ui-open-page 42)
      (should (equal '(open "p" 42) (gnosis-test-library-ui--last 'open)))
      (gnosis-library-ui-search-source "renal")
      (should (equal '(search "renal" ("p") 200) (gnosis-test-library-ui--last 'search)))
      (gnosis-library-ui-back)
      (gnosis-library-ui-filter-tag "exam")
      (gnosis-library-ui-add file)
      (should (equal (list 'add file '(:tags ("exam"))) (gnosis-test-library-ui--last 'add)))
      (should (equal '(index "new") (gnosis-test-library-ui--last 'index)))
      (should (equal "new" (plist-get (romacs-list-row) :id)))
      (with-temp-file file (insert "%PDF"))
      (gnosis-test-library-ui--goto "a")
      (delete-file (plist-get (gnosis-test-library-ui--find "a") :file))
      (setq gnosis-test-library-ui--calls nil)
      (let ((err (should-error (gnosis-library-ui-open) :type 'user-error)))
        (should (string-search (gnosis-test-library-ui--key 'gnosis-library-ui-relocate) (cadr err))))
      (should-not (gnosis-test-library-ui--last 'open))
      (gnosis-library-ui-relocate file)
      (should (equal (list 'relocate "a" file) (gnosis-test-library-ui--last 'relocate)))
      (should (equal '(index "a") (gnosis-test-library-ui--last 'index))))))

(ert-deftest gnosis-test-library-ui-index-hook-refreshes ()
  "A finished indexing job redraws the sources, or runs the shown search again."
  (gnosis-test-library-ui--with (gnosis-test-library-ui--books)
    (gnosis-test-library-ui--goto "p")
    (gnosis-library-ui-index-source)
    (should (string-search "indexing…" (buffer-string)))
    (setf (alist-get "p" gnosis-test-library-ui--statuses nil nil #'equal) 'ready)
    (run-hook-with-args 'gnosis-library-index-hook "p")
    (should-not (string-search "indexing…" (buffer-string)))
    (should (equal "p" (plist-get (romacs-list-row) :id)))
    (setq gnosis-test-library-ui--hits (list (list :id "a" :page 3 :snippet "old recall text")))
    (gnosis-library-ui-search "recall")
    (setq gnosis-test-library-ui--hits
          (append gnosis-test-library-ui--hits
                  (list (list :id "p" :page 9 :snippet "new recall text"))))
    (run-hook-with-args 'gnosis-library-index-hook "p")
    (should (string-search "new recall text" (buffer-string)))
    (should (equal '(hit "a" 3 0) (plist-get (romacs-list-row) :id)))))

(ert-deftest gnosis-test-library-ui-outdated-rows-refused ()
  "A hit or source changed or removed since the draw neither opens nor cites."
  (gnosis-test-library-ui--with (gnosis-test-library-ui--books)
    (setq gnosis-test-library-ui--hits (list (list :id "p" :page 9 :snippet "recall")))
    (gnosis-library-ui-search "recall")
    (setf (alist-get "p" gnosis-test-library-ui--statuses nil nil #'equal) 'stale)
    (setq gnosis-test-library-ui--hits nil
          gnosis-test-library-ui--calls nil)
    (should-error (gnosis-library-ui-open) :type 'user-error)
    ;; The search ran again instead.
    (should (gnosis-test-library-ui--last 'search))
    (should (string-search "No indexed page mentions" (buffer-string))))
  (gnosis-test-library-ui--with (gnosis-test-library-ui--books)
    (setq gnosis-test-library-ui--hits (list (list :id "p" :page 9 :snippet "recall")))
    (gnosis-library-ui-search "recall")
    (setf (alist-get "p" gnosis-test-library-ui--statuses nil nil #'equal) 'stale)
    (should-error (gnosis-library-ui-copy-citation) :type 'user-error)
    (gnosis-test-library-ui--remove "p")
    (let ((err (should-error (gnosis-library-ui-copy-citation) :type 'user-error)))
      (should (string-search "Physiology is no longer in the library" (cadr err))))
    (gnosis-library-ui-back)
    (gnosis-test-library-ui--goto "h")
    (gnosis-test-library-ui--remove "h")
    (should-error (gnosis-library-ui-open) :type 'user-error)
    (should-not (string-search "Histology" (buffer-string)))
    (should-not (gnosis-test-library-ui--last 'open))
    (should-not kill-ring)))

(ert-deftest gnosis-test-library-ui-columns ()
  "Titles, notes and tags keep their columns whatever the width and status.
A long title takes the room of empty cells after it, and no line overflows."
  (gnosis-test-library-ui--with (gnosis-test-library-ui--books)
    (setq gnosis-test-library-ui--statuses '(("p" . pending) ("h" . failed))
          gnosis-test-library-ui--hits
          (list (list :id "a" :page 1 :snippet (concat (make-string 80 ?x) " cardiac cycle "
                                                       (make-string 80 ?y)))))
    (dolist (width '(40 60 80 120))
      (ert-info ((format "width %d" width))
        (gnosis-library-ui--draw width)
        (should (= 1 (length (delete-dups (mapcar #'gnosis-test-library-ui--column
                                                  '("Anatomy" "Physiology" "Histology"))))))))
    (gnosis-library-ui--draw 114)
    (let ((slots (mapcar #'gnosis-test-library-ui--column '("physiology" "Gray"))))
      (dolist (note '("indexing…" "unreadable"))
        (should (= (cadr slots) (gnosis-test-library-ui--column note))))
      (setq gnosis-test-library-ui--statuses nil)
      (gnosis-library-ui--draw 114)
      (should (equal slots (mapcar #'gnosis-test-library-ui--column '("physiology" "Guyton")))))
    (dolist (state '(sources hits empty))
      (pcase state
        ('hits (gnosis-library-ui-search "cardiac cycle"))
        ('empty (gnosis-library-ui-back) (setq gnosis-library-ui--filter "zzz")))
      (dolist (width '(40 80 120))
        (gnosis-library-ui--draw width)
        (dolist (line (split-string (buffer-string) "\n"))
          (ert-info ((format "%s at %d: %s" state width line))
            (should (<= (string-width line) width)))))))
  (let ((long (concat "Long" (make-string 70 ?T))))
    (gnosis-test-library-ui--with
        (list (gnosis-test-library-ui--src "x" long :tags '("xtag"))
              (gnosis-test-library-ui--src "y" "Short" :author "Ann" :tags '("ytag")))
      (gnosis-library-ui--draw 114)
      (should (string-search long (buffer-string)))
      (should (= (gnosis-test-library-ui--column "xtag") (gnosis-test-library-ui--column "ytag")))
      (should (> (gnosis-test-library-ui--column "xtag") (gnosis-test-library-ui--column "Ann"))))))

(ert-deftest gnosis-test-library-ui-backlinks-dashboard ()
  "Cited-by shows the citing notes and themata in the real dashboard, again
and again from the library."
  (gnosis-test-with-db
    (gnosis--insert-into 'nodes '(["n1" "n1.org" "Cardiac notes" "1" nil nil nil]))
    (let ((thema (gnosis-test--add-basic-thema "Which phase fills?" "diastole"))
          (gnosis-dashboard-buffer-name " *gnosis-library-cited*"))
      (unwind-protect
          (gnosis-test-library-ui--with (gnosis-test-library-ui--books)
            (cl-letf (((symbol-function 'gnosis-library-backlinks)
                       (lambda (_id) (list :nodes '("n1") :themata (list thema)))))
              (dotimes (_ 2)
                (with-current-buffer gnosis-library-ui-buffer-name
                  (gnosis-test-library-ui--goto "a")
                  (gnosis-library-ui-show-notes))
                (with-current-buffer gnosis-dashboard-buffer-name
                  (should (derived-mode-p 'gnosis-dashboard-nodes-mode))
                  (should (equal '("n1") gnosis-dashboard-nodes-current-ids)))
                (with-current-buffer gnosis-library-ui-buffer-name
                  (gnosis-library-ui-show-themata))
                (with-current-buffer gnosis-dashboard-buffer-name
                  (should (derived-mode-p 'gnosis-dashboard-themata-mode))
                  (should (equal (list thema) gnosis-dashboard-themata-current-ids))))))
        (when-let* ((buffer (get-buffer gnosis-dashboard-buffer-name)))
          (with-current-buffer buffer (gnosis-dashboard--cancel-load))
          (kill-buffer buffer))))))

(ert-deftest gnosis-test-library-ui-visit-note ()
  "The source note opens at the source's entry."
  (gnosis-test-library-ui--with (gnosis-test-library-ui--books)
    (gnosis-test-library-ui--goto "h")
    (let ((note (plist-get (gnosis-test-library-ui--find "h") :node-file)))
      (with-temp-file note (insert "#+title: x\n* Histology\n:PROPERTIES:\n:ID: h\n:END:\n"))
      (save-window-excursion
        (gnosis-library-ui-visit-note)
        (unwind-protect
            (progn (should (equal note buffer-file-name))
                   (should (looking-at-p "\\* Histology")))
          (kill-buffer))))))

(provide 'gnosis-test-library-ui)
;;; gnosis-test-library-ui.el ends here
