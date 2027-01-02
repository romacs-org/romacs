;;; romacs-lint-modules-graph.el --- Module boundaries of Romacs's own Lisp  -*- lexical-binding: t -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Romacs's Lisp keeps one obarray, so a module's boundary is a rule this
;; file holds statically, from what the tree already says: lisp/bundled.json's
;; library lists, each file's `provide's and `require's, and the
;; names its defining forms give.  No file declares anything for it.
;;
;;   error    a `require' that closes a cycle among Romacs's own files,
;;            given in each file of the cycle.
;;   warning  a `--' name another subsystem owns; a name a higher layer
;;            owns, one that requires this file directly or not, given in
;;            the lower file and in each higher one whose names it reads;
;;            a private variable of another file that a form writes.
;;
;; A file owns the names it defines in its namespaces: `romacs-', and for
;; explicitly listed files the first word of the file name (`lean-',
;; `documents-'), so a Romacs file that redefines a function of GNU's owns
;; nothing of GNU's.  A `defvar' with no value and a `declare-function'
;; define nothing: they name what another file owns.  A subsystem is the
;; first directory under lisp/, `lisp' for one directly there.
;; The edges of the require graph are the requires a file runs as it
;; loads: a `require' inside a function is a reach, not an edge.
;;
;; `romacs-lint' gives `romacs-lint-modules-findings' for each own file,
;; whose text holds no line number, so a finding the base also gives is
;; the same one (tools/romacs-lint).

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(let ((file (and load-file-name (expand-file-name "romacs-lint-modules.el" (file-name-directory load-file-name)))))
  (require 'romacs-lint-modules (and file (file-exists-p file) file)))
(let ((file (and load-file-name (expand-file-name "romacs-lint-writes.el" (file-name-directory load-file-name)))))
  (require 'romacs-lint-writes (and file (file-exists-p file) file)))

;;;; The index of the tree

(cl-defstruct (romacs-lint-modules--node (:constructor romacs-lint-modules--make-node) (:copier nil))
  "One own file of the tree: its PATH from the root, its SUBSYSTEM, what each
top-level form READS as (LINE NAME . READ), the features it PROVIDES, the
\(LINE . FEATURE)s it REQUIRES as it loads and the names it OWNS.  NAME is
what the form defines, or nil, and READ the names in it that another file
could own.  A form that reads none is left out, and READS is a function until
`romacs-lint-modules--reading' asks.  HASH is of the text a node written down
was read from.  CLAIMS lists the operations it declares."
  path subsystem reads provides requires owns hash claims)

(cl-defstruct (romacs-lint-modules--index (:constructor romacs-lint-modules--make-index) (:copier nil))
  "The own files of a tree: NODES by path, the path that PROVIDES each
feature, the paths that OWN each name, and the paths that require each
path as they load (REQUIRED-BY)."
  (nodes (make-hash-table :test #'equal))
  (provides (make-hash-table :test #'eq))
  (owners (make-hash-table :test #'eq))
  (required-by (make-hash-table :test #'equal)))

(defun romacs-lint-modules--prefixes (layout)
  "What a name some own file by LAYOUT owns starts with, up to the first `-'."
  (let ((prefixes (make-hash-table :test #'equal)))
    (puthash "romacs" t prefixes)
    (dolist (path (append (alist-get 'runtime layout) (alist-get 'owned layout)) prefixes)
      (dolist (namespace (romacs-lint-modules--namespaces path layout))
        (puthash namespace t prefixes)))))

(defun romacs-lint-modules--prefixed-p (name prefixes)
  "Whether the first word of NAME is one of PREFIXES, which keeps the answer."
  (eq 'yes (with-memoization (gethash name prefixes)
             (let* ((text (symbol-name name)) (end (string-search "-" text)))
               (if (and end (gethash (substring text 0 end) prefixes)) 'yes 'no)))))

(defun romacs-lint-modules--reads (forms defines prefixes)
  "What each of FORMS, (LINE . FORM), reads, as a node has it.
A name of the table DEFINES is the file's own, and one whose first word is
none of PREFIXES no file's."
  (cl-loop for (line . form) in forms
           for names = (cl-remove-if-not
                        (lambda (name)
                          (and (romacs-lint-modules--prefixed-p name prefixes)
                               (not (gethash name defines))))
                        (romacs-lint-modules--mentions form))
           when names collect (cons line (cons (romacs-lint-modules--form-name form) names))))

(defun romacs-lint-modules--node-of (path forms layout prefixes)
  "The node of PATH from its FORMS, LAYOUT and PREFIXES.
Inherited files contribute only operation claims, never module edges."
  (let ((claims (romacs-lint-modules-check-operations (romacs-lint-modules-flatten forms))))
    (if (romacs-lint-modules--own-p path layout)
        (romacs-lint-modules--own-node path forms layout prefixes claims)
      (romacs-lint-modules--make-node :path path :claims claims))))

(defun romacs-lint-modules--own-node (path forms layout prefixes claims)
  "Index PATH's FORMS under LAYOUT with PREFIXES and operation CLAIMS."
  (let ((namespaces (romacs-lint-modules--namespaces path layout))
        (defines (make-hash-table :test #'eq)) names)
    (pcase-dolist (`(,_ . ,form) forms)
      (dolist (name (romacs-lint-modules--defined form))
        (unless (gethash name defines) (puthash name t defines) (push name names))))
    (romacs-lint-modules--make-node
     :path path :subsystem (romacs-lint-modules--subsystem path)
     :claims claims
     :reads (lambda () (romacs-lint-modules--reads forms defines prefixes))
     :provides (mapcan (lambda (entry) (romacs-lint-modules--features 'provide (cdr entry))) forms)
     :requires (mapcan (lambda (entry)
                         (mapcar (lambda (feature) (cons (car entry) feature))
                                 (romacs-lint-modules--features 'require (cdr entry))))
                       forms)
     :owns (cl-remove-if-not (lambda (name) (romacs-lint-modules--owns-p name namespaces)) (nreverse names)))))

(defun romacs-lint-modules--reading (node)
  "What NODE's forms read, worked out when first asked: few nodes are."
  (let ((reads (romacs-lint-modules--node-reads node)))
    (if (functionp reads) (setf (romacs-lint-modules--node-reads node) (funcall reads)) reads)))

(defun romacs-lint-modules--tree (root layout)
  "The tree's own Lisp files by LAYOUT and possible operations, from ROOT."
  (let ((packages (expand-file-name (concat "lisp/" (alist-get 'packages layout)) root)))
    (cl-loop for file in (directory-files-recursively
                          (expand-file-name "lisp" root) "\\.el\\'" nil
                          (lambda (directory) (not (file-equal-p directory packages))))
             for relative = (file-relative-name file root)
             when (or (romacs-lint-modules--own-p relative layout)
                      (with-temp-buffer
                        (set-buffer-multibyte nil)
                        (insert-file-contents-literally file)
                        (re-search-forward "([ \t\r\n]*operation[ \t\r\n)]" nil t)))
             collect relative)))

(defun romacs-lint-modules--edges (index path)
  "The (LINE . TARGET) of each own file TARGET that PATH requires as it
loads, by INDEX: a feature no own file provides is no edge.  PATH itself
is one when it requires a feature it provides, a cycle of one."
  (cl-loop for (line . feature) in (romacs-lint-modules--node-requires
                                    (gethash path (romacs-lint-modules--index-nodes index)))
           for target = (gethash feature (romacs-lint-modules--index-provides index))
           when target collect (cons line target)))

(defun romacs-lint-modules--tree-nodes (root layout)
  "The nodes of the tree at ROOT's own files by LAYOUT, read from them."
  (let ((prefixes (romacs-lint-modules--prefixes layout)))
    (mapcar (lambda (path)
              (romacs-lint-modules--node-of
               path (romacs-lint-modules--file-forms (expand-file-name path root)) layout prefixes))
            (romacs-lint-modules--tree root layout))))

(defun romacs-lint-modules--index (path forms root layout)
  "The own Lisp of the tree at ROOT by LAYOUT, PATH's file read as FORMS."
  (let ((index (romacs-lint-modules--make-index))
        (own (romacs-lint-modules--node-of path forms layout (romacs-lint-modules--prefixes layout)))
        (nodes (or (and romacs-lint-modules-nodes-file
                        (romacs-lint-modules--read-nodes romacs-lint-modules-nodes-file
                                                         (romacs-lint-modules--nodes-key root) root))
                   (romacs-lint-modules--tree-nodes root layout))))
    (dolist (node (cons own (cl-remove path nodes :key #'romacs-lint-modules--node-path :test #'equal)))
      (let ((each (romacs-lint-modules--node-path node)))
        (puthash each node (romacs-lint-modules--index-nodes index))
        (dolist (feature (romacs-lint-modules--node-provides node))
          (puthash feature each (romacs-lint-modules--index-provides index)))
        (dolist (name (romacs-lint-modules--node-owns node))
          (cl-pushnew each (gethash name (romacs-lint-modules--index-owners index)) :test #'equal))))
    (maphash (lambda (each _node)
               (pcase-dolist (`(,_ . ,target) (romacs-lint-modules--edges index each))
                 (cl-pushnew each (gethash target (romacs-lint-modules--index-required-by index)) :test #'equal)))
             (romacs-lint-modules--index-nodes index))
    index))

;;;; The index as data

;; Reading the tree is most of what linting one file costs, and a run lints
;; each file in a machine of its own.  So one machine writes the nodes down for
;; all of them.  It takes the node of a file whose text is unchanged from what
;; an earlier run wrote, of this tree or another.

(defvar romacs-lint-modules-nodes-file nil
  "A file `romacs-lint-modules-write-nodes' wrote of the tree as it is now, or nil.")

(defvar romacs-lint-modules--directory
  (file-name-directory (or load-file-name (locate-library "romacs-lint-modules-graph") default-directory))
  "Where the code that makes nodes is, even once a base's copy of it is loaded.")

(defun romacs-lint-modules--hash (file)
  "A hash of FILE's text."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (secure-hash 'sha256 (current-buffer))))

(defun romacs-lint-modules--host ()
  "What tells this machine's executable, whose reader the forms come from, from
one built since: what the world store knows an executable it has hashed by."
  (let ((file (file-attributes (file-truename (expand-file-name invocation-name invocation-directory)))))
    (list (file-attribute-device-number file) (file-attribute-inode-number file) (file-attribute-size file)
          (file-attribute-modification-time file) (file-attribute-status-change-time file))))

(defun romacs-lint-modules--nodes-key (root)
  "What a node depends on but its file: the machine that made it, the code it
ran and the layout of the tree at ROOT."
  (cons (romacs-lint-modules--host)
        (mapcar #'romacs-lint-modules--hash
                (append (list (expand-file-name "lisp/bundled.json" root) (locate-library "operation"))
                        (mapcar (lambda (name) (expand-file-name name romacs-lint-modules--directory))
                                '("romacs-lint-read.el" "romacs-lint-modules.el" "romacs-lint-modules-graph.el"))))))

(defun romacs-lint-modules--true-root (root)
  "ROOT under the one name every run gives it."
  (file-name-as-directory (file-truename root)))

(defun romacs-lint-modules--read-nodes (file key &optional root)
  "The nodes in FILE, or nil when it has none made under KEY.
With ROOT, only those of the tree there."
  (condition-case err
      (pcase-let ((`(,made ,tree . ,nodes)
                   (with-temp-buffer (insert-file-contents file) (read (current-buffer)))))
        (and (equal made key) (or (null root) (equal tree (romacs-lint-modules--true-root root)))
             (or (and (proper-list-p nodes) (cl-every #'romacs-lint-modules--node-p nodes))
                 (error "Something else is in its place"))
             nodes))
    (error (message "No nodes in %s: %s" file (error-message-string err)) nil)))

(defun romacs-lint-modules-write-nodes (root file &optional earlier)
  "Write to FILE the nodes of the tree at ROOT, taking what it can from EARLIER,
a file written so before."
  (let* ((key (romacs-lint-modules--nodes-key root))
         (layout (romacs-lint-modules--layout root))
         (prefixes (romacs-lint-modules--prefixes layout))
         (had (make-hash-table :test #'equal))
         print-length print-level)
    (dolist (node (and earlier (file-exists-p earlier) (romacs-lint-modules--read-nodes earlier key)))
      (puthash (cons (romacs-lint-modules--node-path node) (romacs-lint-modules--node-hash node)) node had))
    (let ((nodes (cl-loop for path in (romacs-lint-modules--tree root layout)
                          for full = (expand-file-name path root)
                          for hash = (romacs-lint-modules--hash full)
                          collect (or (gethash (cons path hash) had)
                                      (let ((node (romacs-lint-modules--node-of
                                                   path (romacs-lint-modules--file-forms full) layout prefixes)))
                                        (romacs-lint-modules--reading node)
                                        (setf (romacs-lint-modules--node-hash node) hash)
                                        node)))))
      (with-temp-file file
        (prin1 (cons key (cons (romacs-lint-modules--true-root root) nodes)) (current-buffer))))))

(defun romacs-lint-modules-nodes-batch ()
  "Write the nodes of a tree: the command line has its root, the file to
write and an earlier one, which need not exist."
  (pcase-let ((`(,root ,file ,earlier) command-line-args-left))
    (setq command-line-args-left nil)
    (romacs-lint-modules-write-nodes (file-name-as-directory root) file earlier)))

;;;; The require graph

(defun romacs-lint-modules--search (from next)
  "What FROM reaches by NEXT, a function from a path to the paths after
it: a table from each path reached to the one before it on a shortest
way from FROM.  FROM is in it only when a way leads back to it."
  (let ((before (make-hash-table :test #'equal)) (queue (list from)) fresh)
    (while queue
      (let ((path (pop queue)))
        (dolist (target (funcall next path))
          (unless (gethash target before)
            (puthash target path before)
            (push target fresh)))
        (unless queue (setq queue (nreverse fresh) fresh nil))))
    before))

(defun romacs-lint-modules--below (index path)
  "The table `romacs-lint-modules--search' gives of the own files PATH
requires, directly or not, by INDEX."
  (romacs-lint-modules--search
   path (lambda (each) (mapcar #'cdr (romacs-lint-modules--edges index each)))))

(defun romacs-lint-modules--above (index path)
  "The table `romacs-lint-modules--search' gives of the own files that
require PATH, directly or not, by INDEX."
  (romacs-lint-modules--search
   path (lambda (each) (reverse (gethash each (romacs-lint-modules--index-required-by index))))))

(defun romacs-lint-modules--way (before from to)
  "The paths from FROM to TO, both included, by BEFORE, the table
`romacs-lint-modules--search' gave from FROM."
  (let ((way (list to)) (at to))
    (while (not (equal (setq at (gethash at before)) from))
      (push at way))
    (cons from way)))

(defun romacs-lint-modules--cycles (index path)
  "Errors (LINE error TEXT) for each `require' of PATH, by INDEX, that
closes a cycle back to it, each naming the cycle from PATH: a require
of PATH's own feature closes one directly."
  (cl-loop for (line . target) in (romacs-lint-modules--edges index path)
           for below = (romacs-lint-modules--below index target)
           when (gethash path below)
           collect (list line 'error
                         (format "requires %s, which closes a require cycle: %s; fix: move what the lower file takes from the higher one down into it or into a file both require, so the graph is a DAG"
                                 target (string-join (cons path (if (equal target path) (list path)
                                                                  (romacs-lint-modules--way below target path)))
                                                     " -> ")))))

;;;; Boundaries

(defun romacs-lint-modules--leaks (index path)
  "Each name the forms of PATH read upward, by INDEX: a name PATH does
not define whose every owner requires PATH, directly or not, while PATH
requires none of them.  Each is (LINE FORM NAME OWNERS), FORM what the form
defines."
  (let* ((node (gethash path (romacs-lint-modules--index-nodes index)))
         (above (romacs-lint-modules--above index path))
         (below (romacs-lint-modules--below index path))
         (higher (lambda (owner) (and (gethash owner above) (not (gethash owner below)))))
         leaks)
    (pcase-dolist (`(,line ,form . ,names) (romacs-lint-modules--reading node))
      (dolist (name names)
        (let ((owners (gethash name (romacs-lint-modules--index-owners index))))
          (when (and owners (cl-every higher owners))
            (push (list line form name owners) leaks)))))
    (nreverse leaks)))

(defun romacs-lint-modules--foreign-internal (index node name)
  "The owner of `--' NAME, which NODE reads, when no owner of it shares
NODE's subsystem, by INDEX; else nil."
  (let ((owners (gethash name (romacs-lint-modules--index-owners index)))
        (nodes (romacs-lint-modules--index-nodes index)))
    (and owners (string-search "--" (symbol-name name))
         (cl-notany (lambda (owner)
                      (equal (romacs-lint-modules--node-subsystem (gethash owner nodes))
                             (romacs-lint-modules--node-subsystem node)))
                    owners)
         (car owners))))

(defun romacs-lint-modules--internals (index path)
  "Each `--' name of another subsystem the forms of PATH name, by INDEX,
as (LINE FORM NAME OWNER), FORM what the form defines."
  (let ((node (gethash path (romacs-lint-modules--index-nodes index))))
    (cl-loop for (line form . names) in (romacs-lint-modules--reading node)
             nconc (cl-loop for name in names
                            for owner = (romacs-lint-modules--foreign-internal index node name)
                            when owner collect (list line form name owner)))))

(defun romacs-lint-modules--internal-findings (index internals)
  "Warnings (LINE warning TEXT) for INTERNALS, `romacs-lint-modules--internals'
of a file, by INDEX."
  (cl-loop for (line form name owner) in internals
           for subsystem = (romacs-lint-modules--node-subsystem
                            (gethash owner (romacs-lint-modules--index-nodes index)))
           collect (list line 'warning
                         (format "%sreaches `%s', internal to %s of subsystem %s; fix: give %s a public entry point (a name without `--') and call that, or move the helper down to a shared lower layer"
                                 (romacs-lint-modules--naming "in %s: " form) name owner subsystem subsystem))))

(defun romacs-lint-modules--upward (index path internals)
  "Warnings (LINE warning TEXT) for each name the forms of PATH read from
a higher layer, by INDEX, those of INTERNALS (`romacs-lint-modules--internals')
apart."
  (cl-loop for (line form name owners) in (romacs-lint-modules--leaks index path)
           unless (cl-find-if (lambda (internal) (and (eql (car internal) line) (eq (nth 2 internal) name)))
                              internals)
           collect (list line 'warning
                         (format "%snames `%s' of %s, a higher layer that requires this file; fix: move `%s' down into this file or a lower one both require, or have the higher layer pass it in (a hook, an argument, a variable it sets)"
                                 (romacs-lint-modules--naming "in %s: " form) name (string-join owners ", ") name))))

(defun romacs-lint-modules--read-from-below (index path)
  "Warnings (LINE warning TEXT) for each name PATH owns that a file it
requires, directly or not, reads, by INDEX, at the `require' of PATH the
way to that file starts with."
  (let ((below (romacs-lint-modules--below index path)) (edges (romacs-lint-modules--edges index path)))
    (cl-loop for lower being the hash-keys of below
             unless (equal lower path)
             nconc (let ((first (cadr (romacs-lint-modules--way below path lower))))
                     (cl-loop for (_line form name owners) in (romacs-lint-modules--leaks index lower)
                              when (member path owners)
                              collect (list (car (rassoc first edges)) 'warning
                                            (format "%s, which this file requires, names its `%s'%s; fix: move `%s' down into %s or a lower file both require, or pass it in from here (a hook, an argument, a variable set here)"
                                                    lower name (romacs-lint-modules--naming " (in %s)" form) name lower)))))))

;;;; One writer

(defun romacs-lint-modules--private-state-p (name)
  "Is NAME private, and no hook or function another file is to set?"
  (let ((text (symbol-name name)))
    (and (string-search "--" text) (not (string-match-p "-\\(?:hook\\|functions?\\)\\'" text)))))

(defun romacs-lint-modules--written (form)
  "The private variables top-level FORM writes, each once, in order."
  (let (names)
    (romacs-lint-writes-each
     form (lambda (name _call _changed)
            (when (romacs-lint-modules--private-state-p name) (cl-pushnew name names))))
    (nreverse names)))

(defun romacs-lint-modules--foreign-writes (index path forms)
  "Warnings (LINE warning TEXT) for each private variable that FORMS, those of
PATH as (LINE . FORM), write and that only other files own, by INDEX."
  (cl-loop for (line . form) in forms
           nconc (cl-loop for name in (romacs-lint-modules--written form)
                          for owners = (gethash name (romacs-lint-modules--index-owners index))
                          when (and owners (not (member path owners)))
                          collect (list line 'warning
                                        (format "%swrites `%s', private to %s; fix: make the change a function of %s that says what it does, and call that"
                                                (romacs-lint-modules--naming "in %s: " (romacs-lint-modules--form-name form))
                                                name (string-join owners ", ") (car owners))))))

(defun romacs-lint-modules--check-actions (index path forms)
  "Check claims and wait functions of PATH's FORMS against INDEX."
  (let* ((nodes (romacs-lint-modules--index-nodes index))
         (claims (romacs-lint-modules--node-claims (gethash path nodes))) issues)
    (when claims
      (romacs-lint-modules-check-claims
       claims (cl-loop for node being the hash-values of nodes append (romacs-lint-modules--node-claims node))
       (lambda (line rule _level _name message)
         (push (list line 'error (format "[%s] %s" rule message)) issues))
       (lambda (fn)
         (or (gethash fn (romacs-lint-modules--index-owners index))
             (seq-some (lambda (entry) (memq fn (romacs-lint-modules--defined (cdr entry)))) forms)))))
    issues))

(defun romacs-lint-modules-findings (file forms root)
  "The module-boundary findings for FILE of the tree at ROOT, whose
top-level FORMS are (LINE . FORM), each (LINE LEVEL TEXT): `require'
cycles, `--' names of another subsystem, names of a higher layer and
private variables of another file it writes (see the Commentary).
Inherited files participate only in operation checks."
  (let* ((layout (romacs-lint-modules--layout root))
         (path (romacs-lint-modules--relative file root))
         (own (romacs-lint-modules--own-p path layout)))
    (when (or own (and layout path (seq-some (lambda (entry) (romacs-lint-modules-operations (cdr entry)))
                                             (romacs-lint-modules-flatten forms))))
      (let* ((index (romacs-lint-modules--index path forms root layout))
             (actions (romacs-lint-modules--check-actions index path forms)))
        (if (not own) actions
          (let ((internals (romacs-lint-modules--internals index path)))
            (append actions (romacs-lint-modules--cycles index path)
                    (romacs-lint-modules--internal-findings index internals)
                    (romacs-lint-modules--upward index path internals)
                    (romacs-lint-modules--foreign-writes index path (romacs-lint-modules-flatten forms))
                    (delete-dups (romacs-lint-modules--read-from-below index path)))))))))

(provide 'romacs-lint-modules-graph)
;;; romacs-lint-modules-graph.el ends here
