;;; references.el --- Read bibliographies a page at a time  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; The VM owns file snapshots.  Lisp supplies the visiting buffer and
;; the order of the sources, and keeps JSON on the existing CSL path.

;;; Code:

(require 'json)
(require 'seq)

(declare-function romacs--references-sync "crates/romacs-vm/src/prims/references.rs" (file buffer mode))
(declare-function romacs--references-source "crates/romacs-vm/src/prims/references.rs" (file revision))
(declare-function romacs--references-page "crates/romacs-vm/src/prims/references.rs" (file revision start query &optional unique))
(declare-function romacs--references-entry "crates/romacs-vm/src/prims/references.rs" (file revision key raw))
(declare-function romacs--references-keys "crates/romacs-vm/src/prims/references.rs" (file revision key distance))

(declare-function romacs--references-search "crates/romacs-vm/src/prims/references.rs" (file revision query exact))
(declare-function romacs--references-prepare "crates/romacs-vm/src/prims/references.rs" (file revision))
(declare-function romacs--fzf-filter "crates/romacs-vm/src/prims/fzf.rs" (candidates query case parallel &optional names))

;; The CSL JSON projection follows Nicolas Goaziou's reader in oc-basic.el.
(defun references--year (issued)
  (let ((date (or (alist-get 'date-parts issued)
                  (alist-get 'literal issued) (alist-get 'raw issued))))
    (cond
     ((consp date)
      (let ((year (caar date)))
        (cond ((numberp year) (number-to-string year))
              ((stringp year) year)
              (t (error "Expected a year in CSL-JSON date-parts, got %S" year)))))
     ((stringp date)
      (if (string-match (rx (= 4 digit)) date) (match-string 0 date) date))
     (t (error "Unknown CSL-JSON date format %S" issued)))))

(defun references--json-field (pair)
  (pcase (car pair)
    ((or 'author 'editor)
     (cons (car pair)
           (mapconcat (lambda (person)
                        (concat (alist-get 'family person) " " (alist-get 'given person)))
                      (cdr pair) " and ")))
    ('issued (cons 'year (references--year (cdr pair))))
    (_ pair)))

(defun references--parse-json ()
  (let ((entries (make-hash-table :test #'equal))
        (json-array-type 'list)
        (json-key-type 'symbol))
    (dolist (item (json-read))
      (puthash (alist-get 'id item) (mapcar #'references--json-field item) entries))
    entries))

(defvar references--json (make-hash-table :test #'equal))

(defun references--json-source (file state mode)
  (let* ((revision (plist-get state :revision))
         (cached (gethash file references--json)))
    (when (and mode (> revision 0) (not (equal revision (car cached))))
      (setq cached
            (condition-case err
                (with-temp-buffer
                  (insert (romacs--references-source file revision))
                  (goto-char (point-min))
                  (let ((table (references--parse-json)))
                    (list revision table (vconcat (hash-table-keys table)))))
              (error (list revision (nth 1 cached) (nth 2 cached)
                           (error-message-string err)))))
      (puthash file cached references--json))
    (when (nth 3 cached) (setq state (plist-put state :error (nth 3 cached))))
    (append state (list :json (nth 1 cached) :keys (nth 2 cached)))))

(defvar references--users (make-hash-table :test #'equal))
(defvar references--aliases (make-hash-table :test #'equal))
(defvar-local references--ownership nil)

(defun references--release (files)
  (dolist (file files)
    (let ((left (1- (gethash file references--users))))
      (if (> left 0) (puthash file left references--users)
        (remhash file references--users)
        (remhash file references--aliases)
        (remhash file references--json)
        (romacs--references-sync file nil 'release)))))

(defun references--retain (&optional files)
  ;; Most buffers release on kill.  Temporary export buffers can suppress
  ;; kill hooks, so finalize any files still held when the buffer is gone.
  (unless references--ownership
    (let ((held (list nil)))
      (setq references--ownership
            (cons held (make-finalizer (lambda () (references--release (car held)))))))
    (add-hook 'kill-buffer-hook #'references--retain nil t)
    (add-hook 'change-major-mode-hook #'references--retain nil t))
  (let* ((held (car references--ownership))
         (old (car held)))
    (unless (equal old files)
      (dolist (file files)
        (puthash file (1+ (gethash file references--users 0)) references--users))
      (setcar held files)
      (references--release old))))

(defun references--stamp (file)
  (let ((attrs (file-attributes file)))
    (list (file-attribute-file-identifier attrs) (file-attribute-size attrs)
          (file-attribute-modification-time attrs) (file-attribute-status-change-time attrs))))

(defun references--decode (file)
  ;; Handlers and coding systems belong to insert-file-contents.  Hand
  ;; only a frozen copy of its result back to the parsing worker.
  (condition-case err
      (with-temp-buffer
        (let ((before (references--stamp file)))
          (insert-file-contents file)
          (unless (equal before (references--stamp file))
            (error "Bibliography changed during read"))
          (goto-char (point-min))
          (when (re-search-forward "[\x3fff80-\x3fffff]" nil t)
            (error "Undecodable bibliography text"))
          (romacs--references-sync file (current-buffer) 'decoded)))
    (error (romacs--references-sync file (error-message-string err) 'failed))))

(defun references--external-p (path)
  (or coding-system-for-read
      (find-file-name-handler path 'insert-file-contents)
      (let ((coding (car-safe (find-operation-coding-system 'insert-file-contents path nil))))
        (and coding (not (eq coding 'undecided))))))

(defun references--buffer (path mode)
  (or (get-file-buffer path)
      (get-truename-buffer path)
      (let ((alias
             (if (and (eq mode 'refresh) (not (find-file-name-handler path 'file-truename)))
                 (puthash path (file-truename path) references--aliases)
               (gethash path references--aliases))))
        (and alias (not (equal alias path)) (get-truename-buffer alias)))))

(defun references--source (path mode)
  (let* ((buffer (references--buffer path mode))
         (external (and (eq mode 'refresh) (not (and buffer (buffer-modified-p buffer)))
                        (references--external-p path)))
         (state (if external (references--decode path)
                  (romacs--references-sync path buffer mode))))
    (when (and mode (plist-get state :decode)) (setq state (references--decode path)))
    (cons path (if (equal (file-name-extension path) "json")
                   (references--json-source path state mode)
                 state))))

(defun references-pending-p (sources)
  "Whether any file in SOURCES still awaits a result."
  (seq-some (lambda (item) (plist-get (cdr item) :pending)) sources))

(defun references-open (files &optional mode)
  "Return revisioned SOURCES for FILES in order.
With MODE cached only inspect the last results.  With refresh start
checks and return immediately, with poll take any ready answers.
By default wait for the worker, rechecking visiting buffers after waits."
  (unless (eq mode 'cached)
    (setq files (mapcar #'expand-file-name files))
    (references--retain (delete-dups (copy-sequence files))))
  (let* ((action (unless (eq mode 'cached) (or mode 'refresh)))
         (sources (mapcar (lambda (file) (references--source file action)) files)))
    (unless mode
      (let ((deadline (+ (float-time) 10)) (delay 0.002))
        (while (references-pending-p sources)
          (when (> (float-time) deadline) (error "Bibliography read timed out"))
          (sleep-for delay)
          (setq delay (min 0.016 (* 2 delay)))
          (setq sources (references-open files 'poll)))))
    sources))

(defun references-lookup (source key &optional raw)
  "Look up KEY in one SOURCE from `references-open'.
RAW keeps the original TeX and direct fields for Org export."
  (let ((state (cdr source)))
    (cond
     ((hash-table-p state) (gethash key state))
     ((plist-member state :json) (and (plist-get state :json) (gethash key (plist-get state :json))))
     (t (romacs--references-entry (car source) (plist-get state :revision) key raw)))))

(defun references-keys (source &optional near distance)
  "List keys in SOURCE, optionally prefiltering near NEAR by DISTANCE."
  (let ((state (cdr source)))
    (cond
     ((hash-table-p state) (hash-table-keys state))
     ((plist-member state :json) (append (plist-get state :keys) nil))
     (t (romacs--references-keys (car source) (plist-get state :revision) near (or distance 0))))))

(defun references-entry (files key)
  "Return all fields for KEY in FILES, or nil if absent.
A row's :id selects that exact entry, rejecting a stale revision.
String keys use Org precedence, last file and last definition first."
  (let ((sources (references-open files)))
    (if (stringp key)
        (seq-some (lambda (source) (references-lookup source key)) (reverse sources))
      (let ((source (assoc (car key) sources)))
        (unless (and source (equal (cadr key) (plist-get (cdr source) :revision)))
          (user-error "Stale bibliography entry"))
        (references-lookup source (nth 2 key))))))

(defun references--json-page (source start query)
  (let* ((state (cdr source))
         (keys (plist-get state :keys))
         (end (min (+ start 64) (length keys)))
         rows)
    (while (< start end)
      (let* ((key (aref keys start))
             (item (references-lookup source key)))
        (when (string-match-p (regexp-quote query) (format "%s %s" key item))
          (push (list :id (list (car source) (plist-get state :revision) key)
                      :key key :type (alist-get 'type item)
                      :author (or (alist-get 'author item) (alist-get 'editor item))
                      :year (alist-get 'year item) :title (alist-get 'title item)
                      :file (car source) :line nil) rows)))
      (setq start (1+ start)))
    (cons (and (< end (length keys)) end) (nreverse rows))))

(defun references--page (source start text &optional unique)
  (let ((state (cdr source)))
    (if (plist-member state :json)
        (references--json-page source start text)
      (romacs--references-page (car source) (plist-get state :revision) start text unique))))

(defun references--shadowed-p (earlier key)
  (seq-some (lambda (source) (references-lookup source key)) earlier))

(defun references-prepare (sources)
  "Prepare native completion over SOURCES, yielding until indexing finishes."
  (while sources
    (setq sources
          (seq-remove (lambda (source)
                        (or (plist-member (cdr source) :json)
                            (romacs--references-prepare (car source) (plist-get (cdr source) :revision))))
                      sources))
    (when sources (sleep-for 0.005))))

(defun references--rank (rows text)
  (let ((names (mapcar (lambda (row)
                         (format "%s %s %s  [%s]" (plist-get row :author)
                                 (plist-get row :year) (plist-get row :title)
                                 (plist-get row :key))) rows)))
    (seq-take (romacs--fzf-filter rows text t 2000 names) 64)))

(defun references--json-matches (source text)
  (let ((start 0) rows)
    (while start
      (let ((page (references--json-page source start "")))
        (dolist (row (cdr page)) (push row rows))
        (setq start (car page))))
    (references--rank (nreverse rows) text)))

(defun references-matches (sources text &optional exact)
  "Rank matches for TEXT over SOURCES and return up to 64 rows.
EXACT asks for substring matching instead of fuzzy matching."
  (let (seen rows)
    (dolist (source sources)
      (let ((matches (if (plist-member (cdr source) :json)
                         (references--json-matches source text)
                       (romacs--references-search (car source) (plist-get (cdr source) :revision)
                                                  text exact))))
        (dolist (row matches)
          (unless (references--shadowed-p seen (plist-get row :key))
            (push row rows))))
      (push source seen))
    (setq rows (nreverse rows))
    (if (cdr sources) (references--rank rows text) rows)))

(defun references-rows (files &optional query)
  "Return one bounded page of entries in FILES matching QUERY in file order.
QUERY is text, nil, or the :cursor of a previous page.  A page has
:revision (file revisions), :rows and :cursor (nil at end).  Even
an empty page may have a cursor.  Each row has :id, :key, :type,
:author, :year, :title, :file and :line.  Duplicates retain distinct ids."
  (let* ((cursor (and (consp query) query))
         (sources (if cursor (plist-get cursor :sources) (references-open files)))
         (text (if cursor (plist-get cursor :text) (or query "")))
         (start (or (plist-get cursor :start) 0))
         (source (car sources))
         (revision (or (plist-get cursor :revision)
                       (mapcar (lambda (s) (cons (car s) (plist-get (cdr s) :revision))) sources)))
         (page (and source (references--page source start text)))
         (next (if (car page) sources (cdr sources))))
    (list :revision revision :rows (cdr page)
          :cursor (and next (list :sources next :start (or (car page) 0)
                                  :text text :revision revision)))))

(defun references-problems (files)
  "Return problems in FILES as plists with :file, :line and :message."
  (let (problems)
    (dolist (source (references-open files))
      (let ((file (car source)) (state (cdr source)))
        (when (plist-get state :error)
          (push (list :file file :line nil :message (plist-get state :error)) problems))
        (unless (plist-member state :json)
          (dolist (line (romacs--references-source file (plist-get state :revision)))
            (push (list :file file :line line :message "Malformed bibliography entry") problems)))))
    (nreverse problems)))

(provide 'references)
;;; references.el ends here
