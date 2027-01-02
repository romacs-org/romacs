;;; references.el --- Read bibliographies a page at a time  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; The VM owns file snapshots.  Lisp supplies the visiting buffer and
;; the order of the sources, and keeps JSON on the existing CSL path.

;;; Code:

(require 'json)
(require 'seq)

(declare-function romacs--references-state "crates/romacs-vm/src/prims/references.rs" (file buffer))
(declare-function romacs--references-read "crates/romacs-vm/src/prims/references.rs" (file asked buffer coding stamp mode))
(declare-function romacs--references-decoded "crates/romacs-vm/src/prims/references.rs" (file asked stamp text &optional fallback background))
(declare-function romacs--references-trim "crates/romacs-vm/src/prims/references.rs" (bytes idle))
(declare-function romacs--references-source "crates/romacs-vm/src/prims/references.rs" (file revision &optional damaged))
(declare-function romacs--references-page "crates/romacs-vm/src/prims/references.rs" (file revision start query))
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

(defun references--name (row)
  (format "%s %s %s  [%s]" (plist-get row :author) (plist-get row :year)
          (plist-get row :title) (plist-get row :key)))

(defun references--json-index (file revision)
  (with-temp-buffer
    (insert (romacs--references-source file revision))
    (goto-char (point-min))
    (let ((table (references--parse-json)) rows)
      (maphash
       (lambda (key item)
         (push (list :id (list file revision key) :key key :type (alist-get 'type item)
                     :author (or (alist-get 'author item) (alist-get 'editor item))
                     :year (alist-get 'year item) :title (alist-get 'title item)
                     :file file :line nil) rows))
       table)
      (setq rows (nreverse rows))
      (list :json table :published revision :rows rows :names (mapcar #'references--name rows)
            :pages (vconcat rows)))))

(defun references--json-source (file state cache)
  (let ((revision (plist-get state :revision)))
    (when (and (> revision 0) (not (equal revision (cadr cache))))
      (setcdr cache
              (cons revision
                    (condition-case err (references--json-index file revision)
                      (error (plist-put (or (cddr cache) (list :json nil)) :error (error-message-string err)))))))
    ;; Remember the failed attempt in CACHE, but publish the revision
    ;; belonging to the retained rows and their IDs.
    (when-let* ((issue (plist-get (cddr cache) :error)))
      (unless (plist-get state :error) (plist-put state :error issue))
      (setq state (plist-put state :decoded revision))
      (plist-put state :revision (or (plist-get (cddr cache) :published) 0)))
    (append state (or (cddr cache) '(:json nil)))))

(defun references--json-page (source start query)
  (let* ((pages (plist-get (cdr source) :pages))
         (end (min (+ start 64) (length pages)))
         (rows (append (seq-subseq pages start end) nil)))
    (cons (and (< end (length pages)) end)
          (if (equal query "") rows
            (seq-filter (lambda (row)
                          (let ((key (plist-get row :key)))
                            (string-match-p (regexp-quote query) (format "%s %s" key (references-lookup source key)))))
                        rows)))))

;; Per native slot, keep a true name and (for CSL only) the projection.
(defvar references--cache (make-hash-table :test #'equal))

(defun references--trim (&optional bytes idle)
  (dolist (file (romacs--references-trim (or bytes (* 32 1024 1024)) (or idle 60)))
    (remhash file references--cache)))

;; The initiating buffer can die before its next poll.  Reap its worker
;; even if no buffer asks for the bibliography again.
(add-hook 'post-gc-hook #'references--trim)

(defun references--attributes (path)
  (let ((a (file-attributes path)))
    (sxhash-equal (list (file-attribute-file-identifier a) (file-attribute-size a)
                        (file-attribute-modification-time a) (file-attribute-status-change-time a)))))

;; Reserve the order before a handler, truename walk or read can yield.
;; Evicting a file must never reset its request order.
(defvar references--request 0)

(defun references--cached (path)
  (or (gethash path references--cache)
      (puthash path (list nil) references--cache)))

(defun references--buffer (path refresh)
  (let* ((cache (references--cached path))
         (alias (if refresh (setcar cache (abbreviate-file-name (file-truename path)))
                  (car cache))))
    (or (get-file-buffer path) (get-truename-buffer path)
        (and alias (not (equal alias path)) (get-truename-buffer alias)))))

(defun references--decode (path asked stamp coding background)
  (let ((before (references--attributes path)))
    (with-temp-buffer
      (insert-file-contents path)
      (unless (equal before (references--attributes path))
        (error "Bibliography changed during read"))
      ;; Flag unmarked Latin-1 fallback, including JabRef's % Encoding:.
      (romacs--references-decoded
       path asked stamp (current-buffer)
       (and (eq (coding-system-base last-coding-system-used) 'iso-latin-1)
            (not coding) (not (looking-at-p ".*-\\*-.*coding:.*-\\*-")))
       background))))

(defun references--read (path mode handler)
  "Check PATH explicitly, or advance one passive read in MODE poll or refresh."
  (let ((asked (cl-incf references--request)))
    (condition-case err
        (let* ((coding (or coding-system-for-read
                           (let ((cs (car-safe (find-operation-coding-system 'insert-file-contents path nil))))
                             (unless (eq cs 'undecided) cs))))
               (id (and coding (sxhash-equal coding)))
               (stamp (and handler (references--attributes path)))
               (buffer (references--buffer path (not (or handler (eq mode 'poll)))))
               (answer (romacs--references-read path asked buffer id stamp mode)))
          (when (consp answer)
            (setq asked (car answer)
                  answer (references--decode path asked (cdr answer) coding mode)))
          (if (and (not mode) (eq answer t)) (references--read path nil handler) answer))
      (error (romacs--references-decoded path asked nil (error-message-string err))))))

(defun references--source (file mode)
  (let* ((handler (find-file-name-handler file 'insert-file-contents))
         (path (if handler file (expand-file-name file))))
    (cons path (unless (or (eq mode 'cached) (and handler mode))
                 (references--read path mode handler)))))

(defun references--published (source mode)
  "Collect SOURCE after all files have had their turn to wait."
  (let* ((path (car source))
         (handler (find-file-name-handler path 'insert-file-contents))
         (buffer (unless handler (if (eq mode 'cached) (get-file-buffer path)
                                   (references--buffer path nil))))
         (state (romacs--references-state path buffer)))
    (unless mode (plist-put state :error (cdr source)))
    (when (or handler (not mode)) (plist-put state :pending nil))
    (when (and handler (zerop (plist-get state :revision)) (not (plist-get state :error)))
      (setq state (plist-put state :unread t)))
    (cons path (if (string-suffix-p ".json" path)
                   (references--json-source path state (references--cached path))
                 state))))

(defun references-pending-p (sources)
  "Whether any file in SOURCES still awaits a result."
  (seq-some (lambda (item) (plist-get (cdr item) :pending)) sources))

(defun references-open (files &optional mode)
  "Return revisioned SOURCES for FILES in order.
MODE cached inspects published text, refresh starts checks and poll
takes ready answers.  Only an explicit call (nil MODE) waits or uses
file name handlers.  Its text is as new as the call, or has :error."
  (let* ((reads (mapcar (lambda (file) (references--source file mode)) files))
         sources)
    ;; Catch edits made during a wait once.  Keep collecting nonblocking
    ;; even if typing continues while we parse the new draft.
    (unless mode
      (dolist (read reads)
        (let ((path (car read)))
          (when (and (not (cdr read)) (not (find-file-name-handler path 'insert-file-contents))
                     (plist-get (romacs--references-state path (references--buffer path nil)) :changed))
            (setcdr read (references--read path nil nil))))))
    (setq sources (mapcar (lambda (read) (references--published read mode)) reads))
    (unless (eq mode 'cached) (references--trim))
    sources))

(defun references-revisions (sources)
  "Return the file and text revision of each member of SOURCES."
  (mapcar (lambda (s) (cons (car s) (plist-get (cdr s) :revision))) sources))

(defun references-current (revisions &optional completion)
  "Reopen missing files in REVISIONS.  Only COMPLETION follows edits."
  (let* ((files (mapcar #'car revisions))
         (sources (references-open files 'cached)))
    ;; Reopen evicted snapshots only.  An unavailable source stays
    ;; unavailable until the next explicit read, even across eviction.
    (let ((previous revisions) missing)
      (dolist (source sources)
        (when (and (> (cdr (pop previous)) 0)
                   (zerop (plist-get (cdr source) :revision))
                   (not (plist-get (cdr source) :error)))
          (push (car source) missing)))
      (when missing
        (references-open missing)
        (setq sources (references-open files 'cached))))
    (unless (or completion (equal revisions (references-revisions sources)))
      (user-error "Bibliography changed, list it again"))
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
     ((plist-member state :json) (when-let* ((table (plist-get state :json))) (hash-table-keys table)))
     (t (romacs--references-keys (car source) (plist-get state :revision) near (or distance 0))))))

(defun references-entry (files key)
  "Return all fields for KEY in FILES, or nil if absent.
A row's :id selects that exact entry, rejecting a stale revision.
String keys use Org precedence, last file and last definition first."
  (if (stringp key)
      (seq-some (lambda (s) (references-lookup s key)) (nreverse (references-open files)))
    (let ((source (car (references-open (list (car key))))))
      (unless (equal (cadr key) (plist-get (cdr source) :revision))
        (user-error "Bibliography changed, list it again"))
      (references-lookup source (nth 2 key)))))

(defun references--page (source start text)
  (let ((state (cdr source)))
    (if (plist-member state :json)
        (references--json-page source start text)
      (romacs--references-page (car source) (plist-get state :revision) start text))))

(defun references-prepare (sources)
  "Prepare native completion over SOURCES, yielding until indexing finishes.
Return them as published then: another reader may have read a file again."
  (while (seq-remove (lambda (s)
                       (or (plist-member (cdr s) :json)
                           (romacs--references-prepare (car s) (plist-get (cdr s) :revision))))
                     sources)
    (sleep-for 0.005)
    (setq sources (references-open (mapcar #'car sources) 'cached)))
  sources)

(defun references--rank (rows text &optional names table)
  (let* ((key (and (or (not table) (gethash text table))
                   (seq-find (lambda (r) (equal (plist-get r :key) text)) rows)))
         (ranked (romacs--fzf-filter rows text t 2000 (or names (mapcar #'references--name rows)))))
    (seq-take (if key (cons key (delq key ranked)) ranked) 64)))

(defun references--json-matches (source text)
  (let ((s (cdr source)))
    (references--rank (plist-get s :rows) text (plist-get s :names) (plist-get s :json))))

(defun references--shadowed-p (earlier key)
  (seq-some (lambda (source) (references-lookup source key)) earlier))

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
an empty page may have a cursor.  A non-nil :stale gives the failure
that forced reuse of an earlier reading.  Each row has :id, :key, :type,
:author, :year, :title, :file and :line.  Duplicates retain distinct ids."
  (let* ((cursor (and (consp query) query))
         (sources (if cursor (references-current (plist-get cursor :remaining))
                    (references-open files)))
         (text (if cursor (plist-get cursor :text) (or query "")))
         (remaining (references-revisions sources))
         (revision (or (plist-get cursor :revision) remaining))
         (page (and sources (references--page (car sources) (or (plist-get cursor :start) 0) text)))
         (next (if (car page) remaining (cdr remaining))))
    (list :revision revision :rows (cdr page)
          :stale (and (cdr page) (plist-get (cdar sources) :error))
          :cursor (and next (list :remaining next :start (or (car page) 0)
                                  :text text :revision revision)))))

(defun references-problems (files)
  "Return problems in FILES as plists with :file, :line and :message."
  (let (problems)
    (dolist (source (references-open files))
      (let ((file (car source)) (state (cdr source)))
        (when (plist-get state :error)
          (push (list :file file :line nil :message (plist-get state :error)) problems))
        (when (plist-get state :damaged)
          (dolist (line (romacs--references-source file (or (plist-get state :decoded) (plist-get state :revision)) t))
            (push (list :file file :line line :message "Check bibliography encoding") problems)))
        (unless (plist-member state :json)
          (dolist (line (romacs--references-source file (plist-get state :revision)))
            (push (list :file file :line line :message "Malformed bibliography entry") problems)))))
    (nreverse problems)))

(provide 'references)
;;; references.el ends here
