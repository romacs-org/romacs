;;; library-moves-tests.el --- An id is never on another file  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Random files, sources and scans against what the Library may do with an
;; id.  The code that scans, reads and writes is the real one.  Only when a
;; worker's work and its answers happen is ours: files change, the user tags
;; the worker dies and another session scans and writes between any two of
;; them.  A failure tells its seed;
;; run one with LIBRARY_SEED=N, and as many as LIBRARY_SEQUENCES says.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'library)

(defconst library-moves--names '("S/a" "S/b" "S/c" "S/d" "S/sub/e" "S/sub/f" "S/sub/g" "T/h" "T/i" "T/j") "The files there may be, less their extension.
S and T are disks.")
(defvar library-moves--root nil "The folder the disks S and T are in.")
(defvar library-moves--log nil "What was done, newest first.")
(defvar library-moves--users nil "Of each id the user has: (ID :path :seen :tags :own).
SEEN are the texts its file had, OWN what `library-moves--own' returned.")
(defvar library-moves--seen nil "What the scan under way saw, as `library-moves--snapshot' returns it.")
(defvar library-moves--told nil "The same when its worker sent what is written next.")
(defvar library-moves--before nil "The same before what is done now.")

;;;; Workers, whose time we make

(defvar library-moves--jobs nil "Jobs not delivered: each [FUNCTION ARGUMENTS CALLBACK STATE VALUE].")
(defvar library-moves--timers nil "What the Library left for a later turn, oldest first.")
(defvar library-moves--more nil "Whether the scan's worker was asked for more.")
(defvar library-moves--calm nil "Whether nothing happens during a scan.")

(defmacro library-moves--with (&rest body)
  "Evaluate BODY with a library of our own and workers that wait for us."
  `(let* ((library-moves--root (file-name-as-directory (file-truename (make-temp-file "library-moves-" t))))
          (library-database (expand-file-name "library.sqlite" library-moves--root))
          (library--connection nil) (library--scan nil) (library--reading nil) (library--unread nil) (library--reads (make-hash-table :test #'equal))
          (library-refresh-hook nil) (library-scan--piece 1) (inhibit-message t)
          (library-moves--users nil) (library-moves--log nil) (library-moves--seen nil) (library-moves--told nil) (library-moves--before nil)
          (library-moves--jobs nil) (library-moves--timers nil) (library-moves--more nil) (library-moves--calm nil)
          (library-sources (library-moves--sources '("S" "T"))))
     (cl-letf (((symbol-function 'isolate-create) #'ignore) ((symbol-function 'isolate-retire) #'ignore)
               ((symbol-function 'isolate-future-isolate) #'identity)
               ((symbol-function 'isolate-live-p) (lambda (job) (not (eq (aref job 3) 'dead))))
               ((symbol-function 'isolate-kill) (lambda (job) (aset job 3 'dead)))
               ((symbol-function 'isolate-spawn)
                (lambda (function &rest arguments)
                  (let ((job (vector function (take (- (length arguments) 2) arguments) #'ignore nil nil)))
                    (setq library-moves--jobs (append library-moves--jobs (list job)))
                    job)))
               ((symbol-function 'isolate-on-done) (lambda (job callback) (aset job 2 callback)))
               ((symbol-function 'isolate-await) (lambda (job) (if (eq (aref job 3) 'dead) (error "Killed") (aref job 4))))
               ((symbol-function 'isolate-send)
                (lambda (to message) (if (eq to 'parent) (progn (setq library-moves--told (library-moves--snapshot)) (library--sent library--scan message)) (setq library-moves--more t))))
               ((symbol-function 'isolate-receive) #'library-moves--receive)
               ((symbol-function 'run-with-timer)
                (lambda (_ _ function &rest arguments)
                  (setq library-moves--timers (append library-moves--timers (list (lambda () (apply function arguments))))))))
       (unwind-protect (progn ,@body)
         (when library--connection (sqlite-close (cdr library--connection)))
         (delete-directory library-moves--root t)))))

(defun library-moves--turn ()
  "Do what the Library left for later the longest ago."
  (when library-moves--timers
    (setq library-moves--before (library-moves--snapshot))
    (funcall (pop library-moves--timers))
    (library-moves--check)
    (setq library-moves--before nil)))

(defun library-moves--receive ()
  "Wait as a scan's worker does, while other things happen."
  (setq library-moves--more nil)
  (while (not library-moves--more)
    (unless library-moves--calm
      (when (= (random 3) 0) (library-moves--happen '(file move user user read read other disturb disturb disturb)))
      (when (= (random 25) 0) (library-moves--note 'kill) (isolate-kill library--scan)))
    (when (eq (aref library--scan 3) 'dead) (error "Killed"))
    (library-moves--turn)))

(defun library-moves--work (job)
  "Have the worker of JOB do it."
  (let ((value (condition-case nil (apply (aref job 0) (aref job 1)) (error (isolate-kill job) nil))))
    (unless (aref job 3) (aset job 3 'done))
    (aset job 4 value)))

(defun library-moves--read ()
  "Have a worker read, or if it did have what it read arrive; or both at once."
  (when-let* ((job (seq-find (lambda (job) (not (eq (aref job 0) 'library-scan-tell))) library-moves--jobs)))
    (library-moves--note 'read (aref job 1) (aref job 3))
    (let ((new (null (aref job 3))))
      (when new (library-moves--work job))
      (unless (and new (= (random 2) 0))
        (setq library-moves--jobs (delq job library-moves--jobs))
        (funcall (aref job 2) job)))))

(defun library-moves--scan ()
  "Scan, with other things in between unless `library-moves--calm'."
  (library-moves--note 'scan library-moves--calm)
  (library-refresh)
  (let ((job library--scan))
    (setq library-moves--jobs (delq job library-moves--jobs) library-moves--seen (library-moves--snapshot))
    (library-moves--work job)
    (funcall (aref job 2) job)
    (library-moves--check)
    (setq library-moves--seen nil)))

(defun library-moves--other ()
  "Have another session scan and write it all at once."
  (library-moves--note 'other)
  (let ((library--connection nil) (library--reads (make-hash-table :test #'equal)) (library-moves--seen (library-moves--snapshot)))
    (library--database)
    (unwind-protect
        (pcase-let ((`((,steps . ,moves) . ,_) (library-scan-sources library-database (library--sources))))
          (dolist (step (append steps (mapcar (lambda (move) (cons 'move move)) moves)))
            (let* ((now (library-moves--snapshot)) (library-moves--told now) (library-moves--before now))
              (library--step step)
              (library-moves--check))))
      (sqlite-close (cdr library--connection)))))

;;;; What happens

(defun library-moves--note (&rest what) (push what library-moves--log))
(defun library-moves--pick (list) (and list (nth (random (length list)) list)))
(defun library-moves--path (name) (format "%s%s.pdf" library-moves--root name))
(defun library-moves--text (path)
  "What is in the file PATH, or nil when it is not there."
  (and (file-exists-p path) (with-temp-buffer (insert-file-contents-literally path) (buffer-string))))

(defun library-moves--sources (names)
  "The sources NAMES in that order: each a disk, or Sub, the folder in S."
  (mapcar (lambda (name) (list name :type 'book :folder (concat library-moves--root (if (equal name "Sub") "S/sub/" (concat name "/"))))) names))

(defun library-moves--file ()
  "Make, delete, copy or rename a file, or have a disk go or come."
  (let* ((there (seq-filter #'file-exists-p (mapcar #'library-moves--path library-moves--names)))
         (one (library-moves--pick there)) (other (library-moves--path (library-moves--pick library-moves--names)))
         (disk (concat library-moves--root (library-moves--pick '("S" "T")))) (what (random 11)))
    (library-moves--note 'file what one other)
    (cond ((file-exists-p (concat disk "-away")) (rename-file (concat disk "-away") disk))
          ((file-exists-p (concat library-moves--root (substring (file-relative-name other library-moves--root) 0 1) "-away")))
          ((progn (make-directory (file-name-directory other) t) (< what 4))
           (write-region (format "text %d" (random 20)) nil other nil 'silent))
          ((or (null one) (equal one other)))
          ((< what 6) (delete-file one))
          ((< what 7) (copy-file one other t))
          ((< what 10) (rename-file one other t))
          ((file-exists-p disk) (rename-file disk (concat disk "-away"))))))

(defun library-moves--move ()
  "Rename the file of an item the user has to where no file or item is."
  (when-let* ((from (library-moves--pick (seq-filter #'file-exists-p (mapcar (lambda (user) (plist-get (cdr user) :path)) library-moves--users))))
              (to (library-moves--pick (seq-filter (lambda (path) (and (file-directory-p (file-name-directory path)) (not (file-exists-p path)) (not (library-item path))))
                                                   (mapcar #'library-moves--path library-moves--names)))))
    (library-moves--note 'move from to)
    (rename-file from to)))

(defun library-moves--disturb ()
  "Change the files of a move that the scan under way may have planned."
  (when-let* ((due (delq nil (mapcar (lambda (user) (let* ((from (plist-get (cdr user) :path)) (to (library-moves--rule from library-moves--seen)))
                                                      (and to (cons from to))))
                                     library-moves--users)))
              (move (library-moves--pick due)) (from (car move)) (to (cdr move)) ((file-exists-p to)) ((file-directory-p (file-name-directory from))))
    (library-moves--note 'disturb from to)
    (pcase (random 4)
      (0 (rename-file to from t))
      (1 (write-region "text of none" nil to nil 'silent))
      (2 (copy-file to from t))
      (3 (when-let* ((twin (library-moves--pick (seq-remove #'file-exists-p (mapcar #'library-moves--path library-moves--names))))
                     ((file-directory-p (file-name-directory twin))))
           (copy-file to twin)
           (library-moves--other))))))

(defun library-moves--used (id path)
  "What the user has of the item ID at PATH, from now on."
  (or (assoc id library-moves--users)
      (car (push (list id :path path :seen (list (library-moves--text path)) :tags nil :own nil) library-moves--users))))

(defun library-moves--own (id)
  "What the item ID has that no scan writes, whatever columns there are."
  (let ((columns (seq-difference (mapcar #'cadr (library--select "PRAGMA table_info(items)"))
                                 '("path" "title" "words" "type" "year" "source" "digest"))))
    (cl-mapcar #'cons columns (car (library--select (format "SELECT %s FROM items WHERE id = ?" (string-join columns ", ")) id)))))

(defun library-moves--user ()
  "Have the user add a file, or tag, read, visit or finish an item.
Each thing done is there at once, and `library-moves--check' sees it stay."
  (when-let* ((file (library-moves--pick (seq-filter #'file-exists-p (mapcar #'library-moves--path library-moves--names)))) ((= (random 5) 0)))
    (library-moves--note 'add file)
    (let ((id (library-add file "Added")))
      (plist-put (cdr (library-moves--used id file)) :own (library-moves--own id))))
  (when-let* ((row (library-moves--pick (library--select "SELECT path, id FROM items ORDER BY path"))) (id (cadr row)))
    (library-moves--note 'user row)
    (let ((user (library-moves--used id (car row))))
      (library-id (car row))
      (pcase (random 4)
        (0 (let ((tag (format "tag%d" (random 9))))
             (library-tag id (list tag) nil)
             (cl-pushnew tag (plist-get (cdr user) :tags) :test #'equal)))
        (1 (let ((page (random 1000)) (now (float-time)))
             (library--write-place `((page . ,page)) now id)
             (should (equal (list page now) (list (alist-get 'page (plist-get (library-item id) :place)) (plist-get (library-item id) :opened))))))
        (2 (library-done id) (should (plist-get (library-item id) :done)))
        (3 (library--identify id (car row))))
      (plist-put (cdr user) :own (library-moves--own id)))))

(defun library-moves--happen (kinds)
  "Have something of one of KINDS happen."
  (pcase (library-moves--pick kinds)
    ('file (library-moves--file))
    ('move (library-moves--move))
    ('user (library-moves--user))
    ('disturb (library-moves--disturb))
    ('read (library-moves--read))
    ('late (library-moves--turn))
    ('sources (let ((names (library-moves--pick '(("S" "T") ("Sub" "S" "T") ("T" "S" "Sub") ("Sub" "T")))))
                (library-moves--note 'sources names)
                (setq library-sources (library-moves--sources names))))
    ('other (library-moves--other))
    ('scan (library-moves--scan)))
  (library-moves--check))

;;;; What must hold

(defun library-moves--snapshot ()
  "What a scan has to go by now: (FILES ITEMS REACHED).
FILES are (PATH . TEXT) of what the sources have, ITEMS (PATH SOURCE DIGEST).
S does not look into the folder of Sub, but one that is there says S is."
  (let ((folders (seq-filter (lambda (source)
                               (or (and (equal (car source) "S") (assoc "Sub" library-sources) (file-directory-p (concat library-moves--root "S/sub")))
                                   (ignore-errors (directory-files-recursively (plist-get (cdr source) :folder) "\\.pdf\\'"))))
                             library-sources)))
    (list (cl-loop for name in library-moves--names for path = (library-moves--path name) for text = (library-moves--text path)
                   when (and text (seq-some (lambda (source) (string-prefix-p (plist-get (cdr source) :folder) path)) folders))
                   collect (cons path text))
          (library--select "SELECT path, source, digest FROM items")
          (mapcar #'car folders))))

(defun library-moves--rule (from seen)
  "Where a scan that saw SEEN may plan that an item goes that was at FROM, or nil.
Its digest says what it was."
  (pcase-let* ((`(,files ,items ,reached) seen) (`(,_ ,source ,digest) (assoc from items)))
    (when (and (member source reached) (not (member digest '(nil ""))) (not (assoc from files)))
      (cl-flet ((same (path) (equal digest (library-moves--digest path files))))
        (let ((new (seq-filter (lambda (file) (and (not (assoc (car file) items)) (same (car file)))) files)))
          (and (length= new 1) (caar new)))))))

(defun library-moves--open-p (from to before)
  "Whether an item at FROM may be moved to TO by a write when BEFORE was so."
  (let* ((items (cadr before)) (digest (nth 2 (assoc from items))))
    (and (not (assoc to items)) (length= (seq-filter (lambda (item) (equal digest (nth 2 item))) items) 1))))

(defun library-moves--digest (path files)
  "The digest of a file at PATH that has the text FILES says."
  (let ((text (cdr (assoc path files))) (file (concat library-moves--root "one")))
    (write-region text nil file nil 'silent)
    (prog1 (library-scan-identify file nil) (delete-file file))))

(defun library-moves--check ()
  "Check that each id is where it may be, with all that is the user's."
  (pcase-dolist (`(,id . ,user) library-moves--users)
    (let ((item (library-item id)) (from (plist-get user :path)))
      (should item)
      (let ((path (plist-get item :path)))
        (unless (equal path from)
          (should (and library-moves--seen library-moves--before))
          (should (equal path (library-moves--rule from library-moves--seen)))
          ;; The files were still so when the worker told of it, the items at the write.
          (should-not (assoc from (car library-moves--told)))
          (should (equal (assoc path (car library-moves--told)) (assoc path (car library-moves--seen))))
          (should (library-moves--open-p from path library-moves--before))
          (should (member (cdr (assoc path (car library-moves--seen))) (plist-get user :seen)))
          (plist-put user :path path))
        (should (equal (sort (mapcar #'car (library--select "SELECT tag FROM tags WHERE mine = 1 AND path = ?" path)) #'string<)
                       (sort (copy-sequence (plist-get user :tags)) #'string<)))
        (should (equal (library-moves--own id) (plist-get user :own)))
        (cl-pushnew (library-moves--text path) (plist-get user :seen) :test #'equal))
      ;; What it is known by is what was once at its place.
      (let ((digest (caar (library--select "SELECT digest FROM items WHERE id = ?" id))))
        (should digest)
        (unless (equal digest "")
          (should (seq-some (lambda (text) (and text (equal digest (library-moves--digest "" (list (cons "" text)))))) (plist-get user :seen))))))))

(defun library-moves--owner (path)
  "The name of the source that has PATH: Sub, if it is one, or its disk's."
  (let ((name (file-relative-name path library-moves--root)))
    (if (and (assoc "Sub" library-sources) (string-prefix-p "S/sub/" name)) "Sub" (substring name 0 1))))

(defun library-moves--calm-scan ()
  "Read all that waits and scan with nothing in between: all is then as it should."
  (while (or library-moves--jobs library-moves--timers) (library-moves--turn) (library-moves--read) (library-moves--check))
  (let* ((library-moves--calm t) (seen (library-moves--snapshot))
         (due (mapcar (lambda (user) (let* ((path (plist-get (cdr user) :path)) (to (library-moves--rule path seen)))
                                (if (and to (library-moves--open-p path to seen)) to path)))
                      library-moves--users)))
    (library-moves--scan)
    (should (equal (mapcar (lambda (user) (plist-get (cdr user) :path)) library-moves--users) due))
    ;; Each file is one item, and one that nobody used is there or out of sight,
    ;; as when its source is not set up: then it stays.
    (let ((items (library--select "SELECT path, source, digest FROM items")))
      (pcase-dolist (`(,path . ,_) (car seen)) (should (equal (cadr (assoc path items)) (library-moves--owner path))))
      (pcase-dolist (`(,path ,source ,digest) items)
        (should (or digest (assoc path (car seen)) (not (member source (nth 2 seen))))))
      (pcase-dolist (`(,path ,source ,_) (cadr seen))
        (unless (assoc source library-sources) (should (assoc path items)))))))

(defun library-moves--sequence (seed)
  "Do what SEED says; the error it ended in, or nil."
  (random (format "library %d" seed))
  (library-moves--with
   (condition-case err
       (progn
         (dotimes (_ 5) (library-moves--file))
         (library-moves--calm-scan)
         (dotimes (_ 24) (library-moves--happen '(file file move move user user read read read late sources other scan scan scan)))
         (library-moves--calm-scan)
         nil)
     (error (list :seed seed :error err :log (reverse library-moves--log) :users library-moves--users
                  :sources (mapcar #'car library-sources) :seen library-moves--seen)))))

(ert-deftest library-moves-no-id-to-another-file ()
  "However files, sources, scans and reads come together."
  (let ((one (getenv "LIBRARY_SEED")))
    (dolist (seed (if one (list (string-to-number one))
                    (number-sequence 1 (string-to-number (or (getenv "LIBRARY_SEQUENCES") "300")))))
      (should-not (library-moves--sequence seed)))))

(provide 'library-moves-tests)
;;; library-moves-tests.el ends here
