;;; romacs-link-read.el --- Choose a link for insertion  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; A single completion table for stored links, catalog searches and pickers.

;;; Code:

(require 'ol)
(require 'romacs-link)
(require 'romacs-icons-roles)
(require 'romacs-ui-card)
(require 'romacs-truncate)
(require 'url-parse)

(defvar romacs-complete-preselect)
(defvar romacs-complete-loading)
(declare-function romacs-complete-refresh "romacs-complete" (minibuffer))

(defconst romacs-link-read--names
  '(("library" "Library" library) ("id" "Note" scratch)
    ("file" "File" default) ("http" nil web) ("https" nil web)
    ("mailto" nil mail) ("mail" nil mail) ("agent" nil chat)
    ("gnosis-lecture" nil document) ("gnosis-model" nil image)
    ("shortdoc" nil help))
  "Display names and icon roles for link types.")

(defun romacs-link-read--prefixes ()
  "All prefixes that can be typed, including abbreviations."
  (delete-dups (append (mapcar #'car org-link-abbrev-alist-local)
                       (mapcar #'car org-link-abbrev-alist) (org-link-types))))

(defun romacs-link-read--pickers (types)
  "The TYPES with real pickers, everyday destinations first."
  (let ((pick (seq-filter (lambda (type) (functionp (org-link-get-parameter type :complete))) types))
        (first '("library" "id" "file")) (last '("shortdoc" "help" "elisp" "info")))
    (append (seq-intersection first pick #'equal)
            (sort (seq-difference pick (append first last) #'equal) #'string<)
            (seq-intersection last pick #'equal))))

(defun romacs-link-read--stored-title (entry type path)
  "Title for stored ENTRY, looking up TYPE's PATH only in local catalogs."
  (or (org-string-nw-p (cadr entry))
      (when-let* (((member type '("library" "id")))
                  (title (romacs-link-operation type :title)))
        (ignore-errors (org-string-nw-p (funcall title path))))))

(defun romacs-link-read--path-p (input directory)
  "Whether INPUT looks like a path or names a file in local DIRECTORY.
Leave DIRECTORY nil to skip file existence checks."
  (setq input (substring input 0 (string-search "::" input)))
  (or (file-name-absolute-p input) (string-prefix-p "./" input) (string-prefix-p "../" input)
      (and (string-search "/" input) (not (string-match-p "[[:space:]]" input)))
      (and directory (string-search "." input) (not (file-remote-p directory))
           (file-regular-p (expand-file-name input directory)))))

(defun romacs-link-read--literal-p (input types &optional directory)
  "Is INPUT a path in DIRECTORY, an internal target or a prefix in TYPES?"
  (or (string-prefix-p "#" input) (string-prefix-p "*" input)
      (when-let* ((colon (string-search ":" input))
                (prefix (substring input 0 colon)))
          (or (member prefix types) (assoc (downcase prefix) org-link-parameters)))
      (romacs-link-read--path-p input directory)))

(defun romacs-link-read-file-name (link)
  "Initial editable description for a local file LINK, without its search."
  (when-let* ((path (or (romacs-link-path "file" link)
                        (and (not (romacs-link-split link))
                             (not (string-prefix-p "#" link)) (not (string-prefix-p "*" link))
                             (romacs-link-read--path-p link default-directory) link)))
              ((not (string-prefix-p "//" path))) ((not (file-remote-p path))))
    (file-name-nondirectory (directory-file-name (substring path 0 (string-search "::" path))))))

(defun romacs-link-read--label (name rows &optional kinds)
  "Make NAME unique among ROWS and KINDS."
  (let ((label name) (n 1))
    (while (or (assoc label rows) (assoc label kinds))
      (setq label (format "%s (%d)" name (cl-incf n))))
    label))

(defun romacs-link-read--origin (type path link)
  "The origin shown next to a stored LINK with TYPE and PATH."
  (pcase type
    ("id" "Note")
    ("file" (file-name-nondirectory (directory-file-name path)))
    (_ (when-let* (((string-match-p "://" link)) (host (url-host (url-generic-parse-url link))))
         ;; The parser splits at the first @, even in an email username.
         (car (last (split-string host "@")))))))

(defun romacs-link-read--static (types)
  "Stored links and pickers in TYPES as (LABEL GROUP ICON TARGET ORIGIN) rows.
A stored TARGET is a pair of link and title, a type is a string."
  (let (stored kinds)
    (cl-labels ((row (name type group target &optional origin)
                  (list (romacs-link-read--label name stored kinds) group
                        (or (caddr (assoc type romacs-link-read--names)) 'text) target origin)))
      (dolist (type (romacs-link-read--pickers types))
        (let ((name (or (cadr (assoc type romacs-link-read--names)) (capitalize type))))
          (push (row name type "Link to" type) kinds)))
      (dolist (entry org-stored-links)
        (pcase-let* ((link (car entry)) (parts (romacs-link-split link))
                     (type (car parts)) (title (romacs-link-read--stored-title entry type (cdr parts)))
                     (name (string-clean-whitespace (substring-no-properties (or title link)))))
          ;; A typed literal and the chosen label must have distinct answers.
          (when (romacs-link-read--literal-p name types default-directory) (setq name (concat name " (stored)")))
          (push (row name type "Stored" (cons link (and title (string-trim title)))
                     (romacs-link-read--origin type (cdr parts) link)) stored)))
      (nconc (nreverse stored) (nreverse kinds)))))

(cl-defstruct romacs-link-page
  "One complete answer, replaced as a unit at the next key or refresh."
  input rows kinds default pending create failed)

(cl-defstruct (romacs-link-read--reader (:conc-name romacs-link-read--))
  types directory base page timer unseen accepted
  (warmers (delq nil (mapcar (lambda (entry) (plist-get (cdr entry) :find)) romacs-link-types)))
  (cache (make-hash-table)) (labels (make-hash-table :test #'equal)) errors)

(defun romacs-link-read--input (reader)
  "Input of the last complete page of READER."
  (when-let* ((page (romacs-link-read--page reader))) (romacs-link-page-input page)))

(defun romacs-link-read--rows (reader)
  "Rows of the last complete page of READER."
  (if-let* ((page (romacs-link-read--page reader))) (romacs-link-page-rows page)
    (romacs-link-read--base reader)))

(defun romacs-link-read--next (reader)
  "Pending sources of READER."
  (when-let* ((page (romacs-link-read--page reader))) (romacs-link-page-pending page)))

(defun romacs-link-read--highlight (name input)
  "Mark matching words of INPUT without changing the label NAME."
  (let ((text (copy-sequence name)))
    (dolist (word (split-string input))
      (when-let* ((span (romacs-search-folded (romacs-search-fold word) text)))
        (add-face-text-property (car span) (cdr span) 'completions-common-part nil text)))
    text))

(declare-function romacs-complete-preview-file "romacs-complete-preview" (name width lines deliver))
(autoload 'library-ui-pick-preview-link "library-ui-pick")

(defvar gnosis-nodes-dir)
(declare-function gnosis-get "gnosis-db")

(defun romacs-link-read--note-file (id)
  "Use the open index only.  Following ID can refresh it on acceptance."
  (when-let* ((dir (bound-and-true-p gnosis-nodes-dir))
              ((bound-and-true-p gnosis-db))
              (file (gnosis-get 'file 'nodes `(= id ,id))))
    (expand-file-name file dir)))

(defun romacs-link-read--preview (reader name width lines deliver)
  "Show the destination of NAME in READER without following the link."
  (pcase-let* ((`(,_ ,group ,icon ,target ,origin . ,_) (assoc name (romacs-link-read--rows reader)))
               (link (car-safe target))
               (id (and (stringp link) (romacs-link-path "id" link)))
               (item (and (stringp link) (romacs-link-path "library" link)))
               (file (and (stringp link) (if id (romacs-link-read--note-file id) (romacs-link-path "file" link)))))
    (cond
     (item (library-ui-pick-preview-link item width lines deliver))
     (file (romacs-complete-preview-file (substring file 0 (string-search "::" file)) width lines deliver))
     (t (funcall deliver
                 (romacs-mask-url-passwords
                  (concat (romacs-icons-cell (if (stringp icon) icon (and icon (romacs-icon icon))) 'completion)
                          (propertize name 'face 'romacs-popup-title) "  "
                          (propertize (or origin group "") 'face 'romacs-complete-note)
                          (when (stringp link) (concat "\n\n" link)))))))))

(defun romacs-link-read--table (reader)
  "Complete the current page of READER with group headings and origins."
  (lambda (string predicate action)
    (if (eq action 'metadata)
        `(metadata
          (category . romacs-link)
          (romacs-complete-preview-item . ,(lambda (name) (nth 3 (assoc name (romacs-link-read--rows reader)))))
          (romacs-complete-preview . ,(apply-partially #'romacs-link-read--preview reader))
          (display-sort-function . identity)
          (group-function . ,(lambda (name transform)
                               (if transform
                                   (romacs-link-read--highlight name (or (romacs-link-read--input reader) ""))
                                 (cadr (assoc name (romacs-link-read--rows reader))))))
          (affixation-function . ,(lambda (names)
                                    (when (romacs-link-read--unseen reader)
                                      (setf (romacs-link-read--unseen reader)
                                            (seq-remove (lambda (row) (member (car row) names))
                                                        (romacs-link-read--unseen reader))))
                                    (mapcar (lambda (name) (romacs-link-read--line reader name)) names))))
      (complete-with-action action (romacs-link-read--rows reader) string predicate))))

(defun romacs-link-read--line (reader name)
  "Affix the icon and source of NAME in READER."
  (let* ((row (assoc name (romacs-link-read--rows reader)))
         (icon (nth 2 row)) (note (nth 4 row)))
    (list name (romacs-icons-cell (if (stringp icon) icon (romacs-icon icon 'romacs-ui-accent)) 'completion)
          (if note (romacs-ui-at-right (propertize note 'face 'completions-annotations) 1 2)
            ""))))

(defun romacs-link-read--found (reader page group result late)
  "Append new targets from GROUP's RESULT to PAGE in READER.
A LATE label must not equal the field, which completion promotes."
  (let* ((rows (romacs-link-page-rows page))
         (used (append rows (romacs-link-page-kinds page)))
         (seen (make-hash-table :test #'equal))
         ;; Completion collects equal group names together.  After an exact
         ;; hit promoted its group, keep later hits below the other groups.
         (heading (if (and late (member group (mapcar #'cadr rows))
                           (not (equal group (cadr (car (last rows))))))
                      (concat "More from " group) group))
         (hits (plist-get result :rows))
         (counts (make-hash-table :test #'equal)) added)
    (dolist (link (gethash 'gone (romacs-link-read--cache reader))) (puthash link t seen))
    (dolist (row rows)
      (let ((target (nth 3 row)))
        (when (and (consp target) (stringp (car target))) (puthash (car target) t seen))))
    (dolist (hit hits) (cl-incf (gethash (cadr hit) counts 0)))
    (pcase-dolist (`(,link ,title ,note ,icon . ,aliases) hits)
      (unless (gethash link seen)
        (let* ((name (string-clean-whitespace (substring-no-properties title)))
               (qualify (or (assoc name used) (> (gethash title counts) 1)
                            (and late (equal name (romacs-link-page-input page)))
                            (romacs-link-read--literal-p name (romacs-link-read--types reader)
                                                        (romacs-link-read--directory reader))))
               (base (if qualify (concat name " — " (or note group)) name))
               (label (romacs-link-read--label base used added)))
          (puthash link t seen)
          (push (list label heading icon (cons link title) (unless qualify note)
                      (plist-get result :accept) (car aliases)) added))))
    (when-let* ((more (plist-get result :more)))
      (push (list (romacs-link-read--label (concat "More in " group "…") used added)
                  heading (propertize "›" 'face 'romacs-ui-accent) more) added))
    (setf (romacs-link-page-rows page) (append rows (nreverse added)))))

(defun romacs-link-read--ask (reader page source &optional resume)
  "Add SOURCE's first answer or RESUME its next stretch on a private PAGE."
  (let ((group (plist-get source :group)))
    (condition-case err
        (let ((result (if resume (funcall resume)
                        (funcall (plist-get source :find) (romacs-link-page-input page)
                                 (plist-get source :limit) (romacs-link-read--cache reader)))))
          (romacs-link-read--found reader page group result resume)
          (when (plist-get result :create) (setf (romacs-link-page-create page) (plist-get source :create)))
          (when-let* ((next (plist-get result :next)))
            (push (cons source next) (romacs-link-page-pending page))))
      (error
       (setf (romacs-link-page-failed page) t)
       (unless (member group (romacs-link-read--errors reader))
         (push group (romacs-link-read--errors reader))
         (message "%s: %s" group (error-message-string err)))))))

(defun romacs-link-read--exact (rows words)
  "First target in ROWS with label WORDS or a matching whole folded title."
  (let ((key (romacs-search-fold words)))
    (seq-find (lambda (row)
                (let ((target (nth 3 row)))
                  (or (equal words (car row))
                      (and (consp target) (stringp (cdr target))
                           (or (equal key (romacs-search-fold (cdr target)))
                               (and (nth 6 row) (equal key (romacs-search-fold (nth 6 row))))))))) rows)))

(defun romacs-link-read--finish (page &optional late)
  "Choose the default once.  Add closing actions only when PAGE is complete."
  (let* ((words (romacs-link-page-input page))
         (rows (romacs-link-page-rows page))
         (kinds (romacs-link-page-kinds page))
         (kind (assoc-string words kinds t))
         (exact (romacs-link-read--exact rows words))
         (ready (not (romacs-link-page-pending page)))
         (create (romacs-link-page-create page))
         (new (and ready create (not kind) (not exact)
                   (list (romacs-link-read--label (format "Create note “%s”" words) rows kinds)
                         "Link to" (propertize "+" 'face 'romacs-ui-accent)
                         (lambda () (funcall create words))))))
    (unless late
      (when exact (setq rows (cons exact (delq exact rows))))
      (when kind
        (setq rows (cons kind rows))
        (setf (romacs-link-page-kinds page) (remove kind kinds))
        (setf (romacs-link-page-create page) nil))
      (setf (romacs-link-page-default page) (or kind exact (car rows))))
    (when ready
      (setq kinds (romacs-link-page-kinds page))
      (unless (romacs-link-page-default page)
        (setf (romacs-link-page-default page) (or (car rows) (car kinds) (unless (romacs-link-page-failed page) new))))
      (setq rows (append rows (and new (list new)) kinds)))
    (setf (romacs-link-page-rows page) rows)
    page))

(defun romacs-link-read--start (reader input literal)
  "Build a whole first page for INPUT in READER.  LITERAL skips catalogs."
  (let* ((key (romacs-search-fold input)) (empty (string-empty-p input))
         (saved (gethash input (romacs-link-read--labels reader)))
         (address (string-match-p "[/.:]" input))
         (page (make-romacs-link-page :input input))
         stored kinds)
    (cond
     ((functionp (nth 3 saved)) (setf (romacs-link-page-rows page) (list saved)))
     ((or empty (not (string-empty-p key)))
      (dolist (row (romacs-link-read--base reader))
        (let ((target (nth 3 row)) (match (string-search key (romacs-search-fold (car row)))))
          (if (stringp target) (when match (push row kinds))
            (when (or match (and (nth 4 row) (string-search key (romacs-search-fold (nth 4 row))))
                      (and address (string-search key (romacs-search-fold (car target)))))
              (push row stored)))))
      (setq stored (cl-remove-duplicates (nreverse stored) :key (lambda (r) (car (nth 3 r))) :test #'equal :from-end t))
      (when-let* ((exact (and (not empty) (romacs-link-read--exact stored input))))
        (setq stored (cons exact (delq exact stored))))
      ;; Kinds are promoted by --finish.  A remembered target leads the
      ;; normal results, even if its qualified label would find no title.
      (when (consp (nth 3 saved)) (setq stored (cons saved (delq saved stored))))
      (setf (romacs-link-page-rows page) stored
            (romacs-link-page-kinds page) (nreverse kinds))
      (unless (or literal empty)
        (dolist (entry romacs-link-types)
          (when (plist-get (cdr entry) :find) (romacs-link-read--ask reader page (cdr entry)))))))
    (romacs-link-read--finish page)))

(defun romacs-link-read--cancel (reader)
  "Cancel pending work for READER."
  (when-let* ((timer (romacs-link-read--timer reader)))
    (cancel-timer timer)
    (setf (romacs-link-read--timer reader) nil)))

(defun romacs-link-read--warm (reader)
  "Prepare one source after paint.  Retry errors at first use."
  (ignore-errors
    (funcall (pop (romacs-link-read--warmers reader)) nil 0 (romacs-link-read--cache reader))))

(defun romacs-link-read--refresh (buffer)
  "Request a fresh layout in BUFFER when the panel is installed."
  (when (fboundp 'romacs-complete-refresh) (romacs-complete-refresh buffer)))

(defun romacs-link-read--resume (reader buffer)
  "Prepare one more stretch and publish it if BUFFER still wants this page."
  (let* ((old (romacs-link-read--page reader))
         (page (copy-romacs-link-page old))
         (work (pop (romacs-link-page-pending page))))
    (romacs-link-read--ask reader page (car work) (cdr work))
    (romacs-link-read--finish page t)
    (when (and (eq old (romacs-link-read--page reader))
               (equal (romacs-link-page-input page) (string-trim (minibuffer-contents-no-properties)))
               (not (input-pending-p)))
      (setf (romacs-link-read--page reader) page)
      (when (or (not (romacs-link-page-pending page))
                (not (equal (romacs-link-page-rows page) (romacs-link-page-rows old))))
        (when (bound-and-true-p romacs-complete-mode)
          (setf (romacs-link-read--unseen reader)
                (append (romacs-link-read--unseen reader)
                        (nthcdr (length (romacs-link-page-rows old)) (romacs-link-page-rows page)))))
        (romacs-link-read--refresh buffer)))))

(defun romacs-link-read--tick (reader buffer)
  "Do at most one unit of work in READER's BUFFER while it is active."
  (setf (romacs-link-read--timer reader) nil)
  (when-let* ((window (active-minibuffer-window)) ((buffer-live-p buffer)))
    (if (eq buffer (window-buffer window))
        (with-current-buffer buffer
          (when (equal (romacs-link-read--input reader) (string-trim (minibuffer-contents-no-properties)))
            (let ((search (romacs-link-read--next reader)))
              (unless (input-pending-p)
                (if search (romacs-link-read--resume reader buffer)
                  (romacs-link-read--warm reader)))
              ;; After a search finishes, wait for idle before warming again.
              (romacs-link-read--schedule reader (or (not search) (romacs-link-read--next reader))))))
      ;; A nested quit or error need not run the outer post-command hook.
      (with-current-buffer (window-buffer window)
        (add-hook 'minibuffer-exit-hook
                  (lambda ()
                    (when (buffer-live-p buffer)
                      (with-current-buffer buffer (romacs-link-read--schedule reader t))))
                  nil t)))))

(defun romacs-link-read--schedule (reader &optional again)
  "Wait for idle once, then leave a real delay between stretches of READER."
  (let ((search (romacs-link-read--next reader)))
    (when (and (not (romacs-link-read--timer reader))
               (or search (and (minibufferp) (romacs-link-read--warmers reader))))
      (setf (romacs-link-read--timer reader)
            (funcall (if again #'run-at-time #'run-with-idle-timer)
                     (if (or search again) 0.006 0.06) nil #'romacs-link-read--tick reader (current-buffer))))))

(defun romacs-link-read--matches (reader input)
  "Serve the last complete page of READER until a new page for INPUT is ready."
  (let* ((input (string-trim input))
         (literal (and (not (gethash input (romacs-link-read--labels reader)))
                       (romacs-link-read--literal-p input (romacs-link-read--types reader)
                                                    (romacs-link-read--directory reader)))))
    (unless (equal input (romacs-link-read--input reader))
      (let ((page (romacs-link-read--start reader input literal)))
        (romacs-link-read--cancel reader)
        (setf (romacs-link-read--page reader) page (romacs-link-read--unseen reader) nil)))
    (let ((first (romacs-link-page-default (romacs-link-read--page reader)))
          (rows (romacs-link-read--rows reader)))
      (setq-local romacs-complete-loading (and (romacs-link-read--next reader) t)
                  romacs-complete-preselect (if (or literal (not first)) 'prompt 'first)
                  minibuffer-default (unless literal (car first)))
      (romacs-link-read--schedule reader)
      (dolist (row rows)
        (puthash (car row) row (romacs-link-read--labels reader)))
      (mapcar #'car rows))))

(defun romacs-link-read--reject (reader reason &optional missing)
  "Restore the input and say REASON.  Only discard a known MISSING target."
  (delete-minibuffer-contents)
  (insert (romacs-link-read--input reader))
  (when missing
    (push (car (nth 3 missing)) (gethash 'gone (romacs-link-read--cache reader)))
    (remhash (car missing) (romacs-link-read--labels reader))
    (romacs-link-read--cancel reader)
    (setf (romacs-link-read--page reader) nil))
  (romacs-link-read--refresh (current-buffer))
  (user-error "%s" reason))

(defun romacs-link-read--validate (reader choice)
  "Check CHOICE while READER can still keep the user in the list."
  (let* ((row (assoc (string-trim choice) (romacs-link-read--rows reader)))
         (accept (nth 5 row)))
    (cond
     ((or (memq row (romacs-link-read--unseen reader))
          (and (not row) (romacs-link-read--next reader)))
      (romacs-link-read--reject reader "Still searching…"))
     (accept
      (let ((current (condition-case err (funcall accept (car (nth 3 row)))
                       (error (romacs-link-read--reject reader (error-message-string err))))))
        (unless current (romacs-link-read--reject reader (format "%s is gone" choice) row))
        (setf (romacs-link-read--accepted reader) current)))
     (t t))))

(defun romacs-link-read--target (input rows types)
  "Resolve INPUT from ROWS, a colon prefix in TYPES, or a literal link."
  (let* ((input (string-trim input)) (target (nth 3 (assoc input rows)))
         (type (or target (and (string-suffix-p ":" input) (car (member-ignore-case (substring input 0 -1) types))))))
    (cond
     ((functionp target) (funcall target))
     ((consp target) target)
     ((not type) (cons input nil))
     (t
      (let* ((complete (org-link-get-parameter type :complete))
             (pick (and complete (eq complete (org-link-get-parameter type :romacs-picker))
                        (romacs-link-operation type :pick))))
        (cond (pick (save-window-excursion (funcall pick)))
              ((functionp complete) (cons (save-window-excursion (funcall complete)) nil))
              (t (cons (read-string "Link: " (concat type ":")) nil))))))))

(defun romacs-link-read ()
  "Read (LINK . TITLE) for insertion.  A nil title invites a description.
Paths, known prefixes and URLs with known schemes select the prompt.
Stored titles and origins are searchable.  A slash, dot or colon in the
input includes the full address in the search."
  (let* ((types (romacs-link-read--prefixes))
         (base (romacs-link-read--static types))
         (reader (make-romacs-link-read--reader :types types :directory default-directory :base base))
         (org-link--history (append (mapcar #'car org-stored-links) org-link--insert-history))
         (matches (lambda (input _table _pred _point) (romacs-link-read--matches reader input)))
         (minibuffer-local-must-match-map
          (make-composed-keymap (define-keymap "SPC" #'self-insert-command "?" #'self-insert-command)
                                minibuffer-local-must-match-map))
         (choice
          (unwind-protect
              (minibuffer-with-setup-hook
                  (lambda ()
                    (setq-local completion-styles-alist (cons (list 'romacs-link #'ignore matches) completion-styles-alist)
                                completion-styles '(romacs-link)))
                (org-completing-read "Insert link: " (romacs-link-read--table reader)
                                     nil (lambda (text) (romacs-link-read--validate reader text))
                                     nil 'org-link--history (and org-stored-links (caar base))))
            (romacs-link-read--cancel reader))))
    (unless (org-string-nw-p choice) (user-error "No link selected"))
    (let ((answer (or (romacs-link-read--accepted reader)
                      (romacs-link-read--target choice (romacs-link-read--rows reader) types))))
      (unless (org-string-nw-p (car answer)) (user-error "No link selected"))
      answer)))

(provide 'romacs-link-read)
;;; romacs-link-read.el ends here
