;;; romacs-live-tests.el --- Live updates of a session's Lisp  -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Maintainer: Thanos Apollo <public@thanosapollo.org>

;;; Commentary:
;; Each test makes a build (a runtime root with build.json and a lisp/
;; tree) and a source tree, a git repository whose first commit is the
;; build's, loads the build's files, edits the source and updates the
;; session from it.  Each trap the update handles has a test that fails
;; with a plain reload of the changed file.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'romacs-live)
(require 'romacs-live-effects)
(require 'romacs-live-restart)

;; The fixtures' variables, defined as each test loads its files.
(defvar rlt-km-map)
(defvar rlt-km-child-map)
(defvar rlt-uk-map)
(defvar rlt-op-limit)
(defvar rlt-op-set)
(defvar rlt-or-limit)
(defvar rlt-or-set)
(defvar rlt-dv-table)
(defvar rlt-dv-count)
(defvar rlt-dv-width)
(defvar rlt-mva-twice)
(defvar rlt-ad-hook)
(defvar rlt-lk-map)
(defvar romacs-server-build-watch)
(defvar warm-restart-directory)
(defvar warm-restart-activate-functions)

(declare-function romacs-runtime-epoch "crates/romacs-vm/src/prims/sysname.rs" ())

(defun romacs-live-tests--git (dir &rest args)
  "Git ARGS in DIR; its output."
  (with-temp-buffer
    (let ((default-directory dir))
      (unless (zerop (apply #'call-process "git" nil t nil "-c" "user.name=Romacs test" "-c" "user.email=test@example.invalid"
                            "-c" "commit.gpgsign=false" args))
        (error "git %S failed: %s" args (buffer-string))))
    (string-trim (buffer-string))))

(defun romacs-live-tests--write (file text)
  (make-directory (file-name-directory file) t)
  (let ((coding-system-for-write 'utf-8-unix)) (write-region text nil file nil 'silent)))

(defun romacs-live-tests--file (name &rest forms)
  "A Lisp file's text providing NAME, made of FORMS (strings)."
  (concat ";;; " name ".el --- a fixture  -*- lexical-binding: t -*-\n"
          (mapconcat #'identity forms "\n") "\n(provide '" name ")\n"))

(defun romacs-live-tests--fixture (files)
  "A source tree whose first commit holds FILES (an alist of path to text)
and a build of that commit: a plist `:top', `:src', `:build', `:commit'."
  (let* ((top (file-name-as-directory (make-temp-file "romacs-live-" t)))
         (src (expand-file-name "src/" top))
         (build (expand-file-name "build/" top)))
    (dolist (root (list src build))
      (romacs-live-tests--write (expand-file-name "etc/romacs-runtime-epoch.d/2026-11-26-test-base" root)
                                "Fixture contract\n"))
    (pcase-dolist (`(,path . ,text) files)
      (romacs-live-tests--write (expand-file-name path src) text)
      (romacs-live-tests--write (expand-file-name path build) text))
    (romacs-live-tests--git src "init" "-q")
    (romacs-live-tests--git src "add" "-A")
    (romacs-live-tests--git src "commit" "-q" "-m" "base")
    (let ((commit (romacs-live-tests--git src "rev-parse" "HEAD")))
      (romacs-live-tests--write (expand-file-name "build.json" build) (format "{\"commit\":\"%s\"}" commit))
      (list :top top :src src :build build :commit commit))))

(defmacro romacs-live-tests--with (fixture files &rest body)
  "Run BODY with FIXTURE bound to a fixture of FILES, its build's lisp/ on
`load-path', its own ledger, store and mode line."
  (declare (indent 2))
  `(let* ((,fixture (romacs-live-tests--fixture ,files))
          (load-path (cons (expand-file-name "lisp" (plist-get ,fixture :build)) load-path))
          (romacs-live-ledger nil) (romacs-live-left nil) (romacs-live--retired nil) (romacs-live-last-report nil) (romacs-live--running nil)
          (romacs-live-mode-line nil) (global-mode-string nil)
          (romacs-live-directory (expand-file-name "store" (plist-get ,fixture :top)))
          (romacs-live-keymap-defaults-function nil))
     (cl-letf (((symbol-function 'romacs-live--runtime-root) (lambda () (directory-file-name (plist-get ,fixture :build))))
               ((symbol-function 'romacs-runtime-epoch) (lambda () (romacs-live--tree-epoch (plist-get ,fixture :build)))))
       (unwind-protect (progn ,@body)
         (delete-directory (plist-get ,fixture :top) t)))))

(defun romacs-live-tests--edit (fixture path text)
  (romacs-live-tests--write (expand-file-name path (plist-get fixture :src)) text))

(defun romacs-live-tests--update (fixture &rest options)
  "Update the session from FIXTURE's source tree; the report."
  (let ((report :none))
    (apply #'romacs-live-start (list :kind 'worktree :directory (plist-get fixture :src))
           (lambda (r) (setq report r)) options)
    (should-not (eq report :none))
    report))

(defun romacs-live-tests--row (report path)
  (cl-find path (plist-get report :rows) :key (lambda (r) (plist-get r :path)) :test #'equal))

;;;; Keymaps

(ert-deftest romacs-live-a-changed-keymap-reaches-every-holder ()
  ;; A plain reload leaves the map's variable bound, so the new keys
  ;; reach no buffer; unbinding and reloading makes a new map that no
  ;; buffer, derived map or text property holds.  The update changes the
  ;; old map in place.
  (romacs-live-tests--with fx
      `(("lisp/rlt-km.el" . ,(romacs-live-tests--file "rlt-km"
                                 "(defvar rlt-km-map (let ((m (make-sparse-keymap))) (define-key m \"a\" #'ignore) m))"
                                 "(defvar rlt-km-child-map (let ((m (make-sparse-keymap))) (set-keymap-parent m rlt-km-map) m))")))
    (require 'rlt-km)
    (let ((old rlt-km-map) (child rlt-km-child-map))
      (with-temp-buffer
        (use-local-map rlt-km-map)
        (insert (propertize "chat" 'keymap rlt-km-map))
        (romacs-live-tests--edit fx "lisp/rlt-km.el"
                                 (romacs-live-tests--file "rlt-km"
                                     "(defvar rlt-km-map (let ((m (make-sparse-keymap))) (define-key m \"b\" #'forward-char) m))"
                                     "(defvar rlt-km-child-map (let ((m (make-sparse-keymap))) (set-keymap-parent m rlt-km-map) m))"))
        (let* ((romacs-live-keymap-defaults-function
                (lambda (_files _library variables callback)
                  (funcall callback (mapcar (lambda (var) (cons var (romacs-live-keymap-flat (symbol-value var)))) variables))))
               (report (romacs-live-tests--update fx)))
          (should-not (plist-get report :refusals))
          (should (eq rlt-km-map old))
          (should (eq rlt-km-child-map child))
          (should (eq (local-key-binding "b") #'forward-char))
          (should-not (local-key-binding "a"))
          (should (eq (lookup-key (get-text-property 1 'keymap) "b") #'forward-char))
          (should (eq (keymap-parent rlt-km-child-map) old))
          (should (eq (lookup-key rlt-km-child-map "b") #'forward-char)))))))

(ert-deftest romacs-live-a-composed-keymap-keeps-live-submaps-and-parents ()
  ;; Composed keymaps `(keymap SUBMAP1 SUBMAP2)' must rewrite their submap
  ;; elements back to the preserved live keymaps so runtime parents (such as
  ;; `romacs-term-passthrough-map' / `romacs-term-alternate-map') survive reload.
  (romacs-live-tests--with fx
      `(("lisp/rlt-comp.el" . ,(romacs-live-tests--file "rlt-comp"
                                   "(defvar rlt-comp-base nil)"
                                   "(defvar rlt-comp-mode-map (let ((m (make-sparse-keymap))) (define-key m \"a\" #'ignore) m))"
                                   "(defvar rlt-comp-sub-map (make-sparse-keymap))"
                                   "(defvar rlt-comp-route (list 'keymap rlt-comp-mode-map rlt-comp-sub-map))"
                                   "(defun rlt-comp-init () (setq rlt-comp-base (let ((m (make-sparse-keymap))) (define-key m \"x\" #'forward-char) m)) (set-keymap-parent rlt-comp-sub-map rlt-comp-base))")))
    (require 'rlt-comp)
    (funcall 'rlt-comp-init)
    (let ((mode-old rlt-comp-mode-map)
          (sub-old rlt-comp-sub-map)
          (route-old rlt-comp-route))
      (should (eq (lookup-key rlt-comp-route "a") #'ignore))
      (should (eq (lookup-key rlt-comp-route "x") #'forward-char))
      (romacs-live-tests--edit fx "lisp/rlt-comp.el"
                               (romacs-live-tests--file "rlt-comp"
                                   "(defvar rlt-comp-base nil)"
                                   "(defvar rlt-comp-mode-map (let ((m (make-sparse-keymap))) (define-key m \"b\" #'backward-char) m))"
                                   "(defvar rlt-comp-sub-map (make-sparse-keymap))"
                                   "(defvar rlt-comp-route (list 'keymap rlt-comp-mode-map rlt-comp-sub-map))"
                                   "(defun rlt-comp-init () (setq rlt-comp-base (let ((m (make-sparse-keymap))) (define-key m \"x\" #'forward-char) m)) (set-keymap-parent rlt-comp-sub-map rlt-comp-base))"))
      (let ((report (romacs-live-tests--update fx)))
        (should-not (plist-get report :refusals))
        (should (eq rlt-comp-route route-old))
        (should (eq (nth 1 rlt-comp-route) mode-old))
        (should (eq (nth 2 rlt-comp-route) sub-old))
        (should (eq (lookup-key rlt-comp-route "b") #'backward-char))
        (should (eq (lookup-key rlt-comp-route "x") #'forward-char))))))

(ert-deftest romacs-live-a-derived-modes-map-keeps-its-parent ()
  ;; `define-derived-mode' makes the child's map with no parent and gives
  ;; it one when the mode first runs: the new map the load makes has none,
  ;; and the child's buffers would lose every key of the parent mode.
  (romacs-live-tests--with fx
      `(("lisp/rlt-dm.el" . ,(romacs-live-tests--file "rlt-dm"
                                 "(defvar rlt-dm-mode-map (let ((m (make-sparse-keymap))) (define-key m \"a\" #'ignore) m))"
                                 "(define-derived-mode rlt-dm-mode special-mode \"P\")"
                                 "(define-derived-mode rlt-dm-child-mode rlt-dm-mode \"C\")")))
    (require 'rlt-dm)
    (with-temp-buffer
      (funcall 'rlt-dm-child-mode)
      (should (eq (key-binding "a") #'ignore))
      (romacs-live-tests--edit fx "lisp/rlt-dm.el"
                               (romacs-live-tests--file "rlt-dm"
                                   "(defvar rlt-dm-mode-map (let ((m (make-sparse-keymap))) (define-key m \"b\" #'forward-char) m))"
                                   "(define-derived-mode rlt-dm-mode special-mode \"P\")"
                                   "(define-derived-mode rlt-dm-child-mode rlt-dm-mode \"C\")"))
      (romacs-live-tests--update fx)
      (should (eq (key-binding "b") #'forward-char))
      (should (eq (key-binding "q") #'quit-window)))))

(ert-deftest romacs-live-a-replaced-keymap-keeps-the-users-keys ()
  ;; The user bound u in the map after loading it: the library's own
  ;; bindings (what the defaults function says) lack it, so it is the
  ;; user's, and the update binds it again on the replaced map.
  (romacs-live-tests--with fx
      `(("lisp/rlt-uk.el" . ,(romacs-live-tests--file "rlt-uk"
                                 "(defvar rlt-uk-map (let ((m (make-sparse-keymap))) (define-key m \"a\" #'ignore) m))")))
    (require 'rlt-uk)
    (define-key rlt-uk-map "u" #'undo)
    (romacs-live-tests--edit fx "lisp/rlt-uk.el"
                             (romacs-live-tests--file "rlt-uk"
                                 "(defvar rlt-uk-map (let ((m (make-sparse-keymap))) (define-key m \"b\" #'forward-char) m))"))
    (let* ((romacs-live-keymap-defaults-function
            (lambda (_files _library variables callback)
              (funcall callback (mapcar (lambda (var) (cons var (list (cons [?a] 'ignore)))) variables))))
           (report (romacs-live-tests--update fx))
           (row (car (plist-get (romacs-live-tests--row report "lisp/rlt-uk.el") :keymaps))))
      (should (eq (lookup-key rlt-uk-map "u") #'undo))
      (should (eq (lookup-key rlt-uk-map "b") #'forward-char))
      (should (equal (plist-get row :user) (list [?u]))))))

;; Edited where the session loaded it from, its old keys are not on disk.
(ert-deftest romacs-live-a-file-edited-in-place-keeps-keys-it-cannot-tell ()
  (romacs-live-tests--with fx nil
    (let* ((file (expand-file-name "rlt-ik.el" (plist-get fx :top)))
           (write (lambda (keys) (romacs-live-tests--write
                                  file (romacs-live-tests--file "rlt-ik" (format "(defvar rlt-ik-map (let ((m (make-sparse-keymap)))
  (define-key m \"f\" '(menu-item \"F\" undo :filter ignore)) %s m))" keys)))))
           (romacs-live-keymap-defaults-function
            (lambda (_files library variables callback)
              (let ((load-history load-history)) (cl-progv variables nil (load library nil t)
                (funcall callback (mapcar (lambda (var) (cons var (romacs-live-keymap-flat (symbol-value var)))) variables))))))
           report row)
      (funcall write "(define-key m \"a\" #'ignore) (define-key m \"r\" #'ignore)")
      (load file nil t)
      (define-key (symbol-value 'rlt-ik-map) "u" #'undo)
      (funcall write "(define-key m \"b\" #'forward-char) (define-key m \"r\" #'forward-char)")
      (romacs-live-start (list :kind 'files :files (list file)) (lambda (r) (setq report r)))
      (setq row (car (plist-get (car (plist-get report :rows)) :keymaps)))
      (should (equal (mapcar (lambda (key) (lookup-key (symbol-value 'rlt-ik-map) key)) '("a" "b" "r" "u"))
                     '(ignore forward-char forward-char undo)))
      (should (equal (sort (mapcar #'key-description (plist-get row :user)) #'string<) '("a" "u")))
      (should (equal (plist-get row :conflicts) '([?r]))))))

(ert-deftest romacs-live-a-worker-that-refused-the-world-is-asked-again ()
  ;; The refusal makes the session forget the world: the next has its source.
  (let ((asked 0) (noninteractive nil) (answers nil))
    (cl-letf (((symbol-function 'isolate-main-p) #'always)
              ((symbol-function 'isolate-spawn) (lambda (&rest _) (cl-incf asked)))
              ((symbol-function 'isolate-on-done) (lambda (future function) (funcall function future)))
              ((symbol-function 'isolate-await)
               (lambda (future &rest _) (if (= future 1) (signal 'isolate-world-unavailable '("stale" nil)) '((map ([?a] . ignore)))))))
      (romacs-live--worker-keymap-defaults nil "lib" '(map) (lambda (defaults) (push defaults answers))))
    (should (equal answers '(((map ([?a] . ignore))))))))

;; A quit while they are unbound: the first is unbound, the second is not.
(ert-deftest romacs-live-a-quit-before-the-load-leaves-every-keymap-bound ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-kq.el" . ,(romacs-live-tests--file "rlt-kq" "(defvar rlt-kq-a-map (make-sparse-keymap))"
                                                      "(defvar rlt-kq-b-map (make-sparse-keymap))")))
    (require 'rlt-kq)
    (let ((maps (mapcar #'symbol-value '(rlt-kq-a-map rlt-kq-b-map)))
          (quit (lambda (_ _ operation _) (when (eq operation 'makunbound) (signal 'quit nil)))))
      (romacs-live-tests--edit fx "lisp/rlt-kq.el" (romacs-live-tests--file "rlt-kq" "(defvar rlt-kq-a-map (make-sparse-keymap))"
                                                                         "(defvar rlt-kq-b-map (make-sparse-keymap))" "(defvar rlt-kq-c 1)"))
      (add-variable-watcher 'rlt-kq-b-map quit)
      (unwind-protect (should (equal (plist-get (romacs-live-tests--update fx) :failed) "lisp/rlt-kq.el"))
        (remove-variable-watcher 'rlt-kq-b-map quit))
      (should (cl-every #'eq maps (mapcar (lambda (map) (and (boundp map) (symbol-value map))) '(rlt-kq-a-map rlt-kq-b-map)))))))

(ert-deftest romacs-live-forms-a-librarys-keys-are-its-own ()
  ;; The worker's world holds the library and a second file that fills its
  ;; map: the second file's keys are not the library's.
  (let* ((directory (make-temp-file "romacs-live-" t)) (library (expand-file-name "rlt-uk.el" directory)))
    (unwind-protect
        (progn
          (romacs-live-tests--write
           library (romacs-live-tests--file "rlt-uk" "(defvar rlt-uk-map (let ((m (make-sparse-keymap))) (define-key m \"a\" #'ignore) m))"))
          (load library nil t)
          (define-key rlt-uk-map "f" #'forward-char)
          (should (equal (mapcar #'car (alist-get 'rlt-uk-map (romacs-live-library-keymaps nil library '(rlt-uk-map))))
                         '([?a]))))
      (makunbound 'rlt-uk-map)
      (setq features (delq 'rlt-uk features))
      (delete-directory directory t))))

(ert-deftest romacs-live-a-map-another-file-defines-stays ()
  ;; `define-derived-mode' says its mode's map again in the file it is in: a
  ;; chat's map is made and filled by the file below it, and the mode's own
  ;; binds more keys in it.  Unbound with that file's, the load found none
  ;; and stopped, or the mode made an empty one.
  (let ((core (romacs-live-tests--file "rlt-own-core"
                  "(defvar rlt-own-mode-map (let ((m (make-sparse-keymap))) (define-key m \"a\" #'ignore) m))"))
        (mode (lambda (key)
                (romacs-live-tests--file "rlt-own" "(require 'rlt-own-core)" "(defvar rlt-own-mode-map)"
                    (format "(define-key rlt-own-mode-map %S #'forward-char)" key)
                    "(define-derived-mode rlt-own-mode fundamental-mode \"O\")"))))
    (romacs-live-tests--with fx `(("lisp/rlt-own-core.el" . ,core) ("lisp/rlt-own.el" . ,(funcall mode "b")))
      (require 'rlt-own)
      (let ((map (symbol-value 'rlt-own-mode-map)))
        (romacs-live-tests--edit fx "lisp/rlt-own.el" (funcall mode "c"))
        (let ((report (romacs-live-tests--update fx)))
          (should-not (plist-get report :failed))
          (should (eq (symbol-value 'rlt-own-mode-map) map))
          (should (eq (lookup-key map "a") #'ignore))
          (should (eq (lookup-key map "c") #'forward-char)))
        ;; The file that makes it still replaces its keys, and no other's.
        (romacs-live-tests--edit fx "lisp/rlt-own-core.el" (string-replace "\"a\"" "\"d\"" core))
        (let ((romacs-live-keymap-defaults-function
               (lambda (_files _library variables callback)
                 (should (equal variables '(rlt-own-mode-map)))
                 (funcall callback (list (list 'rlt-own-mode-map (cons [?a] 'ignore)))))))
          (should-not (plist-get (romacs-live-tests--update fx) :failed)))
        (should (eq (symbol-value 'rlt-own-mode-map) map))
        (should (eq (lookup-key map "d") #'ignore))
        (should (eq (lookup-key map "c") #'forward-char))
        (should-not (lookup-key map "a"))))))

(ert-deftest romacs-live-a-dependent-keeps-the-users-keys-in-a-shared-map ()
  ;; A file that loads again for a macro is planned without its forms: its
  ;; map, which another file's mode names too, was not known for its own
  ;; when the library's keys were asked for, and the user's key was lost.
  (let ((macro "(defmacro rlt-dk-key () %S)"))
    (romacs-live-tests--with fx
        `(("lisp/rlt-dk-macs.el" . ,(romacs-live-tests--file "rlt-dk-macs" (format macro "a")))
          ("lisp/rlt-dk-core.el" . ,(romacs-live-tests--file "rlt-dk-core" "(require 'rlt-dk-macs)"
                                        "(defvar rlt-dk-mode-map (let ((m (make-sparse-keymap))) (define-key m (rlt-dk-key) #'ignore) (define-key m \"t\" #'ignore) m))"))
          ("lisp/rlt-dk.el" . ,(romacs-live-tests--file "rlt-dk" "(require 'rlt-dk-core)"
                                   "(define-derived-mode rlt-dk-mode fundamental-mode \"K\")")))
      (require 'rlt-dk)
      (let ((map (symbol-value 'rlt-dk-mode-map)))
        (define-key map "t" #'undo)
        (romacs-live-tests--edit fx "lisp/rlt-dk-macs.el" (romacs-live-tests--file "rlt-dk-macs" (format macro "b")))
        (let ((romacs-live-keymap-defaults-function
               (lambda (_files _library variables callback)
                 (funcall callback (mapcar (lambda (var) (list var (cons [?a] 'ignore) (cons [?t] 'ignore))) variables)))))
          (should-not (plist-get (romacs-live-tests--update fx) :failed)))
        (should (eq (lookup-key map "b") #'ignore))
        (should (eq (lookup-key map "t") #'undo))))))

;;;; Options, variables, faces

(ert-deftest romacs-live-an-untouched-option-takes-its-new-default ()
  ;; `defcustom' on a bound variable changes only its standard: the
  ;; option the user never set keeps the old default without the update.
  (romacs-live-tests--with fx
      `(("lisp/rlt-op.el" . ,(romacs-live-tests--file "rlt-op"
                                 "(defcustom rlt-op-limit 10 \"A limit.\" :type 'integer :group 'romacs-live)"
                                 "(defcustom rlt-op-set 1 \"Set by the user.\" :type 'integer :group 'romacs-live)")))
    (require 'rlt-op)
    (setopt rlt-op-set 5)
    (romacs-live-tests--edit fx "lisp/rlt-op.el"
                             (romacs-live-tests--file "rlt-op"
                                 "(defcustom rlt-op-limit 20 \"A limit.\" :type 'integer :group 'romacs-live)"
                                 "(defcustom rlt-op-set 2 \"Set by the user.\" :type 'integer :group 'romacs-live)"))
    (let ((report (romacs-live-tests--update fx)))
      (should (= rlt-op-limit 20))
      (should (= rlt-op-set 5))
      (should (cl-find-if (lambda (v) (and (eq (plist-get v :option) 'rlt-op-set) (plist-get v :kept)))
                          (plist-get (romacs-live-tests--row report "lisp/rlt-op.el") :values))))))

(ert-deftest romacs-live-state-is-kept-and-an-untouched-literal-is-not ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-dv.el" . ,(romacs-live-tests--file "rlt-dv"
                                 "(defvar rlt-dv-table (make-hash-table))"
                                 "(defvar rlt-dv-width 3)"
                                 "(defvar rlt-dv-count 0)")))
    (require 'rlt-dv)
    (puthash 'k 'v rlt-dv-table)
    (setq rlt-dv-count 7)
    (romacs-live-tests--edit fx "lisp/rlt-dv.el"
                             (romacs-live-tests--file "rlt-dv"
                                 "(defvar rlt-dv-table (make-hash-table :test 'equal))"
                                 "(defvar rlt-dv-width 4)"
                                 "(defvar rlt-dv-count 1)"))
    (romacs-live-tests--update fx)
    (should (eq (gethash 'k rlt-dv-table) 'v))
    (should (= rlt-dv-width 4))
    (should (= rlt-dv-count 7))))

(ert-deftest romacs-live-a-moved-variable-is-bound ()
  ;; The 2026-11-06 case: a later version defines a variable in one file
  ;; and uses it in another.  Reloading only the user of it leaves it void;
  ;; the update loads every file that differs, the definer first though
  ;; its name sorts last, and the user reads it as it loads.
  (romacs-live-tests--with fx
      `(("lisp/rlt-mvz.el" . ,(romacs-live-tests--file "rlt-mvz" "(defun rlt-mvz-f () 1)"))
        ("lisp/rlt-mva.el" . ,(romacs-live-tests--file "rlt-mva" "(require 'rlt-mvz)" "(defun rlt-mva-fits (n) (<= n 30))")))
    (require 'rlt-mva)
    (romacs-live-tests--edit fx "lisp/rlt-mvz.el"
                             (romacs-live-tests--file "rlt-mvz" "(defcustom rlt-mvz-max 20 \"Max.\" :type 'integer :group 'romacs-live)"
                                                      "(defun rlt-mvz-f () 1)"))
    (romacs-live-tests--edit fx "lisp/rlt-mva.el"
                             (romacs-live-tests--file "rlt-mva" "(require 'rlt-mvz)" "(defvar rlt-mva-twice (* 2 rlt-mvz-max))"
                                                      "(defun rlt-mva-fits (n) (<= n rlt-mvz-max))"))
    (let ((report (romacs-live-tests--update fx)))
      (should-not (plist-get report :failed))
      (should (equal (mapcar (lambda (r) (plist-get r :path)) (plist-get report :rows))
                     '("lisp/rlt-mvz.el" "lisp/rlt-mva.el")))
      (should (= rlt-mva-twice 40))
      (should (funcall 'rlt-mva-fits 5))
      (should-not (funcall 'rlt-mva-fits 25)))))

(ert-deftest romacs-live-an-uncustomized-face-takes-its-new-spec ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-fc.el" . ,(romacs-live-tests--file "rlt-fc"
                                 "(defface rlt-fc-face '((t :weight bold)) \"A face.\" :group 'romacs-live)")))
    (require 'rlt-fc)
    (romacs-live-tests--edit fx "lisp/rlt-fc.el"
                             (romacs-live-tests--file "rlt-fc"
                                 "(defface rlt-fc-face '((t :slant italic)) \"A face.\" :group 'romacs-live)"))
    (romacs-live-tests--update fx)
    (should (equal (get 'rlt-fc-face 'face-defface-spec) '((t :slant italic))))
    (should (eq (face-attribute 'rlt-fc-face :slant nil t) 'italic))))

;;;; Advice and hooks

(ert-deftest romacs-live-advice-and-the-users-hook-functions-stay ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-ad.el" . ,(romacs-live-tests--file "rlt-ad" "(defvar rlt-ad-hook nil)" "(defun rlt-ad-f () 1)")))
    (require 'rlt-ad)
    (advice-add 'rlt-ad-f :around (lambda (f) (* 10 (funcall f))) '((name . rlt-ad-test)))
    (add-hook 'rlt-ad-hook #'ignore)
    (romacs-live-tests--edit fx "lisp/rlt-ad.el"
                             (romacs-live-tests--file "rlt-ad" "(defvar rlt-ad-hook '(rlt-ad-default))" "(defun rlt-ad-f () 2)"))
    (romacs-live-tests--update fx)
    (should (= (funcall 'rlt-ad-f) 20))
    (should (memq #'ignore rlt-ad-hook))))

;;;; Refusals, staging, order, the ledger

(ert-deftest romacs-live-a-struct-layout-change-refuses-the-update ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-st.el" . ,(romacs-live-tests--file "rlt-st" "(cl-defstruct rlt-st-rec a b)" "(defun rlt-st-f () 1)")))
    (require 'rlt-st)
    (romacs-live-tests--edit fx "lisp/rlt-st.el"
                             (romacs-live-tests--file "rlt-st" "(cl-defstruct rlt-st-rec a b c)" "(defun rlt-st-f () 2)"))
    (let ((report (romacs-live-tests--update fx)))
      (should (string-match-p "rlt-st-rec changes its layout (\\+c)" (car (plist-get report :refusals))))
      (should (= (funcall 'rlt-st-f) 1))
      (should-not romacs-live-ledger))))

(ert-deftest romacs-live-a-runtime-change-refuses-the-update ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-ep.el" . ,(romacs-live-tests--file "rlt-ep" "(defun rlt-ep-f () 1)")))
    (require 'rlt-ep)
    (romacs-live-tests--edit fx "etc/romacs-runtime-epoch.d/2026-11-26-test-contract" "New contract\n")
    (romacs-live-tests--edit fx "lisp/vm/prelude.el" "(progn)\n")
    (romacs-live-tests--edit fx "lisp/rlt-ep.el" (romacs-live-tests--file "rlt-ep" "(defun rlt-ep-f () 2)"))
    (let ((reasons (plist-get (romacs-live-tests--update fx) :refusals)))
      (should (cl-some (lambda (r) (string-match-p "runtime epoch" r)) reasons))
      (should (cl-some (lambda (r) (string-match-p "lisp/vm/prelude.el" r)) reasons))
      (should (= (funcall 'rlt-ep-f) 1)))))

(ert-deftest romacs-live-epoch-compares-names-in-each-source-kind ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-ep.el" . ,(romacs-live-tests--file "rlt-ep" "(defun rlt-ep-f () 1)")))
    (let* ((src (plist-get fx :src))
           (file (expand-file-name "lisp/rlt-ep.el" src))
           (commit (plist-get fx :commit))
           (build (romacs-live-build))
           (worktree (list :kind 'worktree :directory src)))
      (romacs-live-tests--edit fx "etc/romacs-runtime-epoch.d/2026-11-26-test-base" "Reworded reason\n")
      (should-not (plist-get (romacs-live-survey (list :source worktree :build build)) :refusals))
      (romacs-live-tests--edit fx "etc/romacs-runtime-epoch.d/2026-11-26-other-contract" "Another contract\n")
      (romacs-live-tests--git src "add" "etc")
      (romacs-live-tests--git src "commit" "-q" "-m" "new contract")
      (dolist (source (list worktree
                            (list :kind 'rev :repository src :rev "HEAD")
                            (list :kind 'files :files (list file))))
        (let ((reason (car (plist-get (romacs-live-survey (list :source source :build build)) :refusals))))
          (should (string-match-p (romacs-live--tree-epoch src) reason))
          (should (string-match-p (plist-get build :epoch) reason))))
      (should-not (plist-get (romacs-live-survey
                              (list :source (list :kind 'rev :repository src :rev commit) :build build))
                             :refusals)))))

(ert-deftest romacs-live-a-session-without-a-build-takes-files-only ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-nb.el" . ,(romacs-live-tests--file "rlt-nb" "(defun rlt-nb-f () 1)")))
    (delete-file (expand-file-name "build.json" (plist-get fx :build)))
    (require 'rlt-nb)
    (let ((file (expand-file-name "lisp/rlt-nb.el" (plist-get fx :src))) (report nil))
      (romacs-live-tests--edit fx "lisp/rlt-nb.el" (romacs-live-tests--file "rlt-nb" "(defun rlt-nb-f () 2)"))
      (should (string-match-p "build is unknown" (car (plist-get (romacs-live-tests--update fx) :refusals))))
      (romacs-live-start (list :kind 'files :files (list file)) (lambda (r) (setq report r)))
      (should-not (plist-get report :refusals))
      (should (= (funcall 'rlt-nb-f) 2)))))

(ert-deftest romacs-live-a-file-not-loaded-is-staged ()
  ;; The session never loaded it: it is not loaded now, but a later
  ;; `require' gets the source's copy, not the build's.
  (romacs-live-tests--with fx
      `(("lisp/rlt-sg.el" . ,(romacs-live-tests--file "rlt-sg" "(defun rlt-sg-f () 1)")))
    (romacs-live-tests--edit fx "lisp/rlt-sg.el" (romacs-live-tests--file "rlt-sg" "(defun rlt-sg-f () 2)"))
    (let ((report (romacs-live-tests--update fx)))
      (should (eq (plist-get (romacs-live-tests--row report "lisp/rlt-sg.el") :action) 'stage))
      (should-not (featurep 'rlt-sg))
      (require 'rlt-sg)
      (should (= (funcall 'rlt-sg-f) 2)))))

(ert-deftest romacs-live-the-ledger-names-what-runs-and-a-revert-empties-it ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-lg.el" . ,(romacs-live-tests--file "rlt-lg" "(defun rlt-lg-f () 1)")))
    (require 'rlt-lg)
    (romacs-live-tests--edit fx "lisp/rlt-lg.el" (romacs-live-tests--file "rlt-lg" "(defun rlt-lg-f () 2)"))
    (romacs-live-tests--update fx)
    (let ((entry (car (plist-get romacs-live-ledger :entries))))
      (should (equal (plist-get entry :path) "lisp/rlt-lg.el"))
      (should (eq (plist-get entry :state) 'loaded))
      (should (equal (plist-get (plist-get romacs-live-ledger :build) :commit) (plist-get fx :commit)))
      (should (string-prefix-p (expand-file-name romacs-live-directory) (plist-get entry :file)))
      (should (string-match-p "Δ1" romacs-live-mode-line))
      ;; Headed by a string: a list headed by a symbol is a conditional,
      ;; which the mode line shows as *invalid*.
      (should (equal global-mode-string '("" romacs-live-mode-line)))
      ;; One load-history entry says what the session has of the file.
      (should (= 1 (cl-count-if (lambda (e) (and (stringp (car e)) (string-suffix-p "rlt-lg.el" (car e)))) load-history))))
    ;; An update with nothing new loads nothing.
    (should-not (plist-get (romacs-live-tests--update fx) :rows))
    (romacs-live-tests--git (plist-get fx :src) "checkout" "--" "lisp/rlt-lg.el")
    (let ((report (romacs-live-tests--update fx)))
      (should (eq (plist-get (romacs-live-tests--row report "lisp/rlt-lg.el") :action) 'revert))
      (should (= (funcall 'rlt-lg-f) 1))
      (should-not romacs-live-ledger)
      (should-not romacs-live-mode-line))))

(ert-deftest romacs-live-gone-functions-are-listed-and-unbound-on-request ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-gn.el" . ,(romacs-live-tests--file "rlt-gn" "(defun rlt-gn-one () 1)" "(defun rlt-gn-two () 1)"
                                                      "(defun rlt-gn-kept () 1)")))
    (require 'rlt-gn)
    (romacs-live-tests--edit fx "lisp/rlt-gn.el" (romacs-live-tests--file "rlt-gn" "(defun rlt-gn-two () 1)" "(defun rlt-gn-kept () 2)"))
    (let ((report (romacs-live-tests--update fx :plan-only t)))
      (should (plist-get report :plan))
      (should (= (funcall 'rlt-gn-kept) 1)))
    (let ((report (romacs-live-tests--update fx)))
      (should (equal (plist-get report :gone) '(rlt-gn-one)))
      (should (fboundp 'rlt-gn-one)))
    (romacs-live-tests--edit fx "lisp/rlt-gn.el" (romacs-live-tests--file "rlt-gn" "(defun rlt-gn-kept () 3)"))
    (let ((report (romacs-live-tests--update fx :unbind-gone t)))
      (should (equal (plist-get report :unbound) '(rlt-gn-two)))
      (should-not (fboundp 'rlt-gn-two))
      (should (= (funcall 'rlt-gn-kept) 3)))))

(ert-deftest romacs-live-a-macro-change-reloads-its-users ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-mca.el" . ,(romacs-live-tests--file "rlt-mca" "(defmacro rlt-mca-m () 1)"))
        ("lisp/rlt-mcb.el" . ,(romacs-live-tests--file "rlt-mcb" "(require 'rlt-mca)" "(defun rlt-mcb-f () (rlt-mca-m))")))
    (require 'rlt-mcb)
    (romacs-live-tests--edit fx "lisp/rlt-mca.el" (romacs-live-tests--file "rlt-mca" "(defmacro rlt-mca-m () 2)"))
    (let ((report (romacs-live-tests--update fx)))
      (should (eq (plist-get (romacs-live-tests--row report "lisp/rlt-mcb.el") :action) 'dependent))
      (should (= (funcall 'rlt-mcb-f) 2)))))

(ert-deftest romacs-live-callback-failure-keeps-the-first-report ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-cb.el" . ,(romacs-live-tests--file "rlt-cb" "(defun rlt-cb-f () nil)")))
    (require 'rlt-cb)
    (let ((noninteractive t)
          (source (list :kind 'worktree :directory (plist-get fx :src)))
          (romacs-live-last-source nil))
      (dolist (failure '((error "callback failed") (quit)))
        (romacs-live-tests--edit fx "lisp/rlt-cb.el"
                                 (romacs-live-tests--file "rlt-cb" (format "(defun rlt-cb-f () '%s)" (car failure))))
        (dolist (plan-only '(t nil))
          (ert-info ((format "%S plan-only %S" failure plan-only))
            (let (reports caught)
              (condition-case err
                  (romacs-live-start source
                                     (lambda (report)
                                       (push report reports)
                                       (unless (cdr reports) (signal (car failure) (cdr failure))))
                                     :plan-only plan-only)
                ((error quit) (setq caught err)))
              (should (= (length reports) 1))
              (should (equal caught failure))
              (should (eq romacs-live-last-report (car reports)))
              (should (eq (plist-get romacs-live-last-report :plan) plan-only))
              (should (eq (plist-get (romacs-live-tests--row romacs-live-last-report "lisp/rlt-cb.el") :action) 'load))
              (should-not romacs-live--running))))))))

(ert-deftest romacs-live-callback-quit-leaves-its-successor-running ()
  (require 'isolate)
  (romacs-live-tests--with fx
      `(("lisp/rlt-next.el" . ,(romacs-live-tests--file "rlt-next")))
    (let ((noninteractive t)
          (source (list :kind 'worktree :directory (plist-get fx :src)))
          (future (romacs--isolate-future nil 0 nil)))
      (should
       (condition-case nil
           (romacs-live-start
            source (lambda (_report)
                     (let ((noninteractive nil))
                       (cl-letf (((symbol-function 'isolate-spawn) (lambda (&rest _) future)))
                         (romacs-live-start source #'ignore :plan-only t)))
                     (signal 'quit nil)))
         (quit t)))
      (should (eq romacs-live--running source))
      (should-error (romacs-live-start source #'ignore) :type 'user-error)
      (romacs--isolate-resolve future 'done '(:label "successor"))
      (should (plist-get romacs-live-last-report :plan))
      (should-not romacs-live--running))))

(ert-deftest romacs-live-the-tool-answers-a-json-error-once-from-poll ()
  (require 'romacs-mcp)
  (require 'isolate)
  (romacs-live-tests--with fx
      `(("lisp/rlt-json.el" . ,(romacs-live-tests--file "rlt-json")))
    (let ((noninteractive nil)
          (args (make-hash-table :test #'equal))
          (future (romacs--isolate-future nil 0 nil))
          replies)
      (puthash "source" (plist-get fx :src) args)
      (puthash "plan" t args)
      (cl-letf (((symbol-function 'isolate-spawn) (lambda (&rest _) future))
                ;; SMELL(test-stub): Count actual poll replies without a connected peer.
                ((symbol-function 'romacs-mcp--send) (lambda (_request reply) (push (gethash "result" reply) replies))))
        (let* ((poll (nth 1 (romacs-live-mcp-update args)))
               (entry (list (list :message (make-hash-table)) 1 poll nil nil nil)))
          (romacs-mcp--poll-one entry)
          (should-not replies)
          (romacs--isolate-resolve future 'done '(:label "survey"))
          ;; SMELL(test-stub): Fail conversion only during polling, after the worker returned.
          (cl-letf (((symbol-function 'romacs-live--json) (lambda (_) (error "bad report JSON"))))
            (romacs-mcp--poll-one entry)
            (romacs-mcp--poll-one entry))
          (should (= (length replies) 1))
          (should (eq (gethash "isError" (car replies)) t))
          (should (equal (gethash "text" (aref (gethash "content" (car replies)) 0)) "bad report JSON"))
          (should (plist-get romacs-live-last-report :plan)))))))

(ert-deftest romacs-live-the-tool-answers-with-the-report-as-json ()
  (require 'romacs-mcp)
  (romacs-live-tests--with fx
      `(("lisp/rlt-mc.el" . ,(romacs-live-tests--file "rlt-mc" "(defvar rlt-mc-map (make-sparse-keymap))" "(defun rlt-mc-f () 1)")))
    (require 'rlt-mc)
    (romacs-live-tests--edit fx "lisp/rlt-mc.el" (romacs-live-tests--file "rlt-mc" "(defvar rlt-mc-map (make-sparse-keymap))"
                                                                         "(defun rlt-mc-f () 2)"))
    (let* ((arguments (make-hash-table :test #'equal))
           (_ (puthash "source" (plist-get fx :src) arguments))
           (deferred (romacs-live-mcp-update arguments))
           (value (car (funcall (nth 1 deferred))))
           (json (json-parse-string (json-serialize value))))
      (should (string-match-p "1 loaded" (gethash "summary" json)))
      (let ((row (aref (gethash "rows" json) 0)))
        (should (equal (gethash "path" row) "lisp/rlt-mc.el"))
        (should (equal (gethash "action" row) "load"))
        (should (equal (gethash "changed" (gethash "diff" row)) ["function rlt-mc-f"]))
        (should (equal (gethash "variable" (aref (gethash "keymaps" row) 0)) "rlt-mc-map")))
      (should (= (funcall 'rlt-mc-f) 2)))))

(ert-deftest romacs-live-a-file-edited-in-place-reloads-without-a-build ()
  ;; A session running a worktree's own tree: the file it loaded is the
  ;; one edited, so the build's copy says nothing of what it loaded.
  (romacs-live-tests--with fx
      `(("lisp/rlt-ip.el" . ,(romacs-live-tests--file "rlt-ip" "(defun rlt-ip-f () 1)")))
    (let ((load-path (cons (expand-file-name "lisp" (plist-get fx :src)) load-path))
          (file (expand-file-name "lisp/rlt-ip.el" (plist-get fx :src))) (report nil))
      (cl-letf (((symbol-function 'romacs-live--runtime-root) (lambda () (directory-file-name (plist-get fx :src)))))
        (require 'rlt-ip)
        (romacs-live-tests--edit fx "lisp/rlt-ip.el" (romacs-live-tests--file "rlt-ip" "(defun rlt-ip-f () 2)"))
        (romacs-live-start (list :kind 'files :files (list file)) (lambda (r) (setq report r)))
        (should (eq (plist-get (romacs-live-tests--row report "lisp/rlt-ip.el") :action) 'load))
        (should (= (funcall 'rlt-ip-f) 2))))))

(ert-deftest romacs-live-a-revert-after-two-updates-is-the-builds ()
  ;; Each update's copy replaces the last one's directory on `load-path':
  ;; a revert then finds the build's file, not the first update's copy.
  (romacs-live-tests--with fx
      `(("lisp/rlt-rv.el" . ,(romacs-live-tests--file "rlt-rv" "(defun rlt-rv-f () 0)"))
        ("lisp/rlt-rs.el" . ,(romacs-live-tests--file "rlt-rs" "(defun rlt-rs-f () 0)")))
    (require 'rlt-rv)
    (dolist (n '(1 2))
      (romacs-live-tests--edit fx "lisp/rlt-rv.el" (romacs-live-tests--file "rlt-rv" (format "(defun rlt-rv-f () %d)" n)))
      (romacs-live-tests--edit fx "lisp/rlt-rs.el" (romacs-live-tests--file "rlt-rs" (format "(defun rlt-rs-f () %d)" n)))
      (romacs-live-tests--update fx)
      (should (= (funcall 'rlt-rv-f) n)))
    (should (= 2 (length (plist-get romacs-live-ledger :entries))))
    (romacs-live-tests--git (plist-get fx :src) "checkout" "--" "lisp")
    (let ((report (romacs-live-tests--update fx)))
      (should (= (funcall 'rlt-rv-f) 0))
      ;; Staged, never loaded: unstaged, not loaded now.
      (should (eq (plist-get (romacs-live-tests--row report "lisp/rlt-rs.el") :action) 'unstage))
      (should-not (featurep 'rlt-rs))
      (should-not romacs-live-ledger)
      (should-not (cl-some (lambda (dir) (string-prefix-p (expand-file-name romacs-live-directory) (expand-file-name dir)))
                           (cl-remove-if-not #'stringp load-path))))))

(ert-deftest romacs-live-a-qualified-library-keeps-its-name ()
  ;; Loaded as sub/rlt-q, from below a directory on `load-path': the copy
  ;; keeps its subdirectory, so the same name finds it.
  (romacs-live-tests--with fx
      `(("lisp/sub/rlt-q.el" . ,(romacs-live-tests--file "rlt-q" "(defun rlt-q-f () 1)")))
    (load "sub/rlt-q" nil t)
    (romacs-live-tests--edit fx "lisp/sub/rlt-q.el" (romacs-live-tests--file "rlt-q" "(defun rlt-q-f () 2)"))
    (romacs-live-tests--update fx)
    (should (= (funcall 'rlt-q-f) 2))
    (should (string-prefix-p (expand-file-name romacs-live-directory) (locate-library "sub/rlt-q")))
    ;; The blob's own directory is marked used, not the qualified one's.
    (let ((blob (directory-file-name (file-name-directory (directory-file-name (file-name-directory (locate-library "sub/rlt-q")))))))
      (set-file-times blob (time-subtract nil (days-to-time 10)))
      (romacs-live-tests--edit fx "lisp/sub/rlt-q.el" (romacs-live-tests--file "rlt-q" "(defun rlt-q-f () 3)"))
      (romacs-live-tests--update fx)
      (romacs-live-tests--edit fx "lisp/sub/rlt-q.el" (romacs-live-tests--file "rlt-q" "(defun rlt-q-f () 2)"))
      (romacs-live-tests--update fx)
      (should (time-less-p (time-subtract nil (days-to-time 1))
                           (file-attribute-modification-time (file-attributes blob)))))))

(ert-deftest romacs-live-the-users-lambda-key-stays-and-a-conflict-is-said ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-lk.el" . ,(romacs-live-tests--file "rlt-lk"
                                 "(defvar rlt-lk-map (let ((m (make-sparse-keymap))) (define-key m \"a\" #'ignore) m))")))
    (require 'rlt-lk)
    (let ((mine (lambda () (interactive) 'mine)))
      (define-key rlt-lk-map "u" mine)
      (define-key rlt-lk-map "pq" #'undo)
      (romacs-live-tests--edit fx "lisp/rlt-lk.el"
                               (romacs-live-tests--file "rlt-lk"
                                   "(defvar rlt-lk-map (let ((m (make-sparse-keymap))) (define-key m \"p\" #'ignore) m))"))
      (let* ((romacs-live-keymap-defaults-function
              (lambda (_files _library variables callback)
                (funcall callback (mapcar (lambda (var) (cons var (list (cons [?a] 'ignore)))) variables))))
             (report (romacs-live-tests--update fx))
             (row (car (plist-get (romacs-live-tests--row report "lisp/rlt-lk.el") :keymaps))))
        (should-not (plist-get report :failed))
        (should (eq (lookup-key rlt-lk-map "u") mine))
        (should (eq (lookup-key rlt-lk-map "p") #'ignore))
        (should (equal (plist-get row :conflicts) (list [?p ?q])))))))

(ert-deftest romacs-live-a-face-takes-each-new-spec ()
  ;; `defface' names a face in load-history only the first time: the
  ;; second update finds it in the old text.
  (romacs-live-tests--with fx
      `(("lisp/rlt-f2.el" . ,(romacs-live-tests--file "rlt-f2" "(defface rlt-f2-face '((t :weight bold)) \"A face.\" :group 'romacs-live)")))
    (require 'rlt-f2)
    (dolist (slant '(italic oblique))
      (romacs-live-tests--edit fx "lisp/rlt-f2.el"
                               (romacs-live-tests--file "rlt-f2" (format "(defface rlt-f2-face '((t :slant %s)) \"A face.\" :group 'romacs-live)" slant)))
      (romacs-live-tests--update fx)
      (should (eq (face-attribute 'rlt-f2-face :slant nil t) slant)))))

(ert-deftest romacs-live-a-failed-load-is-partial-and-loads-again ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-pf.el" . ,(romacs-live-tests--file "rlt-pf" "(defun rlt-pf-f () 1)")))
    (require 'rlt-pf)
    (romacs-live-tests--edit fx "lisp/rlt-pf.el" (romacs-live-tests--file "rlt-pf" "(defun rlt-pf-f () 2)" "(error \"broken\")"))
    (let ((report (romacs-live-tests--update fx)))
      (should (equal (plist-get report :failed) "lisp/rlt-pf.el"))
      (should (eq (plist-get (car (plist-get romacs-live-ledger :entries)) :state) 'partial)))
    ;; The same source again: the partial file is tried again, not skipped.
    (should (equal (plist-get (romacs-live-tests--update fx) :failed) "lisp/rlt-pf.el"))
    (romacs-live-tests--edit fx "lisp/rlt-pf.el" (romacs-live-tests--file "rlt-pf" "(defun rlt-pf-f () 3)"))
    (romacs-live-tests--update fx)
    (should (= (funcall 'rlt-pf-f) 3))
    (should (eq (plist-get (car (plist-get romacs-live-ledger :entries)) :state) 'loaded))))

(ert-deftest romacs-live-a-quit-ends-the-update ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-qt.el" . ,(romacs-live-tests--file "rlt-qt" "(defun rlt-qt-f () 1)")))
    (require 'rlt-qt)
    (romacs-live-tests--edit fx "lisp/rlt-qt.el" (romacs-live-tests--file "rlt-qt" "(defun rlt-qt-f () 2)"))
    (cl-letf (((symbol-function 'romacs-live-apply) (lambda (&rest _) (signal 'quit nil))))
      (let ((report (romacs-live-tests--update fx)))
        ;; Stopped, not refused: it may have loaded files first.
        (should-not (plist-get report :refusals))
        (should (string-match-p "C-g" (plist-get report :stopped)))
        (should-not (string-match-p "nothing loaded" (romacs-live-summary report)))))
    (should-not romacs-live--running)))

(ert-deftest romacs-live-a-moved-function-is-not-gone ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-ma.el" . ,(romacs-live-tests--file "rlt-ma" "(defun rlt-ma-moved () 1)"))
        ("lisp/rlt-mb.el" . ,(romacs-live-tests--file "rlt-mb" "(defun rlt-mb-f () 1)")))
    (require 'rlt-ma)
    (require 'rlt-mb)
    (romacs-live-tests--edit fx "lisp/rlt-ma.el" (romacs-live-tests--file "rlt-ma"))
    (romacs-live-tests--edit fx "lisp/rlt-mb.el" (romacs-live-tests--file "rlt-mb" "(defun rlt-mb-f () 1)" "(defun rlt-ma-moved () 2)"))
    (let ((report (romacs-live-tests--update fx :unbind-gone t)))
      (should-not (plist-get report :gone))
      (should (= (funcall 'rlt-ma-moved) 2)))))

(ert-deftest romacs-live-only-lisp-is-a-candidate-and-the-tool-needs-full-access ()
  (require 'romacs-mcp)
  (should (member "romacs_live_update" romacs-mcp--full-access-tools))
  (romacs-live-tests--with fx
      `(("lisp/rlt-ol.el" . ,(romacs-live-tests--file "rlt-ol" "(defun rlt-ol-f () 1)"))
        ("test/rlt-ol-tests.el" . "(message \"a test\")\n"))
    (require 'rlt-ol)
    (romacs-live-tests--edit fx "test/rlt-ol-tests.el" "(message \"a changed test\")\n")
    (should-not (plist-get (romacs-live-tests--update fx) :rows))))

(ert-deftest romacs-live-forms-layout-and-macro-changes ()
  ;; A representation change moves the accessors' offsets; a function that
  ;; becomes a macro changes what its callers compiled.
  (should-not (equal (romacs-live-forms-layout '(cl-defstruct (r (:initial-offset 1)) a))
                     (romacs-live-forms-layout '(cl-defstruct r a))))
  (should-not (equal (romacs-live-forms-layout '(defclass c () ((a :allocation :class))))
                     (romacs-live-forms-layout '(defclass c () ((a))))))
  (should (romacs-live-forms-macro-change-p
           (romacs-live-forms-diff (romacs-live-forms-read "(defun m () 1)") (romacs-live-forms-read "(defmacro m () 1)")))))

(ert-deftest romacs-live-a-staged-file-the-source-drops-is-unstaged ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-ns0.el" . ,(romacs-live-tests--file "rlt-ns0" "(defun rlt-ns0-f () 1)")))
    (romacs-live-tests--edit fx "lisp/rlt-ns.el" (romacs-live-tests--file "rlt-ns" "(defun rlt-ns-f () 1)"))
    (romacs-live-tests--update fx)
    (should (locate-library "rlt-ns"))
    (delete-file (expand-file-name "lisp/rlt-ns.el" (plist-get fx :src)))
    (romacs-live-tests--update fx)
    (should-not romacs-live-ledger)
    (should-not (locate-library "rlt-ns"))))

(ert-deftest romacs-live-deletion-sees-a-staged-file-loaded-during-survey ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-late.el" . ,(romacs-live-tests--file "rlt-late" "(defun rlt-late-f () 1)")))
    (let ((path "lisp/rlt-late.el"))
      (romacs-live-tests--edit fx path (romacs-live-tests--file "rlt-late" "(defun rlt-late-f () 2)"))
      (romacs-live-tests--update fx)
      (delete-file (expand-file-name path (plist-get fx :src)))
      (let* ((source (list :kind 'worktree :directory (plist-get fx :src)))
             (survey (romacs-live-survey (romacs-live--request source)))
             (plan (romacs-live--plan-now survey)))
        (should (eq (plist-get (car (plist-get plan :records)) :action) 'unstage))
        (require 'rlt-late)
        (let ((fresh (romacs-live--plan-now survey)))
          (should (eq (plist-get (car (plist-get fresh :records)) :action) 'deleted)))
        (let ((report (romacs-live-tests--update fx)))
          (should (eq (plist-get (romacs-live-tests--row report path) :action) 'deleted))
          (should (string-match-p "romacs-session-reset" (romacs-live-summary report)))
          (should (= (funcall 'rlt-late-f) 2))
          (should-not romacs-live-ledger))))))

(ert-deftest romacs-live-an-unloaded-retired-file-can-return-to-the-build ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-unload.el" . ,(romacs-live-tests--file "rlt-unload" "(defun rlt-unload-f () 1)")))
    (require 'rlt-unload)
    (let ((path "lisp/rlt-unload.el"))
      (romacs-live-tests--edit fx path (romacs-live-tests--file "rlt-unload" "(defun rlt-unload-f () 2)"))
      (romacs-live-tests--update fx)
      (delete-file (expand-file-name path (plist-get fx :src)))
      (romacs-live-tests--update fx)
      (unload-feature 'rlt-unload)
      (romacs-live-tests--git (plist-get fx :src) "checkout" "--" path)
      (should (eq (plist-get (romacs-live-tests--row (romacs-live-tests--update fx) path) :action) 'unstage))
      (should-not (plist-get (romacs-live-tests--update fx) :rows))
      (should-not romacs-live--retired)
      (require 'rlt-unload)
      (should (= (funcall 'rlt-unload-f) 1)))))

(ert-deftest romacs-live-an-unloaded-retired-file-can-be-staged-again ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-restage.el" . ,(romacs-live-tests--file "rlt-restage" "(defun rlt-restage-f () 1)")))
    (require 'rlt-restage)
    (let ((path "lisp/rlt-restage.el"))
      (romacs-live-tests--edit fx path (romacs-live-tests--file "rlt-restage" "(defun rlt-restage-f () 2)"))
      (romacs-live-tests--update fx)
      (delete-file (expand-file-name path (plist-get fx :src)))
      (romacs-live-tests--update fx)
      (unload-feature 'rlt-restage)
      (romacs-live-tests--edit fx path (romacs-live-tests--file "rlt-restage" "(defun rlt-restage-f () 3)"))
      (should (eq (plist-get (romacs-live-tests--row (romacs-live-tests--update fx) path) :action) 'stage))
      (should-not romacs-live--retired)
      (require 'rlt-restage)
      (should (= (funcall 'rlt-restage-f) 3)))))

(ert-deftest romacs-live-a-manual-build-load-does-not-hide-retired-definitions ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-manual.el" . ,(romacs-live-tests--file "rlt-manual" "(defun rlt-manual-f () 1)")))
    (require 'rlt-manual)
    (let ((path "lisp/rlt-manual.el"))
      (romacs-live-tests--edit fx path (romacs-live-tests--file "rlt-manual" "(defun rlt-manual-f () 2)" "(defun rlt-extra () 1)"))
      (romacs-live-tests--update fx)
      (delete-file (expand-file-name path (plist-get fx :src)))
      (romacs-live-tests--update fx)
      (load-library "rlt-manual")
      (should (= (funcall 'rlt-manual-f) 1))
      (should (fboundp 'rlt-extra))
      (romacs-live-tests--git (plist-get fx :src) "checkout" "--" path)
      (let ((report (romacs-live-tests--update fx :unbind-gone t)))
        (should (equal (plist-get report :unbound) '(rlt-extra)))
        (should-not (fboundp 'rlt-extra))
        (should (= (funcall 'rlt-manual-f) 1))))))

(ert-deftest romacs-live-a-retired-file-can-return ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-back.el" . ,(romacs-live-tests--file "rlt-back" "(defun rlt-back-f () 1)")))
    (require 'rlt-back)
    (let* ((path "lisp/rlt-back.el")
           (file (expand-file-name path (plist-get fx :src)))
           (live (romacs-live-tests--file "rlt-back" "(defun rlt-back-f () 2)")))
      (romacs-live-tests--edit fx path live)
      (romacs-live-tests--update fx)
      (delete-file file)
      (romacs-live-tests--update fx :plan-only t)
      (should (romacs-live--entry path))
      (let ((report (romacs-live-tests--update fx :unbind-gone t)))
        (should (equal (plist-get report :unbound) '(rlt-back-f)))
        (should-not (fboundp 'rlt-back-f))
        (should-not (romacs-live--image-part))
        (should-not romacs-live-mode-line)
        (should-not romacs-live--touch-timer))
      (should-not (plist-get (romacs-live-tests--update fx) :rows))
      (romacs-live-tests--edit fx path live)
      (romacs-live-tests--update fx)
      (should (= (funcall 'rlt-back-f) 2))
      (should (eq (plist-get (romacs-live--entry path) :state) 'loaded))
      (delete-file file)
      (romacs-live-tests--update fx)
      (romacs-live-tests--git (plist-get fx :src) "checkout" "--" path)
      (romacs-live-tests--update fx)
      (should (= (funcall 'rlt-back-f) 1))
      (should-not romacs-live-ledger)
      (should-not romacs-live--retired))))

(ert-deftest romacs-live-a-face-may-take-a-nil-spec ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-fn.el" . ,(romacs-live-tests--file "rlt-fn" "(defface rlt-fn-face '((t :weight bold)) \"A face.\" :group 'romacs-live)")))
    (require 'rlt-fn)
    (romacs-live-tests--edit fx "lisp/rlt-fn.el" (romacs-live-tests--file "rlt-fn" "(defface rlt-fn-face nil \"A face.\" :group 'romacs-live)"))
    (romacs-live-tests--update fx)
    (should (equal (get 'rlt-fn-face 'face-defface-spec) nil))))

(ert-deftest romacs-live-a-declared-struct-definer-is-checked ()
  ;; romacs-agent--defstruct wraps `cl-defstruct' and says so: a layout
  ;; change through it refuses the update as one through `cl-defstruct'.
  (romacs-live-tests--with fx
      `(("lisp/rlt-dd.el" . ,(romacs-live-tests--file "rlt-dd"
                                 "(defmacro rlt-dd--defstruct (name &rest slots) `(cl-defstruct ,name ,@slots))"
                                 "(put 'rlt-dd--defstruct 'romacs-live-definer 'cl-defstruct)"
                                 "(rlt-dd--defstruct rlt-dd-rec a b)")))
    (require 'rlt-dd)
    (romacs-live-tests--edit fx "lisp/rlt-dd.el"
                             (romacs-live-tests--file "rlt-dd"
                                 "(defmacro rlt-dd--defstruct (name &rest slots) `(cl-defstruct ,name ,@slots))"
                                 "(put 'rlt-dd--defstruct 'romacs-live-definer 'cl-defstruct)"
                                 "(rlt-dd--defstruct rlt-dd-rec a b c)"))
    (should (string-match-p "rlt-dd-rec changes its layout" (car (plist-get (romacs-live-tests--update fx) :refusals))))))

(ert-deftest romacs-live-a-dependent-reloads-from-where-it-was-loaded ()
  ;; A macro's user loaded by its own path, from no directory on `load-path'.
  (romacs-live-tests--with fx
      `(("lisp/rlt-xa.el" . ,(romacs-live-tests--file "rlt-xa" "(defmacro rlt-xa-m () 1)")))
    (require 'rlt-xa)
    (let ((user (expand-file-name "elsewhere/rlt-xb.el" (plist-get fx :top))))
      (romacs-live-tests--write user (romacs-live-tests--file "rlt-xb" "(require 'rlt-xa)" "(defun rlt-xb-f () (rlt-xa-m))"))
      (load user nil t)
      (romacs-live-tests--edit fx "lisp/rlt-xa.el" (romacs-live-tests--file "rlt-xa" "(defmacro rlt-xa-m () 2)"))
      (should-not (plist-get (romacs-live-tests--update fx) :failed))
      (should (= (funcall 'rlt-xb-f) 2)))))

(ert-deftest romacs-live-survey-uses-the-requested-tree-from-a-git-hook ()
  (romacs-live-tests--with fx '(("lisp/a.el" . "(provide 'a)"))
    (let ((src (plist-get fx :src)))
      (romacs-live-tests--write (expand-file-name "lisp/a.el" src) "(defvar a) (provide 'a)")
      (let* ((process-environment (cons (concat "GIT_WORK_TREE=" (plist-get fx :build)) process-environment))
             (survey (romacs-live-survey (romacs-live--request (list :kind 'worktree :directory src)))))
        (should (equal (mapcar (lambda (entry) (plist-get entry :path)) (plist-get survey :files)) '("lisp/a.el")))))))

(ert-deftest romacs-live-a-file-loaded-after-the-survey-is-checked ()
  ;; Staged by one plan, loaded before the next: its layout is checked then.
  (romacs-live-tests--with fx
      `(("lisp/rlt-lt.el" . ,(romacs-live-tests--file "rlt-lt" "(cl-defstruct rlt-lt-rec a)")))
    (romacs-live-tests--edit fx "lisp/rlt-lt.el" (romacs-live-tests--file "rlt-lt" "(cl-defstruct rlt-lt-rec a b)"))
    (let ((survey (romacs-live-survey (romacs-live--request (list :kind 'worktree :directory (plist-get fx :src))))))
      (should (eq (plist-get (car (plist-get (romacs-live--plan-now survey) :records)) :action) 'stage))
      (require 'rlt-lt)
      (let ((report (romacs-live--plan-now survey)))
        (should (string-match-p "rlt-lt-rec changes its layout" (car (plist-get report :refusals))))
        (should-not (memq 'b (mapcar #'car (cdr (cl-struct-slot-info 'rlt-lt-rec)))))))))

(ert-deftest romacs-live-a-partial-file-goes-back-to-the-build ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-pb.el" . ,(romacs-live-tests--file "rlt-pb" "(defun rlt-pb-f () 1)")))
    (require 'rlt-pb)
    (romacs-live-tests--edit fx "lisp/rlt-pb.el" (romacs-live-tests--file "rlt-pb" "(defun rlt-pb-f () 2)" "(error \"broken\")"))
    (romacs-live-tests--update fx)
    (should (= (funcall 'rlt-pb-f) 2))
    (romacs-live-tests--git (plist-get fx :src) "checkout" "--" "lisp")
    (romacs-live-tests--update fx)
    (should (= (funcall 'rlt-pb-f) 1))
    (should-not romacs-live-ledger)))

(ert-deftest romacs-live-a-retried-revert-gives-an-option-the-builds-default ()
  ;; A revert that signals after its `defcustom's ran leaves the build's
  ;; standard with the patch's value: the retry compares with the
  ;; standard seen before the first attempt, not the one the failure left.
  (romacs-live-tests--with fx
      `(("lisp/rlt-or.el" . ,(romacs-live-tests--file "rlt-or"
                                 "(defcustom rlt-or-limit 1 \"A limit.\" :type 'integer :group 'romacs-live)"
                                 "(defcustom rlt-or-set 1 \"Set by the user.\" :type 'integer :group 'romacs-live)"
                                 "(when (bound-and-true-p rlt-or-fail) (error \"broken\"))")))
    (defvar rlt-or-fail nil)
    (require 'rlt-or)
    (setopt rlt-or-set 7)
    (romacs-live-tests--edit fx "lisp/rlt-or.el"
                             (romacs-live-tests--file "rlt-or"
                                 "(defcustom rlt-or-limit 2 \"A limit.\" :type 'integer :group 'romacs-live)"
                                 "(defcustom rlt-or-set 2 \"Set by the user.\" :type 'integer :group 'romacs-live)"
                                 "(when (bound-and-true-p rlt-or-fail) (error \"broken\"))"))
    (romacs-live-tests--update fx)
    (should (= rlt-or-limit 2))
    (romacs-live-tests--git (plist-get fx :src) "checkout" "--" "lisp")
    (setq rlt-or-fail t)
    (should (equal (plist-get (romacs-live-tests--update fx) :failed) "lisp/rlt-or.el"))
    (should (eq (plist-get (car (plist-get romacs-live-ledger :entries)) :state) 'partial))
    (setq rlt-or-fail nil)
    (romacs-live-tests--update fx)
    (should (= rlt-or-limit 1))
    (should (= rlt-or-set 7))
    (should-not (get 'rlt-or-limit 'romacs-live-standard))
    (should-not romacs-live-ledger)))

(ert-deftest romacs-live-a-quit-in-a-load-leaves-it-partial ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-qp.el" . ,(romacs-live-tests--file "rlt-qp" "(defun rlt-qp-f () 1)")))
    (require 'rlt-qp)
    (romacs-live-tests--edit fx "lisp/rlt-qp.el" (romacs-live-tests--file "rlt-qp" "(defun rlt-qp-f () 2)" "(signal 'quit nil)"))
    (let ((report (romacs-live-tests--update fx)))
      (should (equal (plist-get report :failed) "lisp/rlt-qp.el"))
      (should (eq (plist-get (car (plist-get romacs-live-ledger :entries)) :state) 'partial))
      (should-not romacs-live--running))))

(ert-deftest romacs-live-a-function-another-file-defines-is-not-gone ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-ga.el" . ,(romacs-live-tests--file "rlt-ga" "(defun rlt-ga-shared () 1)" "(defun rlt-ga-f () 1)"))
        ("lisp/rlt-gc.el" . ,(romacs-live-tests--file "rlt-gc" "(defun rlt-ga-shared () 1)")))
    (require 'rlt-ga)
    (require 'rlt-gc)
    (romacs-live-tests--edit fx "lisp/rlt-ga.el" (romacs-live-tests--file "rlt-ga" "(defun rlt-ga-f () 2)"))
    (let ((report (romacs-live-tests--update fx :unbind-gone t)))
      (should-not (plist-get report :gone))
      (should (fboundp 'rlt-ga-shared)))))

(ert-deftest romacs-live-an-installation-relative-file-is-refused ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-ir.el" . ,(romacs-live-tests--file "rlt-ir" "(defun rlt-ir-f () 1)")))
    (require 'rlt-ir)
    (romacs-live-tests--edit fx "lisp/rlt-ir.el" (romacs-live-tests--file "rlt-ir" "(defun rlt-ir-f () 2)"))
    (romacs-live-tests--edit fx "lisp/rlt-ir.el" (romacs-live-tests--file "rlt-ir" "(defvar rlt-ir-dir (file-name-directory (or load-file-name buffer-file-name)))" "(defun rlt-ir-f () 2)"))
    (should (string-match-p "beside it in the installation" (car (plist-get (romacs-live-tests--update fx) :refusals))))
    ;; Naming its own file is no lookup beside it.
    (romacs-live-tests--edit fx "lisp/rlt-ir.el" (romacs-live-tests--file "rlt-ir" "(defvar rlt-ir-file load-file-name)" "(defun rlt-ir-f () 3)"))
    (let ((report (romacs-live-tests--update fx)))
      (should-not (plist-get report :refusals))
      (should (plist-get report :warnings)))))

(ert-deftest romacs-live-an-outside-file-in-the-ledger-leaves-a-branch-update-alone ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-of.el" . ,(romacs-live-tests--file "rlt-of" "(defun rlt-of-f () 1)")))
    (let ((outside (expand-file-name "outside/rlt-out.el" (plist-get fx :top))) (report nil))
      (romacs-live-tests--write outside (romacs-live-tests--file "rlt-out" "(defun rlt-out-f () 1)"))
      (romacs-live-start (list :kind 'files :files (list outside)) (lambda (r) (setq report r)))
      (should (plist-get romacs-live-ledger :entries))
      (romacs-live-tests--edit fx "lisp/rlt-of.el" (romacs-live-tests--file "rlt-of" "(defun rlt-of-f () 2)"))
      (romacs-live-tests--git (plist-get fx :src) "commit" "-q" "-am" "branch")
      ;; A branch: its files are asked of `git ls-tree', which takes no
      ;; absolute path.
      (romacs-live-start (list :kind 'rev :rev "HEAD" :repository (plist-get fx :src)) (lambda (r) (setq report r)))
      (should-not (plist-get report :refusals))
      (should (romacs-live-tests--row report "lisp/rlt-of.el")))))

(ert-deftest romacs-live-a-definer-the-source-declares-is-checked ()
  ;; The session has not loaded the declaration: the source's own counts.
  (romacs-live-tests--with fx
      `(("lisp/rlt-sd.el" . ,(romacs-live-tests--file "rlt-sd"
                                 "(defmacro rlt-sd--defstruct (name &rest slots) `(cl-defstruct ,name ,@slots))"
                                 "(rlt-sd--defstruct rlt-sd-rec a b)")))
    (require 'rlt-sd)
    (romacs-live-tests--edit fx "lisp/rlt-sd.el"
                             (romacs-live-tests--file "rlt-sd"
                                 "(defmacro rlt-sd--defstruct (name &rest slots) `(cl-defstruct ,name ,@slots))"
                                 "(put 'rlt-sd--defstruct 'romacs-live-definer 'cl-defstruct)"
                                 "(rlt-sd--defstruct rlt-sd-rec a b c)"))
    (should (string-match-p "rlt-sd-rec changes its layout" (car (plist-get (romacs-live-tests--update fx) :refusals))))))

(ert-deftest romacs-live-a-definer-another-loaded-file-declares-is-checked ()
  ;; The declaring file is not in the update: the session's word counts.
  (romacs-live-tests--with fx
      `(("lisp/rlt-od.el" . ,(romacs-live-tests--file "rlt-od"
                                 "(defmacro rlt-od--defstruct (name &rest slots) `(cl-defstruct ,name ,@slots))"
                                 "(put 'rlt-od--defstruct 'romacs-live-definer 'cl-defstruct)"))
        ("lisp/rlt-ou.el" . ,(romacs-live-tests--file "rlt-ou" "(require 'rlt-od)" "(rlt-od--defstruct rlt-ou-rec a b)")))
    (require 'rlt-ou)
    (romacs-live-tests--edit fx "lisp/rlt-ou.el"
                             (romacs-live-tests--file "rlt-ou" "(require 'rlt-od)" "(rlt-od--defstruct rlt-ou-rec a b c)"))
    (should (string-match-p "rlt-ou-rec changes its layout" (car (plist-get (romacs-live-tests--update fx) :refusals))))))

(ert-deftest romacs-live-an-after-load-load-keeps-the-files-history ()
  ;; A hook that loads another library as the file loads puts its entry
  ;; first: the file's own stays, and a function moved into it is not gone.
  (romacs-live-tests--with fx
      `(("lisp/rlt-ha.el" . ,(romacs-live-tests--file "rlt-ha" "(defun rlt-ha-moved () 1)"))
        ("lisp/rlt-hb.el" . ,(romacs-live-tests--file "rlt-hb" "(defun rlt-hb-f () 1)"))
        ("lisp/rlt-hx.el" . ,(romacs-live-tests--file "rlt-hx" "(defun rlt-hx-f () 1)")))
    (require 'rlt-ha)
    (require 'rlt-hb)
    (with-eval-after-load 'rlt-hb (load "rlt-hx" nil t))
    (romacs-live-tests--edit fx "lisp/rlt-ha.el" (romacs-live-tests--file "rlt-ha"))
    (romacs-live-tests--edit fx "lisp/rlt-hb.el" (romacs-live-tests--file "rlt-hb" "(defun rlt-hb-f () 2)" "(defun rlt-ha-moved () 2)"))
    (let ((report (romacs-live-tests--update fx :unbind-gone t)))
      (should-not (plist-get report :gone))
      (should (= (funcall 'rlt-ha-moved) 2)))))

(ert-deftest romacs-live-forms-a-quoted-lookup-is-no-lookup ()
  ;; package.el writes this form for another file to run: data, no call.
  (should-not (romacs-live-forms-beside-itself-p
               (romacs-live-forms-read "(defun f () '(file-name-directory load-file-name))")))
  (should-not (romacs-live-forms-beside-itself-p
               (romacs-live-forms-read "(defun f () `(add-to-list 'load-path (file-name-directory ,x)) load-file-name)")))
  (should (romacs-live-forms-beside-itself-p
           (romacs-live-forms-read "(load (concat (file-name-directory load-file-name) \"x\"))")))
  ;; A template's unquote runs.
  (should (romacs-live-forms-beside-itself-p
           (romacs-live-forms-read "(defvar d `(dir ,(file-name-directory load-file-name)))")))
  (should (romacs-live-forms-beside-itself-p
           (romacs-live-forms-read "(defvar d (file-name-directory (file-truename (or load-file-name buffer-file-name))))")))
  ;; The name a compile walk knows too.
  (should (romacs-live-forms-beside-itself-p
           (romacs-live-forms-read "(require 'x (expand-file-name \"x\" (file-name-directory (or (macroexp-file-name) buffer-file-name))))"))))

(defun romacs-live-tests--restart (ledger)
  "Replay LEDGER as a restart's successor does, through its image part's
reader, then what waits for its buffers; the report."
  (let ((done nil) (warm-restart-activate-functions nil))
    (cl-letf (((symbol-function 'message) #'ignore))
      (romacs-live-restore-ledger ledger (lambda () (setq done t))))
    (should done)
    (mapc #'funcall warm-restart-activate-functions)
    romacs-live-last-report))

(ert-deftest romacs-live-deletion-retires-only-that-file-from-restart ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-del.el" . ,(romacs-live-tests--file "rlt-del" "(defun rlt-del-f () 1)"))
        ("lisp/rlt-keep.el" . ,(romacs-live-tests--file "rlt-keep" "(defun rlt-keep-f () 1)")))
    (require 'rlt-del)
    (require 'rlt-keep)
    (romacs-live-tests--edit fx "lisp/rlt-before.el" (romacs-live-tests--file "rlt-before" "(defvar rlt-before 1)"))
    (romacs-live-tests--edit fx "lisp/rlt-del.el" (romacs-live-tests--file "rlt-del" "(defun rlt-del-f () 2)"))
    (romacs-live-tests--edit fx "lisp/rlt-keep.el" (romacs-live-tests--file "rlt-keep" "(defun rlt-keep-f () 2)"))
    (romacs-live-tests--update fx)
    (should (= (funcall 'rlt-del-f) 2))
    (let ((before (romacs-live--image-part))
          (dir (plist-get (romacs-live--entry "lisp/rlt-del.el") :dir)))
      (should (member dir load-path))
      (delete-file (expand-file-name "lisp/rlt-before.el" (plist-get fx :src)))
      (delete-file (expand-file-name "lisp/rlt-del.el" (plist-get fx :src)))
      (let* ((report (romacs-live-tests--update fx))
             (row (romacs-live-tests--row report "lisp/rlt-del.el")))
        (should (eq (plist-get row :action) 'deleted))
        (should (eq (plist-get (car (plist-get report :rows)) :action) 'unstage))
        (should (string-match-p "Retired from replay" (romacs-live-summary report)))
        (should-not (romacs-live--entry "lisp/rlt-del.el"))
        (should-not (member dir load-path))
        (should (= (funcall 'rlt-del-f) 2))
        (should (string-match-p "effects may remain.*romacs-session-reset" (car (plist-get row :warnings)))))
      (should (= 3 (length (plist-get (cdr before) :entries))))
      (let ((ledger (cdr (romacs-live--image-part))))
        (should (equal (plist-get ledger :entries) (list (romacs-live--entry "lisp/rlt-keep.el"))))
        (setq romacs-live-ledger nil romacs-live--retired nil)
        (dolist (name '("lisp/rlt-del.el" "lisp/rlt-keep.el"))
          (load (expand-file-name name (plist-get fx :build)) nil t))
        (should (= (funcall 'rlt-keep-f) 1))
        (romacs-live-tests--restart ledger)
        (should (= (funcall 'rlt-keep-f) 2))
        (should (= (funcall 'rlt-del-f) 1))))))

(ert-deftest romacs-live-restoring-a-deleted-macro-keeps-its-live-user ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-provider.el" . ,(romacs-live-tests--file "rlt-provider" "(defmacro rlt-number () 1)"))
        ("lisp/rlt-user.el" . ,(romacs-live-tests--file "rlt-user" "(require 'rlt-provider)" "(defun rlt-user-f () 0)")))
    (require 'rlt-user)
    (let ((provider "lisp/rlt-provider.el") (user "lisp/rlt-user.el"))
      (romacs-live-tests--edit fx provider (romacs-live-tests--file "rlt-provider" "(defmacro rlt-number () 2)"))
      (romacs-live-tests--edit fx user (romacs-live-tests--file "rlt-user" "(require 'rlt-provider)" "(defun rlt-user-f () (rlt-number))"))
      (romacs-live-tests--update fx)
      (should (= (funcall 'rlt-user-f) 2))
      (delete-file (expand-file-name provider (plist-get fx :src)))
      (romacs-live-tests--update fx)
      (romacs-live-tests--git (plist-get fx :src) "checkout" "--" provider)
      (let* ((entry (romacs-live--entry user))
             (report (romacs-live-tests--update fx))
             (ledger (cdr (romacs-live--image-part))))
        (should (eq (plist-get (romacs-live-tests--row report user) :action) 'dependent))
        (should (= (funcall 'rlt-user-f) 1))
        (should (member (plist-get entry :dir) load-path))
        (should (equal (plist-get ledger :entries) (list entry)))
        (romacs-live--set-entry (list :path user))
        (load (expand-file-name user (plist-get fx :build)) nil t)
        (should (= (funcall 'rlt-user-f) 0))
        (romacs-live-tests--restart ledger)
        (should (= (funcall 'rlt-user-f) 1))))))

(ert-deftest romacs-live-quitting-the-unbind-offer-keeps-the-deletion-report ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-offer.el" . ,(romacs-live-tests--file "rlt-offer" "(defun rlt-offer-f () 1)")))
    (require 'rlt-offer)
    (romacs-live-tests--edit fx "lisp/rlt-offer.el" (romacs-live-tests--file "rlt-offer" "(defun rlt-offer-f () 2)"))
    (romacs-live-tests--update fx)
    (delete-file (expand-file-name "lisp/rlt-offer.el" (plist-get fx :src)))
    (let* ((asked nil)
           (report (romacs-live-tests--update fx :unbind-gone (lambda (gone) (setq asked gone) (signal 'quit nil)))))
      (should (equal asked '(rlt-offer-f)))
      (should-not (plist-get report :unbound))
      (should (= (funcall 'rlt-offer-f) 2))
      (should (string-match-p "romacs-session-reset" (romacs-live-summary report)))
      (should-not romacs-live-mode-line)
      (should-not romacs-live--touch-timer)
      (with-temp-buffer
        (romacs-live--insert-report report)
        (should (string-match-p "still defined" (buffer-string)))
        (should-not (string-match-p "unbinds" (buffer-string)))))))

(ert-deftest romacs-live-a-failed-require-can-leave-effects-when-unstaged ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-broken.el" . ,(romacs-live-tests--file "rlt-broken" "(defvar rlt-broken-var 1)")))
    (romacs-live-tests--edit fx "lisp/rlt-broken.el"
                             (romacs-live-tests--file "rlt-broken" "(defvar rlt-broken-var 2)" "(error \"broken\")"))
    (romacs-live-tests--update fx)
    (should-error (require 'rlt-broken))
    (delete-file (expand-file-name "lisp/rlt-broken.el" (plist-get fx :src)))
    (let* ((report (romacs-live-tests--update fx))
           (row (romacs-live-tests--row report "lisp/rlt-broken.el")))
      (should (= (symbol-value 'rlt-broken-var) 2))
      (should (eq (plist-get row :action) 'unstage))
      (should (string-match-p "effects may remain.*romacs-session-reset" (car (plist-get row :warnings))))
      (should-not romacs-live-ledger))))

(ert-deftest romacs-live-a-pruned-retired-file-needs-restart-before-reload ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-pruned.el" . ,(romacs-live-tests--file "rlt-pruned" "(defvar rlt-pruned-value 1)")))
    (require 'rlt-pruned)
    (let ((path "lisp/rlt-pruned.el"))
      (romacs-live-tests--edit fx path (romacs-live-tests--file "rlt-pruned" "(defvar rlt-pruned-value 2)"))
      (romacs-live-tests--update fx)
      (should (= (symbol-value 'rlt-pruned-value) 2))
      (let ((file (plist-get (romacs-live--entry path) :file)))
        (delete-file (expand-file-name path (plist-get fx :src)))
        (romacs-live-tests--update fx)
        (delete-file file))
      (romacs-live-tests--git (plist-get fx :src) "checkout" "--" path)
      (let ((report (romacs-live-tests--update fx)))
        (should (string-match-p "romacs-restart" (car (plist-get report :refusals))))
        (should (assoc path romacs-live--retired))
        (should-not (romacs-live--image-part))))))

(ert-deftest romacs-live-a-restart-puts-the-ledger-back ()
  ;; The successor runs the build: the ledger's files load again over it,
  ;; keymap and all, and keep where they came from.
  (romacs-live-tests--with fx
      `(("lisp/rlt-rp.el" . ,(romacs-live-tests--file "rlt-rp" "(defun rlt-rp-f () 1)")))
    (require 'rlt-rp)
    (romacs-live-tests--edit fx "lisp/rlt-rp.el" (romacs-live-tests--file "rlt-rp" "(defun rlt-rp-f () 2)"))
    (romacs-live-tests--update fx)
    (let ((ledger (copy-tree romacs-live-ledger)))
      (should (equal (romacs-live--image-part) (cons 'romacs-live-restore-ledger ledger)))
      ;; As the successor finds it: the build's code, no ledger.
      (load (expand-file-name "lisp/rlt-rp.el" (plist-get fx :build)) nil t)
      (setq romacs-live-ledger nil)
      (should (= (funcall 'rlt-rp-f) 1))
      (let ((report (romacs-live-tests--restart ledger)))
        (should (= (funcall 'rlt-rp-f) 2))
        (should-not (plist-get report :dropped))
        (should (equal (plist-get (car (plist-get romacs-live-ledger :entries)) :source)
                       (plist-get (car (plist-get ledger :entries)) :source)))))))

(defun romacs-live-tests--build-of (program root)
  "The `romacs-live-build' of a session PROGRAM runs on the runtime ROOT."
  (let ((process-environment (cons (concat "ROMACS_RUNTIME_ROOT=" root) process-environment)))
    (with-temp-buffer
      (call-process program nil t nil "-Q" "--batch" "-l" (locate-library "romacs-build")
                    "-l" (locate-library "romacs-live-source") "--eval" "(message \"BUILD %S\" (romacs-live-build))")
      (goto-char (point-min))
      (re-search-forward "^BUILD ")
      (read (current-buffer)))))

(ert-deftest romacs-live-a-rebuilt-executable-is-another-build ()
  ;; Without a build.json too, as in a source tree where one was rebuilt.
  (let* ((root (make-temp-file "romacs-live-exe-" t)) (program (expand-file-name "romacs" root))
         (ours (file-truename (expand-file-name invocation-name invocation-directory))))
    (unwind-protect
        (cl-flet ((build () (romacs-live-tests--build-of program root))
                  (same-p (theirs mine)
                    (cl-letf (((symbol-function 'romacs-live-build) (lambda () mine))) (romacs-live--same-build-p theirs))))
          (make-symbolic-link (directory-file-name lisp-directory) (expand-file-name "lisp" root))
          (make-symbolic-link (directory-file-name data-directory) (expand-file-name "etc" root))
          (copy-file ours program)
          (let ((before (build)))
            (should (same-p before (build)))
            (delete-file program)
            (copy-file ours program)
            (should-not (same-p before (build)))))
      (delete-directory root t))))

(ert-deftest romacs-live-one-build-by-another-path-is-the-same ()
  ;; A restart may name the build by its link: its record says which it is.
  (let ((ours (list :commit "c" :tree "t" :root "/builds/c" :epoch "e" :executable '((1 2) (3 . 4)))))
    (cl-letf (((symbol-function 'romacs-live-build) (lambda () ours)))
      (should (romacs-live--same-build-p (list :commit "c" :tree "t" :root "/current" :epoch "e" :executable '((1 2) (3 . 4)))))
      (should-not (romacs-live--same-build-p (list :commit "d" :tree "t" :root "/builds/c" :epoch "e" :executable '((1 2) (3 . 4)))))
      (should-not (romacs-live--same-build-p (list :commit "c" :tree "t" :root "/builds/c" :epoch "e" :executable '((1 9) (3 . 4))))))))

(ert-deftest romacs-live-a-build-without-a-commit-is-known-by-its-roots-true-name ()
  (let* ((dir (file-name-as-directory (make-temp-file "romacs-live-root-" t)))
         (real (concat dir "real")) (link (concat dir "link"))
         (build (lambda (root) (list :commit nil :tree nil :root root :epoch "e" :executable '((1 2) (3 . 4))))))
    (unwind-protect
        (progn
          (make-directory real)
          (make-symbolic-link real link)
          (cl-letf (((symbol-function 'romacs-live-build) (lambda () (funcall build (concat real "/")))))
            (should (romacs-live--same-build-p (funcall build link)))
            (should-not (romacs-live--same-build-p (funcall build dir)))
            (should-not (romacs-live--same-build-p (funcall build nil)))))
      (delete-directory dir t))))

(ert-deftest romacs-live-an-unknown-executable-is-no-build-of-ours ()
  (dolist (build (list nil (list :commit nil :tree nil :root nil :epoch nil) (list :commit "c" :tree "t" :root "/r" :epoch "e")))
    (cl-letf (((symbol-function 'romacs-live-build) (lambda () build)))
      (should-not (romacs-live--same-build-p build)))))

(ert-deftest romacs-live-a-restart-drops-what-the-build-took-or-changed ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-ld.el" . ,(romacs-live-tests--file "rlt-ld" "(defun rlt-ld-f () 1)"))
        ("lisp/rlt-sp.el" . ,(romacs-live-tests--file "rlt-sp" "(defun rlt-sp-f () 1)")))
    (require 'rlt-ld)
    (require 'rlt-sp)
    (let ((landed (romacs-live-tests--file "rlt-ld" "(defun rlt-ld-f () 2)")))
      (romacs-live-tests--edit fx "lisp/rlt-ld.el" landed)
      (romacs-live-tests--edit fx "lisp/rlt-sp.el" (romacs-live-tests--file "rlt-sp" "(defun rlt-sp-f () 2)"))
      (romacs-live-tests--update fx)
      (let ((ledger (copy-tree romacs-live-ledger)))
        (setq romacs-live-ledger nil)
        ;; The new build has the first file as the ledger had it, and the
        ;; second as neither had it.
        (romacs-live-tests--write (expand-file-name "lisp/rlt-ld.el" (plist-get fx :build)) landed)
        (romacs-live-tests--write (expand-file-name "lisp/rlt-sp.el" (plist-get fx :build))
                                  (romacs-live-tests--file "rlt-sp" "(defun rlt-sp-f () 3)"))
        (let ((report (romacs-live-tests--restart ledger)))
          (should (equal (mapcar (lambda (d) (list (plist-get d :path) (plist-get d :why))) (plist-get report :dropped))
                         '(("lisp/rlt-ld.el" landed) ("lisp/rlt-sp.el" superseded))))
          (should-not romacs-live-ledger))))))

(defun romacs-live-tests--onto-another-build (fx paths)
  "Make FX's build another commit's, the session's ledger gone, and load the
build's own PATHS, as a restart onto a newer build does."
  (romacs-live-tests--write (expand-file-name "build.json" (plist-get fx :build)) "{\"commit\":\"another\"}")
  (setq romacs-live-ledger nil)
  (dolist (path paths) (load (expand-file-name path (plist-get fx :build)) nil t)))

(ert-deftest romacs-live-another-build-runs-no-live-file-until-asked ()
  ;; The files a restart onto another build finds in the image are named
  ;; with the command that loads them; one the build has needs none, and
  ;; one it changed since is not put back even then.
  (romacs-live-tests--with fx
      `(("lisp/rlt-ob.el" . ,(romacs-live-tests--file "rlt-ob" "(defun rlt-ob-f () 1)"))
        ("lisp/rlt-ol.el" . ,(romacs-live-tests--file "rlt-ol" "(defun rlt-ol-f () 1)"))
        ("lisp/rlt-oc.el" . ,(romacs-live-tests--file "rlt-oc" "(defun rlt-oc-f () 1)")))
    (let ((paths '("lisp/rlt-ob.el" "lisp/rlt-ol.el" "lisp/rlt-oc.el"))
          (landed (romacs-live-tests--file "rlt-ol" "(defun rlt-ol-f () 2)"))
          (warned nil))
      (dolist (library '(rlt-ob rlt-ol rlt-oc)) (require library))
      (romacs-live-tests--edit fx "lisp/rlt-ob.el" (romacs-live-tests--file "rlt-ob" "(defun rlt-ob-f () 2)"))
      (romacs-live-tests--edit fx "lisp/rlt-ol.el" landed)
      (romacs-live-tests--edit fx "lisp/rlt-oc.el" (romacs-live-tests--file "rlt-oc" "(defun rlt-oc-f () 2)"))
      (romacs-live-tests--update fx)
      (let ((ledger (copy-tree romacs-live-ledger)))
        (romacs-live-tests--write (expand-file-name "lisp/rlt-ol.el" (plist-get fx :build)) landed)
        (romacs-live-tests--write (expand-file-name "lisp/rlt-oc.el" (plist-get fx :build))
                                  (romacs-live-tests--file "rlt-oc" "(defun rlt-oc-f () 3)"))
        (romacs-live-tests--onto-another-build fx paths)
        (cl-letf (((symbol-function 'display-warning) (lambda (_type message &rest _) (setq warned message))))
          (let ((report (romacs-live-tests--restart ledger)))
            (should-not romacs-live-ledger)
            (should (= (funcall 'rlt-ob-f) 1))
            (should (equal (sort (mapcar (lambda (d) (cons (plist-get d :path) (plist-get d :why))) (plist-get report :dropped))
                                 (lambda (a b) (string< (car a) (car b))))
                           '(("lisp/rlt-ob.el" . left) ("lisp/rlt-oc.el" . superseded) ("lisp/rlt-ol.el" . landed))))))
        (should (string-match-p "rlt-ob\\.el.*romacs-live-reapply" warned))
        (should (string-match-p "rlt-oc\\.el.*romacs-live-update" warned))
        (should-not (string-search "rlt-ol" warned))
        (with-temp-buffer
          (romacs-live--insert-report romacs-live-last-report)
          (should (string-search "romacs-live-reapply" (buffer-string))))
        (cl-letf (((symbol-function 'message) #'ignore)) (romacs-live-reapply))
        (should (= (funcall 'rlt-ob-f) 2))
        (should (= (funcall 'rlt-oc-f) 3))
        (should (equal (mapcar (lambda (e) (plist-get e :path)) (plist-get romacs-live-ledger :entries)) '("lisp/rlt-ob.el")))
        (should-not romacs-live-left)
        (should-error (romacs-live-reapply) :type 'user-error)))))

(ert-deftest romacs-live-another-build-with-every-live-file-says-nothing ()
  (romacs-live-tests--with fx
      `(("lisp/rlt-oa.el" . ,(romacs-live-tests--file "rlt-oa" "(defun rlt-oa-f () 1)")))
    (require 'rlt-oa)
    (let ((landed (romacs-live-tests--file "rlt-oa" "(defun rlt-oa-f () 2)")))
      (romacs-live-tests--edit fx "lisp/rlt-oa.el" landed)
      (romacs-live-tests--update fx)
      (let ((ledger (copy-tree romacs-live-ledger)))
        (romacs-live-tests--write (expand-file-name "lisp/rlt-oa.el" (plist-get fx :build)) landed)
        (romacs-live-tests--onto-another-build fx '("lisp/rlt-oa.el"))
        (cl-letf (((symbol-function 'display-warning) (lambda (&rest _) (ert-fail "Warned of a landed file"))))
          (romacs-live-tests--restart ledger))
        (should-not romacs-live-left)
        (should (= (funcall 'rlt-oa-f) 2))))))

(ert-deftest romacs-live-a-restart-after-two-updates-puts-the-last-back ()
  ;; build -> B -> C, then a restart into the same build: C's base is B,
  ;; but what is compared with the build is the build's own copy.
  (romacs-live-tests--with fx
      `(("lisp/rlt-tu.el" . ,(romacs-live-tests--file "rlt-tu" "(defun rlt-tu-f () 1)")))
    (require 'rlt-tu)
    (dolist (n '(2 3))
      (romacs-live-tests--edit fx "lisp/rlt-tu.el" (romacs-live-tests--file "rlt-tu" (format "(defun rlt-tu-f () %d)" n)))
      (romacs-live-tests--update fx))
    (let ((ledger (copy-tree romacs-live-ledger)))
      (load (expand-file-name "lisp/rlt-tu.el" (plist-get fx :build)) nil t)
      (setq romacs-live-ledger nil)
      (let ((report (romacs-live-tests--restart ledger)))
        (should-not (plist-get report :dropped))
        (should (= (funcall 'rlt-tu-f) 3))))))

(ert-deftest romacs-live-a-session-with-live-files-keeps-them-over-an-image ()
  (let ((romacs-live-ledger '(:entries ((:path "lisp/x.el")))) (called nil))
    (should-error (romacs-live-restore-ledger (list :build (romacs-live-build)) (lambda () (setq called t)))
                  :type 'user-error)
    (should-not called)))

(ert-deftest romacs-live-a-replay-that-puts-nothing-back-says-why ()
  (should (string-match-p "1 landed"
                          (romacs-live-summary '(:label "the ledger" :refusals ("x: a layout changes")
                                                 :dropped ((:path "a" :why landed))))))
  (should (string-match-p "1 landed, 1 superseded"
                          (romacs-live-summary '(:label "the ledger" :rows nil
                                                 :dropped ((:path "a" :why landed) (:path "b" :why superseded)))))))

(ert-deftest romacs-live-a-reset-asks-a-fresh-restart-onto-the-installed-build ()
  (require 'warm-restart)
  (let* ((asked nil)
         (installed (make-temp-file "romacs-live-installed-" t))
         (romacs-server-build-watch installed))
    (unwind-protect
        (cl-letf (((symbol-function 'warm-restart-request) (lambda (&rest args) (setq asked args)))
                  ;; The store's pruning has a test of its own, on a store of its own.
                  ((symbol-function 'romacs-live-prune-store) #'ignore))
          (romacs-session-reset)
          (should (equal (plist-get asked :fresh) 'unsaved))
          (should (equal (plist-get asked :target) installed))
          (romacs-session-reset t)
          (should (equal (plist-get asked :fresh) 'buffers))
          ;; No watched build: this executable, with its runtime, even
          ;; when the runtime root holds another one.
          (let ((romacs-server-build-watch nil))
            (cl-letf (((symbol-function 'romacs-live--runtime-root) (lambda () installed)))
              (with-temp-file (expand-file-name "romacs-vm-gui" installed) (insert "#!/bin/sh\n"))
              (set-file-modes (expand-file-name "romacs-vm-gui" installed) #o755)
              (romacs-session-reset)
              (should (equal (plist-get asked :target) (expand-file-name invocation-name invocation-directory))))))
      (delete-directory installed t))))

(ert-deftest romacs-live-a-prune-keeps-what-a-session-or-image-needs ()
  ;; Six blobs, five of them unused for ten days: those a restart's image
  ;; and a claimed one name stay, the ledger's two stay, the copy that
  ;; failed and the one the session runs, the recent one stays, the other goes.
  (let* ((top (file-name-as-directory (make-temp-file "romacs-live-prune-" t)))
         ;; A quote in the store's path: an image prints it escaped.
         (romacs-live-directory (expand-file-name "the \"live\" store/" top))
         (warm-restart-directory (expand-file-name "images/" top))
         (process-environment (cons (concat "XDG_STATE_HOME=" (expand-file-name "state" top)) process-environment))
         (blob (lambda (c) (make-string 40 c)))
         (old (time-subtract nil (days-to-time 10)))
         (romacs-live-ledger (list :entries (list (list :path "lisp/l.el" :dir (expand-file-name (funcall blob ?d) romacs-live-directory)
                                                             :applied (expand-file-name (concat (funcall blob ?f) "/sub/l.el") romacs-live-directory))))))
    (unwind-protect
        (progn
          (dolist (c '(?a ?b ?c ?d ?e ?f))
            (let ((dir (expand-file-name (funcall blob c) romacs-live-directory)))
              (make-directory dir t)
              (write-region "x" nil (expand-file-name "x.el" dir) nil 'silent)
              (unless (eq c ?c) (set-file-times dir old))))
          (make-directory (expand-file-name "checkpoints/" warm-restart-directory) t)
          (pcase-dolist (`(,c . ,image) '((?b . "pending.image") (?e . "checkpoints/claiming-1-x-pending.image")))
            (write-region (format "(:parts ((romacs-live-restore-ledger :entries ((:file %S)))))"
                                  (expand-file-name (concat (funcall blob c) "/x.el") romacs-live-directory))
                          nil (expand-file-name image warm-restart-directory) nil 'silent))
          ;; An image that cannot be read: nothing is known safe to go.
          (make-directory (expand-file-name "unreadable.image" warm-restart-directory))
          (should-not (romacs-live-prune-store))
          (should (file-directory-p (expand-file-name (funcall blob ?a) romacs-live-directory)))
          (delete-directory (expand-file-name "unreadable.image" warm-restart-directory))
          (let ((removed (romacs-live-prune-store)))
            (should (equal (mapcar #'file-name-nondirectory removed) (list (funcall blob ?a))))
            (should (file-directory-p (expand-file-name (funcall blob ?b) romacs-live-directory)))
            (should (file-directory-p (expand-file-name (funcall blob ?c) romacs-live-directory)))
            (should (file-directory-p (expand-file-name (funcall blob ?d) romacs-live-directory)))
            (should (file-directory-p (expand-file-name (funcall blob ?e) romacs-live-directory)))
            (should (file-directory-p (expand-file-name (funcall blob ?f) romacs-live-directory)))))
      (delete-directory top t))))

(ert-deftest romacs-live-forms-diff-names-each-definition ()
  (let ((diff (romacs-live-forms-diff
               (romacs-live-forms-read "(defun a () 1) (defvar b 1) (defun c () 1) (message \"x\")")
               (romacs-live-forms-read "(defun a () 2) (defvar b 1) (defmacro d () 1) (message \"y\")"))))
    (should (equal (plist-get diff :changed) '((function a))))
    (should (equal (plist-get diff :added) '((macro d))))
    (should (equal (plist-get diff :removed) '((function c))))
    (should (= (plist-get diff :others) 2))
    (should (romacs-live-forms-macro-change-p (list :changed '((macro d)))))))

(ert-deftest romacs-live-explicit-files-source-loads-multiple-files ()
  ;; Explicit `:kind files' must keep all files readable after ordering,
  ;; deduplicate repeated entries, and resolve repo-relative MCP paths.
  (romacs-live-tests--with fx
      `(("lisp/rlt-mf-a.el" . ,(romacs-live-tests--file "rlt-mf-a" "(defun rlt-mf-a () 1)"))
        ("lisp/rlt-mf-b.el" . ,(romacs-live-tests--file "rlt-mf-b" "(require 'rlt-mf-a)" "(defun rlt-mf-b () (+ (rlt-mf-a) 10))")))
    (require 'rlt-mf-b)
    (should (= (funcall 'rlt-mf-b) 11))
    (romacs-live-tests--edit fx "lisp/rlt-mf-a.el" (romacs-live-tests--file "rlt-mf-a" "(defun rlt-mf-a () 2)"))
    (romacs-live-tests--edit fx "lisp/rlt-mf-b.el" (romacs-live-tests--file "rlt-mf-b" "(require 'rlt-mf-a)" "(defun rlt-mf-b () (+ (rlt-mf-a) 20))"))
    (let* ((src (plist-get fx :src))
           (fa (expand-file-name "lisp/rlt-mf-a.el" src))
           (fb (expand-file-name "lisp/rlt-mf-b.el" src))
           (report nil))
      (romacs-live-start (list :kind 'files :files (list fb fa fb))
                         (lambda (r) (setq report r)))
      (while (null report) (accept-process-output nil 0.01))
      (should-not (plist-get report :refusals))
      (should (= (length (plist-get report :rows)) 2))
      (should (= (funcall 'rlt-mf-a) 2))
      (should (= (funcall 'rlt-mf-b) 22)))))

(ert-deftest romacs-live-mcp-files-resolves-relative-to-repository ()
  (let* ((captured nil)
         (args (make-hash-table :test #'equal)))
    (puthash "files" ["lisp/a.el" "/tmp/abs.el"] args)
    (puthash "repository" "/tmp/repo" args)
    (cl-letf (((symbol-function 'romacs-mcp-check-instance) #'ignore)
              ((symbol-function 'romacs-mcp-defer) #'ignore)
              ((symbol-function 'romacs-live-start)
               (lambda (source &rest _) (setq captured source))))
      (romacs-live-mcp-update args)
      (should (equal captured '(:kind files :files ("/tmp/repo/lisp/a.el" "/tmp/abs.el")))))))

(provide 'romacs-live-tests)
;;; romacs-live-tests.el ends here
